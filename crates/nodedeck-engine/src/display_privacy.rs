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
#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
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
    #[serde(default)]
    pub virtual_display_mode: String,
    #[serde(default)]
    pub virtual_display_placement: String,
    #[serde(default)]
    pub virtual_display_width: u32,
    #[serde(default)]
    pub virtual_display_height: u32,
    #[serde(default)]
    pub virtual_display_fps: u32,
    #[serde(default)]
    pub virtual_display_hidpi: bool,
    #[serde(default)]
    pub virtual_display_backend: String,
    #[serde(default)]
    pub active_display_id: String,
    pub displays: Vec<HostDisplayInfo>,
    pub message: String,
}

#[derive(Debug, Clone)]
#[cfg_attr(not(any(target_os = "windows", target_os = "linux", target_os = "macos")), allow(dead_code))]
pub struct VirtualDisplayRequest {
    pub enabled: bool,
    pub mode: String,
    pub placement: String,
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub hidpi: bool,
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
impl VirtualDisplayRequest {
    pub fn disabled() -> Self {
        Self {
            enabled: false,
            mode: "none".to_string(),
            placement: "right".to_string(),
            width: 0,
            height: 0,
            fps: 0,
            hidpi: true,
        }
    }

    pub fn normalized_mode(&self) -> &'static str {
        match self.mode.trim().to_ascii_lowercase().as_str() {
            "extend" | "secondary" | "wireless_secondary" => "extend",
            "match_client" | "match-client" | "matchclient" | "fit_client" | "fill" => "match_client",
            _ => "isolated",
        }
    }

    pub fn normalized_placement(&self) -> &'static str {
        match self.placement.trim().to_ascii_lowercase().as_str() {
            "left" => "left",
            "top" | "above" => "top",
            "bottom" | "below" => "bottom",
            _ => "right",
        }
    }
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
pub fn placement_zh(placement: &str) -> &'static str {
    match placement {
        "left" => "左侧",
        "top" => "上方",
        "bottom" => "下方",
        _ => "右侧",
    }
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
#[derive(Default)]
struct RuntimeState {
    privacy_active: bool,
    privacy_method: String,
    virtual_display_pinned: bool,
    #[cfg(target_os = "windows")]
    virtual_display_id: String,
    virtual_display_mode: String,
    virtual_display_placement: String,
    virtual_display_width: u32,
    virtual_display_height: u32,
    virtual_display_fps: u32,
    virtual_display_hidpi: bool,
    #[cfg(target_os = "linux")]
    linux_x11_virtual_output: String,
    watchdog_saw_stream: bool,
    watchdog_idle_ticks: u32,
    #[cfg(target_os = "linux")]
    saved_sysfs_backlight: Vec<(String, String)>,
    #[cfg(target_os = "linux")]
    saved_brightnessctl: bool,
    #[cfg(target_os = "linux")]
    saved_ddc_vcp10: Option<u32>,
    #[cfg(target_os = "linux")]
    saved_xrandr_outputs: Vec<String>,
    #[cfg(target_os = "macos")]
    macos_saved_brightness: std::collections::HashMap<u32, f32>,
    #[cfg(target_os = "macos")]
    macos_virtual_display_name: String,
    #[cfg(target_os = "macos")]
    macos_host_bound: bool,
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
fn state() -> &'static Mutex<RuntimeState> {
    static STATE: OnceLock<Mutex<RuntimeState>> = OnceLock::new();
    STATE.get_or_init(|| Mutex::new(RuntimeState::default()))
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
#[derive(Debug, Clone, Serialize, Deserialize)]
struct VirtualDisplayMarker {
    os: String,
    device_id: String,
    mode: String,
    output_name: String,
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
fn marker_path(state_dir: &Path) -> std::path::PathBuf {
    state_dir.join("active_virtual_display.json")
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
fn write_virtual_display_marker(state_dir: &Path, os: &str, device_id: &str, mode: &str, output_name: &str) {
    let m = VirtualDisplayMarker {
        os: os.to_string(),
        device_id: device_id.to_string(),
        mode: mode.to_string(),
        output_name: output_name.to_string(),
    };
    if let Ok(json) = serde_json::to_string_pretty(&m) {
        let _ = std::fs::create_dir_all(state_dir);
        let _ = std::fs::write(marker_path(state_dir), json);
    }
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
#[allow(dead_code)]
fn read_virtual_display_marker(state_dir: &Path) -> Option<VirtualDisplayMarker> {
    let raw = std::fs::read_to_string(marker_path(state_dir)).ok()?;
    serde_json::from_str(&raw).ok()
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
fn has_virtual_display_marker(state_dir: &Path) -> bool {
    marker_path(state_dir).exists()
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
fn remove_virtual_display_marker(state_dir: &Path) {
    let _ = std::fs::remove_file(marker_path(state_dir));
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
fn resolve_host_conf_paths(state_dir: &Path) -> Vec<std::path::PathBuf> {
    #[cfg(target_os = "macos")]
    {
        let mut paths = vec![state_dir.join("host").join("host.conf")];
        let flat = state_dir.join("host.conf");
        if flat.is_file() {
            paths.push(flat);
        }
        paths
    }
    #[cfg(not(target_os = "macos"))]
    {
        let mut paths = vec![state_dir.join("host.conf")];
        let nested = state_dir.join("host").join("host.conf");
        if nested.is_file() {
            paths.push(nested);
        }
        paths
    }
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
fn update_host_conf_output_name(state_dir: &Path, output_name: Option<&str>) -> std::io::Result<()> {
    #[cfg(target_os = "macos")]
    let (primary, secondary) = (state_dir.join("host").join("host.conf"), state_dir.join("host.conf"));
    #[cfg(not(target_os = "macos"))]
    let (primary, secondary) = (state_dir.join("host.conf"), state_dir.join("host").join("host.conf"));

    let mut targets = vec![primary.clone()];
    if output_name.is_none() && secondary.is_file() {
        targets.push(secondary);
    }
    let mut last_res = Ok(());
    for conf_path in targets {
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
        if let Err(e) = std::fs::write(&conf_path, out) {
            if conf_path == primary {
                last_res = Err(e);
            }
        }
    }
    last_res
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
fn read_configured_output_name(state_dir: &Path) -> Option<String> {
    for conf_path in resolve_host_conf_paths(state_dir) {
        let Ok(raw) = std::fs::read_to_string(&conf_path) else {
            continue;
        };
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
    }
    None
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
fn read_configured_port(state_dir: &Path) -> u16 {
    for conf_path in resolve_host_conf_paths(state_dir) {
        if let Ok(raw) = std::fs::read_to_string(&conf_path) {
            for line in raw.lines() {
                let trimmed = line.trim();
                if let Some(rest) = trimmed.strip_prefix("port") {
                    let rest = rest.trim_start();
                    if let Some(val) = rest.strip_prefix('=') {
                        if let Ok(p) = val.trim().parse::<u16>() {
                            if p >= 1024 {
                                return p;
                            }
                        }
                    }
                }
            }
        }
    }
    47989
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
fn is_local_sunshine_running(state_dir: &Path) -> bool {
    let port = read_configured_port(state_dir);
    #[cfg(target_os = "windows")]
    {
        nodedeck_core::platform::windows::is_local_port_open(port)
    }
    #[cfg(target_os = "linux")]
    {
        nodedeck_core::platform::linux::is_local_port_open(port)
    }
    #[cfg(target_os = "macos")]
    {
        nodedeck_core::platform::macos::is_local_port_open(port)
    }
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
fn restart_sunshine_host(state_dir: &Path) {
    #[cfg(target_os = "windows")]
    {
        let port = read_configured_port(state_dir);
        if nodedeck_core::platform::windows::start_local_sunshine(state_dir, true) {
            let _ = nodedeck_core::platform::windows::wait_until_listening(
                port,
                std::time::Duration::from_secs(12),
            );
        }
    }
    #[cfg(target_os = "linux")]
    {
        let _ = state_dir;
        let _ = nodedeck_core::platform::linux::reload_user_sunshine(true);
    }
    #[cfg(target_os = "macos")]
    {
        let port = read_configured_port(state_dir);
        if nodedeck_core::platform::macos::start_local_sunshine(state_dir, true) {
            let _ = nodedeck_core::platform::macos::wait_until_listening(
                port,
                std::time::Duration::from_secs(12),
            );
        }
    }
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
fn restart_sunshine_host_if_running(state_dir: &Path) {
    if !is_local_sunshine_running(state_dir) {
        return;
    }
    #[cfg(target_os = "windows")]
    {
        restart_sunshine_host(state_dir);
    }
    #[cfg(target_os = "linux")]
    {
        let _ = state_dir;
        let _ = nodedeck_core::platform::linux::reload_user_sunshine(false);
    }
    #[cfg(target_os = "macos")]
    {
        restart_sunshine_host(state_dir);
    }
}

/// Resolves Sunshine Windows `libdisplaydevice` `{GUID}` for a GDI device name like `\\.\DISPLAY16`
/// by parsing the latest `"Currently available display devices:"` JSON block in `host.log`, with
/// a persistent fallback cache in `vdd_device_guid.txt` for fast single-restart activation.
#[cfg(target_os = "windows")]
fn parse_sunshine_windows_device_guid(state_dir: &Path, dev_id: &str) -> Option<String> {
    let log_path = state_dir.join("host.log");
    let text = std::fs::read_to_string(&log_path).ok()?;
    let marker = "Currently available display devices:";
    let pos = text.rfind(marker)?;
    let rest = &text[pos + marker.len()..];
    let arr_start = rest.find('[')?;
    let slice = &rest[arr_start..];
    // Find matching closing bracket of the top-level JSON array
    let mut depth: i32 = 0;
    let mut in_str = false;
    let mut esc = false;
    let mut arr_end: Option<usize> = None;
    for (idx, ch) in slice.char_indices() {
        if in_str {
            if esc {
                esc = false;
            } else if ch == '\\' {
                esc = true;
            } else if ch == '"' {
                in_str = false;
            }
            continue;
        }
        match ch {
            '"' => in_str = true,
            '[' => depth += 1,
            ']' => {
                depth -= 1;
                if depth == 0 {
                    arr_end = Some(idx + 1);
                    break;
                }
            }
            _ => {}
        }
    }
    let json_str = &slice[..arr_end?];
    let arr: serde_json::Value = serde_json::from_str(json_str).ok()?;
    let items = arr.as_array()?;
    let target_low = dev_id.trim().to_ascii_lowercase();
    // 1. Exact display_name match (e.g. "\\.\DISPLAY16")
    for item in items {
        let dname = item.get("display_name").and_then(|v| v.as_str()).unwrap_or("");
        let guid = item.get("device_id").and_then(|v| v.as_str()).unwrap_or("");
        if !guid.is_empty() && dname.trim().to_ascii_lowercase() == target_low {
            return Some(guid.to_string());
        }
    }
    // 2. Fallback: friendly_name mentioning VDD / Virtual / SudoVDA / MTT
    for item in items {
        let fname = item.get("friendly_name").and_then(|v| v.as_str()).unwrap_or("").to_ascii_lowercase();
        let guid = item.get("device_id").and_then(|v| v.as_str()).unwrap_or("");
        if !guid.is_empty()
            && (fname.contains("vdd") || fname.contains("mtt") || fname.contains("virtual") || fname.contains("sudo"))
        {
            return Some(guid.to_string());
        }
    }
    None
}

#[cfg(target_os = "windows")]
fn load_cached_vdd_guid(state_dir: &Path) -> Option<String> {
    let raw = std::fs::read_to_string(state_dir.join("vdd_device_guid.txt")).ok()?;
    let trimmed = raw.trim();
    if trimmed.starts_with('{') && trimmed.ends_with('}') && trimmed.len() >= 10 {
        Some(trimmed.to_string())
    } else {
        None
    }
}

#[cfg(target_os = "windows")]
fn save_cached_vdd_guid(state_dir: &Path, guid: &str) {
    let _ = std::fs::write(state_dir.join("vdd_device_guid.txt"), guid);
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
    const TIMER_TOPMOST_ID: usize = 0x4E45;
    const WM_ERASEBKGND: UINT = 0x0014;
    const WM_MOUSEACTIVATE: UINT = 0x0021;
    const WM_NCHITTEST: UINT = 0x0084;
    const WM_TIMER: UINT = 0x0113;
    const HTTRANSPARENT: LRESULT = -1;
    const MA_NOACTIVATE: LRESULT = 3;
    const SW_SHOWNOACTIVATE: i32 = 4;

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
    const DM_POSITION: DWORD = 0x0000_0020;
    const DM_PELSWIDTH: DWORD = 0x0008_0000;
    const DM_PELSHEIGHT: DWORD = 0x0010_0000;
    const DM_DISPLAYFREQUENCY: DWORD = 0x0040_0000;
    const CDS_UPDATEREGISTRY: DWORD = 0x0000_0001;
    const CDS_NORESET: DWORD = 0x1000_0000;
    const DISP_CHANGE_SUCCESSFUL: LONG = 0;
    const ERROR_SUCCESS: LONG = 0;
    const QDC_ONLY_ACTIVE_PATHS: UINT = 0x0000_0002;
    const DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME: u32 = 1;
    const DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME: u32 = 2;
    const DISPLAYCONFIG_PATH_ACTIVE: u32 = 0x0000_0001;
    const DISPLAYCONFIG_OUTPUT_TECHNOLOGY_LVDS: u32 = 6;
    const DISPLAYCONFIG_OUTPUT_TECHNOLOGY_DISPLAYPORT_EMBEDDED: u32 = 11;
    const DISPLAYCONFIG_OUTPUT_TECHNOLOGY_UDI_EMBEDDED: u32 = 13;
    const DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INTERNAL: u32 = 0x8000_0000;
    const SDC_TOPOLOGY_INTERNAL: u32 = 0x0000_0001;
    const SDC_TOPOLOGY_EXTEND: u32 = 0x0000_0004;
    const SDC_TOPOLOGY_EXTERNAL: u32 = 0x0000_0008;
    const SDC_USE_SUPPLIED_DISPLAY_CONFIG: u32 = 0x0000_0020;
    const SDC_APPLY: u32 = 0x0000_0080;
    const SDC_SAVE_TO_DATABASE: u32 = 0x0000_0200;
    const SDC_ALLOW_CHANGES: u32 = 0x0000_0400;

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct LUID {
        low_part: DWORD,
        high_part: LONG,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct DISPLAYCONFIG_RATIONAL {
        numerator: UINT,
        denominator: UINT,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct DISPLAYCONFIG_PATH_SOURCE_INFO {
        adapter_id: LUID,
        id: UINT,
        mode_info_idx: UINT,
        status_flags: UINT,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct DISPLAYCONFIG_PATH_TARGET_INFO {
        adapter_id: LUID,
        id: UINT,
        mode_info_idx: UINT,
        output_technology: UINT,
        rotation: UINT,
        scaling: UINT,
        refresh_rate: DISPLAYCONFIG_RATIONAL,
        scan_line_ordering: UINT,
        target_available: BOOL,
        status_flags: UINT,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct DISPLAYCONFIG_PATH_INFO {
        source_info: DISPLAYCONFIG_PATH_SOURCE_INFO,
        target_info: DISPLAYCONFIG_PATH_TARGET_INFO,
        flags: UINT,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct DISPLAYCONFIG_MODE_INFO {
        info_type: UINT,
        id: UINT,
        adapter_id: LUID,
        mode_union: [u64; 6],
    }

    impl Default for DISPLAYCONFIG_MODE_INFO {
        fn default() -> Self {
            Self {
                info_type: 0,
                id: 0,
                adapter_id: LUID::default(),
                mode_union: [0u64; 6],
            }
        }
    }

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct DISPLAYCONFIG_DEVICE_INFO_HEADER {
        r#type: UINT,
        size: UINT,
        adapter_id: LUID,
        id: UINT,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct DISPLAYCONFIG_SOURCE_DEVICE_NAME {
        header: DISPLAYCONFIG_DEVICE_INFO_HEADER,
        view_gdi_device_name: [u16; 32],
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct DISPLAYCONFIG_TARGET_DEVICE_NAME {
        header: DISPLAYCONFIG_DEVICE_INFO_HEADER,
        flags: UINT,
        output_technology: UINT,
        edid_manufacture_id: WORD,
        edid_product_code_id: WORD,
        connector_instance: UINT,
        monitor_friendly_device_name: [u16; 64],
        monitor_device_path: [u16; 128],
    }

    const _: () = assert!(std::mem::size_of::<DISPLAYCONFIG_PATH_INFO>() == 72);
    const _: () = assert!(std::mem::size_of::<DISPLAYCONFIG_MODE_INFO>() == 64);
    const _: () = assert!(std::mem::size_of::<DISPLAYCONFIG_SOURCE_DEVICE_NAME>() == 84);
    const _: () = assert!(std::mem::size_of::<DISPLAYCONFIG_TARGET_DEVICE_NAME>() == 420);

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
        fn ShowWindow(hwnd: HWND, cmd_show: i32) -> BOOL;
        fn SetTimer(hwnd: HWND, id_event: usize, elapse_ms: UINT, timer_func: *const c_void) -> usize;
        fn KillTimer(hwnd: HWND, id_event: usize) -> BOOL;
        fn FillRect(hdc: HDC, lprc: *const RECT, hbr: HBRUSH) -> i32;
        fn RegisterHotKey(hwnd: HWND, id: i32, fs_modifiers: UINT, vk: UINT) -> BOOL;
        fn UnregisterHotKey(hwnd: HWND, id: i32) -> BOOL;
        fn BeginPaint(hwnd: HWND, lp_paint: *mut PAINTSTRUCT) -> HDC;
        fn EndPaint(hwnd: HWND, lp_paint: *const PAINTSTRUCT) -> BOOL;
        fn GetClientRect(hwnd: HWND, lp_rect: *mut RECT) -> BOOL;
        fn DrawTextW(hdc: HDC, lpch_text: *const u16, cch_text: i32, lprc: *mut RECT, format: UINT) -> i32;
        fn EnumDisplayDevicesW(lp_device: *const u16, i_dev_num: DWORD, lp_display_device: *mut DISPLAY_DEVICEW, dw_flags: DWORD) -> BOOL;
        fn EnumDisplaySettingsW(lpsz_device_name: *const u16, i_mode_num: DWORD, lp_dev_mode: *mut DEVMODEW) -> BOOL;
        fn ChangeDisplaySettingsExW(
            lpsz_device_name: *const u16,
            lp_dev_mode: *mut DEVMODEW,
            hwnd: HWND,
            dwflags: DWORD,
            lparam: *mut c_void,
        ) -> LONG;
        fn GetDisplayConfigBufferSizes(
            flags: UINT,
            num_path_array_elements: *mut UINT,
            num_mode_info_array_elements: *mut UINT,
        ) -> LONG;
        fn QueryDisplayConfig(
            flags: UINT,
            num_path_array_elements: *mut UINT,
            path_array: *mut DISPLAYCONFIG_PATH_INFO,
            num_mode_info_array_elements: *mut UINT,
            mode_info_array: *mut DISPLAYCONFIG_MODE_INFO,
            current_topology_id: *mut UINT,
        ) -> LONG;
        fn DisplayConfigGetDeviceInfo(request_packet: *mut DISPLAYCONFIG_DEVICE_INFO_HEADER) -> LONG;
        fn SetDisplayConfig(
            num_path_array_elements: UINT,
            path_array: *const c_void,
            num_mode_info_array_elements: UINT,
            mode_info_array: *const c_void,
            flags: UINT,
        ) -> LONG;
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
        fn GetProcAddress(h_module: HINSTANCE, lp_proc_name: *const i8) -> *const c_void;
    }

    unsafe fn enable_per_monitor_dpi_on_thread() {
        let user32_name = to_wide("user32.dll");
        let h_user32 = GetModuleHandleW(user32_name.as_ptr());
        if h_user32 != 0 {
            let fn_name = b"SetThreadDpiAwarenessContext\0";
            let proc = GetProcAddress(h_user32, fn_name.as_ptr() as *const i8);
            if !proc.is_null() {
                type SetThreadDpiFn = unsafe extern "system" fn(isize) -> isize;
                let f: SetThreadDpiFn = std::mem::transmute(proc);
                // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 == (DPI_AWARENESS_CONTEXT)-4
                let _ = f(-4isize);
            }
        }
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
            WM_NCHITTEST => HTTRANSPARENT,
            WM_MOUSEACTIVATE => MA_NOACTIVATE,
            WM_ERASEBKGND => 1,
            WM_PAINT => {
                let mut ps: PAINTSTRUCT = std::mem::zeroed();
                let hdc = BeginPaint(hwnd, &mut ps);
                let mut rc: RECT = std::mem::zeroed();
                GetClientRect(hwnd, &mut rc);
                FillRect(hdc, &rc, GetStockObject(BLACK_BRUSH));
                SetBkMode(hdc, TRANSPARENT_BK);
                // Very subtle dark-gray notice so local user knows why the monitor is dark + exit shortcut
                SetTextColor(hdc, 0x003A_3A3A);
                let label = to_wide("NodeDeck Privacy Screen Active  |  Press Ctrl+Alt+Shift+P to Exit");
                DrawTextW(hdc, label.as_ptr(), -1, &mut rc, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
                EndPaint(hwnd, &ps);
                0
            }
            WM_DISPLAYCHANGE | WM_TIMER => {
                let x = GetSystemMetrics(SM_XVIRTUALSCREEN);
                let y = GetSystemMetrics(SM_YVIRTUALSCREEN);
                let w = GetSystemMetrics(SM_CXVIRTUALSCREEN).max(1920);
                let h = GetSystemMetrics(SM_CYVIRTUALSCREEN).max(1080);
                SetWindowPos(hwnd, HWND_TOPMOST, x, y, w, h, SWP_NOACTIVATE | SWP_SHOWWINDOW);
                ShowWindow(hwnd, SW_SHOWNOACTIVATE);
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
                KillTimer(hwnd, TIMER_TOPMOST_ID);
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
            enable_per_monitor_dpi_on_thread();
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
            ShowWindow(hwnd, SW_SHOWNOACTIVATE);
            // Re-assert HWND_TOPMOST periodically so Windows Taskbar / Start Menu / fullscreen
            // notifications can never pop above the black privacy curtain during remote sessions.
            let _ = SetTimer(hwnd, TIMER_TOPMOST_ID, 350, std::ptr::null());
            let _ = RegisterHotKey(hwnd, HOTKEY_ID_EXIT, MOD_CONTROL | MOD_ALT | MOD_SHIFT, VK_P);

            ACTIVE_HWND.store(hwnd, Ordering::SeqCst);
            if let Ok(mut g) = state().lock() {
                g.privacy_active = true;
                g.privacy_method = "wda_overlay".to_string();
                g.watchdog_saw_stream = false;
                g.watchdog_idle_ticks = 0;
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

    pub(super) fn is_preferred_open_vdd(name: &str) -> bool {
        let low = name.to_ascii_lowercase();
        let is_proprietary = low.contains("gameviewer") || low.contains("raylink") || low.contains("todesk") || low.contains("oray");
        !is_proprietary
            && (low.contains("virtual display driver")
                || low.contains("mtt")
                || low.contains("sudovda")
                || low.contains("sudo maker")
                || low.contains("iddsample")
                || low.contains("parsec"))
    }

    /// Finds the best installed Windows virtual display adapter — INCLUDING detached/inactive ones
    /// so we can automatically switch Windows to Extend topology and attach them on demand.
    /// Strongly prefers open-source controllable VDDs (Virtual Display Driver / MttVDD / SudoVDA)
    /// over proprietary third-party adapters (GameViewer / RayLink).
    /// Returns `(device_name, friendly_name, is_currently_attached)`.
    pub fn find_any_virtual_display() -> Option<(String, String, bool)> {
        unsafe {
            let mut idx: DWORD = 0;
            let mut best: Option<(u8, String, String, bool)> = None;
            loop {
                let mut dd: DISPLAY_DEVICEW = std::mem::zeroed();
                dd.cb = std::mem::size_of::<DISPLAY_DEVICEW>() as DWORD;
                if EnumDisplayDevicesW(std::ptr::null(), idx, &mut dd, 0) == 0 {
                    break;
                }
                idx += 1;
                let dev_name = from_wide(&dd.device_name);
                let adapter_str = from_wide(&dd.device_string);
                let attached = (dd.state_flags & DISPLAY_DEVICE_ATTACHED_TO_DESKTOP) != 0;

                let mut mon: DISPLAY_DEVICEW = std::mem::zeroed();
                mon.cb = std::mem::size_of::<DISPLAY_DEVICEW>() as DWORD;
                let mon_name = if EnumDisplayDevicesW(dd.device_name.as_ptr(), 0, &mut mon, 0) != 0 {
                    let s = from_wide(&mon.device_string);
                    if s.is_empty() { adapter_str.clone() } else { format!("{s} ({adapter_str})") }
                } else {
                    adapter_str.clone()
                };

                if is_virtual_adapter_name(&adapter_str) || is_virtual_adapter_name(&mon_name) {
                    let open_vdd = is_preferred_open_vdd(&adapter_str) || is_preferred_open_vdd(&mon_name);
                    let score = match (attached, open_vdd) {
                        (true, true) => 4,
                        (true, false) => 3,
                        (false, true) => 2,
                        (false, false) => 1,
                    };
                    if best.as_ref().map(|b| score > b.0).unwrap_or(true) {
                        best = Some((score, dev_name, mon_name, attached));
                    }
                }
            }
            best.map(|(_, d, m, a)| (d, m, a))
        }
    }

    pub fn ensure_extend_topology() {
        unsafe {
            let _ = SetDisplayConfig(
                0,
                std::ptr::null(),
                0,
                std::ptr::null(),
                SDC_TOPOLOGY_EXTEND | SDC_APPLY,
            );
        }
        std::thread::sleep(std::time::Duration::from_millis(350));
    }

    /// Applies resolution, refresh rate, and position (`right`/`left`/`top`/`bottom` relative to
    /// the Windows primary display) to a virtual display via `ChangeDisplaySettingsExW`.
    /// Returns `(applied_w, applied_h, applied_fps)` on success.
    pub fn configure_virtual_display_geometry(
        dev_name: &str,
        target_w: u32,
        target_h: u32,
        target_fps: u32,
        placement: &str,
    ) -> Result<(u32, u32, u32), String> {
        let wide_dev = to_wide(dev_name);

        // 1. Read primary monitor geometry so we anchor the secondary display cleanly along its edge.
        let (pri_x, pri_y, pri_w, pri_h) = {
            let mut res = (0i32, 0i32, 1920i32, 1080i32);
            unsafe {
                let mut idx: DWORD = 0;
                loop {
                    let mut dd: DISPLAY_DEVICEW = std::mem::zeroed();
                    dd.cb = std::mem::size_of::<DISPLAY_DEVICEW>() as DWORD;
                    if EnumDisplayDevicesW(std::ptr::null(), idx, &mut dd, 0) == 0 {
                        break;
                    }
                    idx += 1;
                    if (dd.state_flags & DISPLAY_DEVICE_PRIMARY_DEVICE) != 0 {
                        let mut dm: DEVMODEW = std::mem::zeroed();
                        dm.dm_size = std::mem::size_of::<DEVMODEW>() as WORD;
                        if EnumDisplaySettingsW(dd.device_name.as_ptr(), ENUM_CURRENT_SETTINGS, &mut dm) != 0 {
                            res = (
                                dm.dm_position_x,
                                dm.dm_position_y,
                                dm.dm_pels_width as i32,
                                dm.dm_pels_height as i32,
                            );
                        }
                        break;
                    }
                }
            }
            res
        };

        // 2. Pick exact or closest supported mode on the virtual display adapter.
        let mut best_dm: Option<DEVMODEW> = None;
        let mut best_score: i64 = i64::MAX;
        unsafe {
            let mut mode_idx: DWORD = 0;
            loop {
                let mut dm: DEVMODEW = std::mem::zeroed();
                dm.dm_size = std::mem::size_of::<DEVMODEW>() as WORD;
                if EnumDisplaySettingsW(wide_dev.as_ptr(), mode_idx, &mut dm) == 0 {
                    break;
                }
                mode_idx += 1;
                if dm.dm_pels_width < 800 || dm.dm_pels_height < 600 {
                    continue;
                }
                let dw = (dm.dm_pels_width as i64 - target_w as i64).abs();
                let dh = (dm.dm_pels_height as i64 - target_h as i64).abs();
                let df = (dm.dm_display_frequency as i64 - target_fps as i64).abs();
                let score = (dw + dh) * 100 + df;
                if score < best_score {
                    best_score = score;
                    best_dm = Some(dm);
                }
            }
        }

        let mut dm: DEVMODEW = unsafe {
            let mut cur: DEVMODEW = std::mem::zeroed();
            cur.dm_size = std::mem::size_of::<DEVMODEW>() as WORD;
            if let Some(m) = best_dm {
                m
            } else if EnumDisplaySettingsW(wide_dev.as_ptr(), ENUM_CURRENT_SETTINGS, &mut cur) != 0 {
                cur
            } else {
                cur.dm_pels_width = target_w.clamp(800, 3840);
                cur.dm_pels_height = target_h.clamp(600, 2160);
                cur.dm_display_frequency = target_fps.clamp(30, 165);
                cur
            }
        };

        let vw = dm.dm_pels_width.max(800) as i32;
        let vh = dm.dm_pels_height.max(600) as i32;
        let (pos_x, pos_y) = match placement {
            "left" => (pri_x - vw, pri_y + (pri_h - vh) / 2),
            "top" => (pri_x + (pri_w - vw) / 2, pri_y - vh),
            "bottom" => (pri_x + (pri_w - vw) / 2, pri_y + pri_h),
            _ => (pri_x + pri_w, pri_y + (pri_h - vh) / 2),
        };

        dm.dm_position_x = pos_x;
        dm.dm_position_y = pos_y;
        dm.dm_fields = DM_POSITION | DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;

        let rc1 = unsafe {
            ChangeDisplaySettingsExW(
                wide_dev.as_ptr(),
                &mut dm,
                0,
                CDS_UPDATEREGISTRY | CDS_NORESET,
                std::ptr::null_mut(),
            )
        };
        if rc1 != DISP_CHANGE_SUCCESSFUL {
            // Retry position-only in case the driver rejects custom frequency/resolution changes
            dm.dm_fields = DM_POSITION;
            let rc_pos = unsafe {
                ChangeDisplaySettingsExW(
                    wide_dev.as_ptr(),
                    &mut dm,
                    0,
                    CDS_UPDATEREGISTRY | CDS_NORESET,
                    std::ptr::null_mut(),
                )
            };
            if rc_pos != DISP_CHANGE_SUCCESSFUL {
                return Err(format!("ChangeDisplaySettingsExW stage 1 failed (code {rc1}/{rc_pos})"));
            }
        }
        let rc2 = unsafe {
            ChangeDisplaySettingsExW(
                std::ptr::null(),
                std::ptr::null_mut(),
                0,
                0,
                std::ptr::null_mut(),
            )
        };
        if rc2 != DISP_CHANGE_SUCCESSFUL {
            return Err(format!("ChangeDisplaySettingsExW commit failed (code {rc2})"));
        }
        Ok((dm.dm_pels_width, dm.dm_pels_height, dm.dm_display_frequency.max(60)))
    }

    fn is_internal_output_tech(tech: UINT) -> bool {
        tech == DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INTERNAL
            || tech == DISPLAYCONFIG_OUTPUT_TECHNOLOGY_DISPLAYPORT_EMBEDDED
            || tech == DISPLAYCONFIG_OUTPUT_TECHNOLOGY_UDI_EMBEDDED
            || tech == DISPLAYCONFIG_OUTPUT_TECHNOLOGY_LVDS
    }

    fn is_ccd_virtual_target_name(name: &str) -> bool {
        let low = name.to_ascii_lowercase();
        low.contains("virtual display")
            || low.contains("mttvdd")
            || low.contains("mtt")
            || low.contains("sudovda")
            || low.contains("iddsample")
            || is_virtual_adapter_name(name)
    }

    fn is_virtual_display_still_attached(dev_name: &str) -> bool {
        enumerate_displays()
            .iter()
            .any(|d| d.is_virtual && d.id.eq_ignore_ascii_case(dev_name))
    }

    fn detach_via_ccd(dev_name: &str) -> bool {
        unsafe {
            let mut num_paths: UINT = 0;
            let mut num_modes: UINT = 0;
            let sz_rc = GetDisplayConfigBufferSizes(
                QDC_ONLY_ACTIVE_PATHS,
                &mut num_paths,
                &mut num_modes,
            );
            if sz_rc != ERROR_SUCCESS || num_paths == 0 {
                eprintln!(
                    "[display_privacy] GetDisplayConfigBufferSizes failed (rc={sz_rc}, paths={num_paths})"
                );
                return false;
            }
            let mut paths = vec![DISPLAYCONFIG_PATH_INFO::default(); num_paths as usize];
            let mut modes = vec![DISPLAYCONFIG_MODE_INFO::default(); num_modes as usize];
            let q_rc = QueryDisplayConfig(
                QDC_ONLY_ACTIVE_PATHS,
                &mut num_paths,
                paths.as_mut_ptr(),
                &mut num_modes,
                modes.as_mut_ptr(),
                std::ptr::null_mut(),
            );
            if q_rc != ERROR_SUCCESS {
                eprintln!("[display_privacy] QueryDisplayConfig failed (rc={q_rc})");
                return false;
            }
            paths.truncate(num_paths as usize);
            modes.truncate(num_modes as usize);

            let mut matched_indices: Vec<usize> = Vec::new();
            let mut physical_indices: Vec<usize> = Vec::new();

            for (idx, p) in paths.iter().enumerate() {
                if (p.flags & DISPLAYCONFIG_PATH_ACTIVE) == 0 {
                    continue;
                }
                let mut src_name: DISPLAYCONFIG_SOURCE_DEVICE_NAME = std::mem::zeroed();
                src_name.header.r#type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
                src_name.header.size = std::mem::size_of::<DISPLAYCONFIG_SOURCE_DEVICE_NAME>() as UINT;
                src_name.header.adapter_id = p.source_info.adapter_id;
                src_name.header.id = p.source_info.id;
                let gdi_name = if DisplayConfigGetDeviceInfo(&mut src_name.header) == ERROR_SUCCESS {
                    from_wide(&src_name.view_gdi_device_name)
                } else {
                    String::new()
                };

                let mut tgt_name: DISPLAYCONFIG_TARGET_DEVICE_NAME = std::mem::zeroed();
                tgt_name.header.r#type = DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME;
                tgt_name.header.size = std::mem::size_of::<DISPLAYCONFIG_TARGET_DEVICE_NAME>() as UINT;
                tgt_name.header.adapter_id = p.target_info.adapter_id;
                tgt_name.header.id = p.target_info.id;
                let (friendly, dev_path) =
                    if DisplayConfigGetDeviceInfo(&mut tgt_name.header) == ERROR_SUCCESS {
                        (
                            from_wide(&tgt_name.monitor_friendly_device_name),
                            from_wide(&tgt_name.monitor_device_path),
                        )
                    } else {
                        (String::new(), String::new())
                    };

                let matches_gdi = !dev_name.is_empty() && gdi_name.eq_ignore_ascii_case(dev_name);
                let matches_virt_name = is_ccd_virtual_target_name(&friendly)
                    || is_ccd_virtual_target_name(&dev_path);

                if matches_gdi || matches_virt_name {
                    matched_indices.push(idx);
                } else {
                    physical_indices.push(idx);
                }
            }

            if matched_indices.is_empty() {
                return !is_virtual_display_still_attached(dev_name);
            }
            if physical_indices.is_empty() {
                // Never deactivate the sole remaining display path.
                eprintln!(
                    "[display_privacy] Refusing to detach {dev_name} via CCD: no active physical path would remain"
                );
                return false;
            }

            for idx in &matched_indices {
                paths[*idx].flags &= !DISPLAYCONFIG_PATH_ACTIVE;
            }

            let apply_rc = SetDisplayConfig(
                paths.len() as UINT,
                paths.as_ptr() as *const c_void,
                modes.len() as UINT,
                modes.as_ptr() as *const c_void,
                SDC_APPLY
                    | SDC_USE_SUPPLIED_DISPLAY_CONFIG
                    | SDC_ALLOW_CHANGES
                    | SDC_SAVE_TO_DATABASE,
            );
            std::thread::sleep(std::time::Duration::from_millis(250));
            if apply_rc == ERROR_SUCCESS && !is_virtual_display_still_attached(dev_name) {
                return true;
            }
            eprintln!(
                "[display_privacy] CCD SetDisplayConfig explicit detach for {dev_name} returned rc={apply_rc}"
            );

            // Fallback when only 1 physical monitor exists: switch topology directly to INTERNAL or EXTERNAL.
            if physical_indices.len() == 1 {
                let phys_tech = paths[physical_indices[0]].target_info.output_technology;
                let (primary_topo, secondary_topo) = if is_internal_output_tech(phys_tech) {
                    (SDC_TOPOLOGY_INTERNAL, SDC_TOPOLOGY_EXTERNAL)
                } else {
                    (SDC_TOPOLOGY_EXTERNAL, SDC_TOPOLOGY_INTERNAL)
                };
                let fb1 = SetDisplayConfig(
                    0,
                    std::ptr::null(),
                    0,
                    std::ptr::null(),
                    SDC_APPLY | primary_topo,
                );
                std::thread::sleep(std::time::Duration::from_millis(300));
                if fb1 == ERROR_SUCCESS && !is_virtual_display_still_attached(dev_name) {
                    return true;
                }
                let fb2 = SetDisplayConfig(
                    0,
                    std::ptr::null(),
                    0,
                    std::ptr::null(),
                    SDC_APPLY | secondary_topo,
                );
                std::thread::sleep(std::time::Duration::from_millis(300));
                if fb2 == ERROR_SUCCESS && !is_virtual_display_still_attached(dev_name) {
                    return true;
                }
                eprintln!(
                    "[display_privacy] CCD topology fallback failed for {dev_name} (rc1={fb1}, rc2={fb2})"
                );
            }
        }
        !is_virtual_display_still_attached(dev_name)
    }

    /// Detaches a Windows virtual display (`\\.\DISPLAYx`) using `ChangeDisplaySettingsExW`,
    /// falling back to real Win32 CCD (`QueryDisplayConfig` + `SetDisplayConfig`) whenever
    /// GDI fails or the virtual monitor remains attached. Returns `true` iff verified detached.
    pub fn detach_virtual_display(dev_name: &str) -> bool {
        let wide_dev = to_wide(dev_name);
        let (rc1, rc2) = unsafe {
            let mut dm: DEVMODEW = std::mem::zeroed();
            dm.dm_size = std::mem::size_of::<DEVMODEW>() as WORD;
            dm.dm_fields = DM_POSITION | DM_PELSWIDTH | DM_PELSHEIGHT;
            dm.dm_pels_width = 0;
            dm.dm_pels_height = 0;
            let r1 = ChangeDisplaySettingsExW(
                wide_dev.as_ptr(),
                &mut dm,
                0,
                CDS_UPDATEREGISTRY | CDS_NORESET,
                std::ptr::null_mut(),
            );
            let r2 = ChangeDisplaySettingsExW(
                std::ptr::null(),
                std::ptr::null_mut(),
                0,
                0,
                std::ptr::null_mut(),
            );
            (r1, r2)
        };
        std::thread::sleep(std::time::Duration::from_millis(180));

        if rc1 != DISP_CHANGE_SUCCESSFUL
            || rc2 != DISP_CHANGE_SUCCESSFUL
            || is_virtual_display_still_attached(dev_name)
        {
            let _ = detach_via_ccd(dev_name);
        }

        let still_attached = is_virtual_display_still_attached(dev_name);
        if still_attached {
            eprintln!(
                "[display_privacy] WARNING: virtual display {dev_name} is STILL attached after ChangeDisplaySettingsExW (rc1={rc1}, rc2={rc2}) and CCD SetDisplayConfig"
            );
        }
        !still_attached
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

    fn connected_physical_x11_outputs() -> Option<Vec<String>> {
        let out = run_xrandr(&["--query"]).ok()?;
        if !out.status.success() {
            return None;
        }
        let txt = String::from_utf8_lossy(&out.stdout);
        let mut phys = Vec::new();
        for line in txt.lines() {
            if !line.contains(" connected") {
                continue;
            }
            let Some(name) = line.split_whitespace().next() else { continue };
            let low = name.to_ascii_lowercase();
            let is_virt = low.starts_with("virtual")
                || low.starts_with("dvi-i-")
                || low.contains("vkms")
                || low.contains("evdi");
            if !is_virt {
                phys.push(name.to_string());
            }
        }
        Some(phys)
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
            let (saved_sysfs, used_bctl, saved_ddc, saved_xrandr) = {
                let mut g = state().lock().unwrap();
                g.privacy_active = false;
                g.privacy_method = "none".to_string();
                let s = std::mem::take(&mut g.saved_sysfs_backlight);
                let b = g.saved_brightnessctl;
                g.saved_brightnessctl = false;
                let d = g.saved_ddc_vcp10.take();
                let xr = std::mem::take(&mut g.saved_xrandr_outputs);
                (s, b, d, xr)
            };
            for out_name in saved_xrandr {
                let _ = run_xrandr(&["--output", &out_name, "--brightness", "1"]);
            }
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
            return (true, "none".to_string(), "隐私屏已关闭，显示器已恢复".to_string());
        }

        let mut methods: Vec<&str> = Vec::new();

        // 0. Check physical X11 outputs:
        //    - If X11 is reachable and ZERO physical monitors are connected (headless GPU server),
        //      report honest headless privacy protection.
        //    - Otherwise zero CRTC hardware LUT (`xrandr --output <phys> --brightness 0`), which
        //      blanks physical monitors at scan-out while X11 framebuffer capture (x11grab / Sunshine)
        //      continues streaming at 100% full brightness!
        if let Some(phys_outputs) = connected_physical_x11_outputs() {
            if phys_outputs.is_empty() {
                let mut g = state().lock().unwrap();
                g.privacy_active = true;
                g.privacy_method = "headless_no_physical_display".to_string();
                g.watchdog_saw_stream = false;
                g.watchdog_idle_ticks = 0;
                return (
                    true,
                    "headless_no_physical_display".to_string(),
                    "当前 Linux 主机无物理显示器连接，画面仅向远程输出".to_string(),
                );
            }
            let mut blanked_xrandr = Vec::new();
            for out_name in phys_outputs {
                if let Ok(res) = run_xrandr(&["--output", &out_name, "--brightness", "0"]) {
                    if res.status.success() {
                        blanked_xrandr.push(out_name);
                    }
                }
            }
            if !blanked_xrandr.is_empty() {
                let mut g = state().lock().unwrap();
                for name in blanked_xrandr {
                    if !g.saved_xrandr_outputs.contains(&name) {
                        g.saved_xrandr_outputs.push(name);
                    }
                }
                methods.push("xrandr_lut");
            }
        }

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
        if !methods.contains(&"backlight") {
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
            g.watchdog_saw_stream = false;
            g.watchdog_idle_ticks = 0;
            return (
                true,
                method,
                "隐私屏已开启（已黑屏物理显示器硬件输出，远程串流画质不受影响）".to_string(),
            );
        }

        (
            false,
            "none".to_string(),
            "当前 Linux 物理显示器未检测到可控硬件输出（xrandr/brightnessctl/ddcutil）；建议在主机配置中启用「独立虚拟显示器 (:99)」实现物理彻底隔离。".to_string(),
        )
    }

    fn x11_env() -> (String, String) {
        let display = std::env::var("DISPLAY")
            .ok()
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| ":0".to_string());
        let xauth = std::env::var("XAUTHORITY")
            .ok()
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| {
                let uid = std::env::var("UID").unwrap_or_else(|_| "1000".to_string());
                let gdm = format!("/run/user/{uid}/gdm/Xauthority");
                if Path::new(&gdm).exists() {
                    gdm
                } else {
                    dirs::home_dir()
                        .unwrap_or_else(|| std::path::PathBuf::from("/tmp"))
                        .join(".Xauthority")
                        .to_string_lossy()
                        .into_owned()
                }
            });
        (display, xauth)
    }

    fn run_xrandr(args: &[&str]) -> std::io::Result<std::process::Output> {
        let (display, xauth) = x11_env();
        let mut cmd = Command::new("xrandr");
        cmd.env("DISPLAY", &display);
        if Path::new(&xauth).exists() {
            cmd.env("XAUTHORITY", &xauth);
        }
        cmd.args(args);
        cmd.output()
    }

    pub fn clamp_linux_virtual_dims(w: u32, h: u32) -> (u32, u32) {
        let mut fw = w.max(800) as f64;
        let mut fh = h.max(600) as f64;
        let scale = (2560.0 / fw).min(1440.0 / fh).min(1.0);
        fw *= scale;
        fh *= scale;
        let cw = (((fw.round() as u32) / 8) * 8).clamp(800, 2560);
        let ch = (((fh.round() as u32) / 8) * 8).clamp(600, 1440);
        (cw, ch)
    }

    /// Detects an available X11 virtual RandR output (`VIRTUAL*`, `Virtual-*`, `DVI-I-*` from VKMS/EVDI)
    /// along with its 0-based XRandR output index (matching Sunshine's `x11grab.cpp` `output_name` index),
    /// its built-in mode names, and the current primary connected physical output.
    pub fn find_x11_virtual_detail() -> (Option<(String, usize, Vec<String>)>, Option<String>) {
        let Ok(out) = run_xrandr(&["--query"]) else {
            return (None, None);
        };
        let txt = String::from_utf8_lossy(&out.stdout);
        let mut primary: Option<String> = None;
        let mut first_connected: Option<String> = None;
        let mut virtual_out: Option<(String, usize, Vec<String>)> = None;
        let mut output_idx: usize = 0;
        let mut cur_is_virt = false;
        for line in txt.lines() {
            if line.starts_with(' ') || line.starts_with('\t') {
                if cur_is_virt {
                    if let Some(m) = line.split_whitespace().next() {
                        if let Some((_, _, ref mut modes)) = virtual_out {
                            modes.push(m.to_string());
                        }
                    }
                }
                continue;
            }
            let parts: Vec<&str> = line.split_whitespace().collect();
            if parts.len() < 2 {
                cur_is_virt = false;
                continue;
            }
            let name = parts[0];
            let status = parts[1];
            if status != "connected" && status != "disconnected" {
                cur_is_virt = false;
                continue;
            }
            let idx = output_idx;
            output_idx += 1;
            cur_is_virt = false;
            let low = name.to_ascii_lowercase();
            let is_virt_name = low.starts_with("virtual")
                || low.starts_with("dvi-i-")
                || low.contains("vkms")
                || low.contains("evdi");
            if is_virt_name {
                if virtual_out.is_none() || status == "connected" {
                    virtual_out = Some((name.to_string(), idx, Vec::new()));
                    cur_is_virt = true;
                }
                continue;
            }
            if status == "connected" {
                if first_connected.is_none() {
                    first_connected = Some(name.to_string());
                }
                if line.contains(" primary ") {
                    primary = Some(name.to_string());
                }
            }
        }
        (virtual_out, primary.or(first_connected))
    }

    pub fn find_x11_virtual_and_primary() -> (Option<String>, Option<String>) {
        let (v, p) = find_x11_virtual_detail();
        (v.map(|(n, _, _)| n), p)
    }

    pub fn find_x11_output_index(target_name: &str) -> Option<usize> {
        let Ok(out) = run_xrandr(&["--query"]) else {
            return None;
        };
        let txt = String::from_utf8_lossy(&out.stdout);
        let mut output_idx: usize = 0;
        for line in txt.lines() {
            if line.starts_with(' ') || line.starts_with('\t') {
                continue;
            }
            let parts: Vec<&str> = line.split_whitespace().collect();
            if parts.len() < 2 {
                continue;
            }
            let name = parts[0];
            let status = parts[1];
            if status != "connected" && status != "disconnected" {
                continue;
            }
            if name.eq_ignore_ascii_case(target_name) {
                return Some(output_idx);
            }
            output_idx += 1;
        }
        None
    }

    /// Returns the 0-based XRandR output index of the primary connected physical monitor
    /// so Sunshine's `x11grab.cpp` (`output_name = N`) binds exclusively to that monitor
    /// instead of falling back to `id: 0` (which captures the entire multi-monitor X11 root screen).
    pub fn find_x11_primary_index() -> Option<usize> {
        let Ok(out) = run_xrandr(&["--query"]) else {
            return None;
        };
        let txt = String::from_utf8_lossy(&out.stdout);
        let mut output_idx: usize = 0;
        let mut primary_idx: Option<usize> = None;
        let mut first_phys_idx: Option<usize> = None;
        for line in txt.lines() {
            if line.starts_with(' ') || line.starts_with('\t') {
                continue;
            }
            let parts: Vec<&str> = line.split_whitespace().collect();
            if parts.len() < 2 {
                continue;
            }
            let name = parts[0];
            let status = parts[1];
            if status != "connected" && status != "disconnected" {
                continue;
            }
            let idx = output_idx;
            output_idx += 1;
            let low = name.to_ascii_lowercase();
            let is_virt = low.starts_with("virtual")
                || low.starts_with("dvi-i-")
                || low.contains("vkms")
                || low.contains("evdi");
            if is_virt || status != "connected" {
                continue;
            }
            if first_phys_idx.is_none() {
                first_phys_idx = Some(idx);
            }
            if line.contains(" primary ") {
                primary_idx = Some(idx);
            }
        }
        primary_idx.or(first_phys_idx)
    }

    pub fn enable_x11_virtual_display(
        width: u32,
        height: u32,
        fps: u32,
        placement: &str,
        reassert_mode: bool,
    ) -> Result<(String, usize, u32, u32), String> {
        let (virt_opt, primary_opt) = find_x11_virtual_detail();
        let Some((virt, virt_idx, builtin_modes)) = virt_opt else {
            return Err("未检测到 X11 虚拟输出接口（可加载 `sudo modprobe vkms` 或安装 `evdi-dkms` 启用 Linux 扩展副屏，或在主机配置切换为独立虚拟屏 :99）".to_string());
        };
        let (w, h) = clamp_linux_virtual_dims(width, height);
        let hz = fps.clamp(30, 120);
        let native_mode = format!("{w}x{h}");
        let chosen_mode = if builtin_modes.iter().any(|m| m == &native_mode) {
            native_mode
        } else {
            let mode_name = format!("ND_{w}x{h}_{hz}");
            if let Ok(cvt_out) = Command::new("cvt")
                .args([&w.to_string(), &h.to_string(), &hz.to_string()])
                .output()
            {
                let txt = String::from_utf8_lossy(&cvt_out.stdout);
                if let Some(mline) = txt.lines().find(|l| l.trim_start().starts_with("Modeline ")) {
                    let tokens: Vec<&str> = mline.split_whitespace().collect();
                    if tokens.len() >= 12 {
                        let mut newmode_args: Vec<&str> = vec!["--newmode", &mode_name];
                        newmode_args.extend_from_slice(&tokens[2..]);
                        let _ = run_xrandr(&newmode_args);
                        let _ = run_xrandr(&["--addmode", &virt, &mode_name]);
                    }
                }
            }
            mode_name
        };

        let pos_flag = match placement {
            "left" => "--left-of",
            "top" => "--above",
            "bottom" => "--below",
            _ => "--right-of",
        };
        let mut args: Vec<&str> = vec!["--output", &virt, "--mode", &chosen_mode];
        let primary_ref;
        if let Some(pri) = primary_opt {
            primary_ref = pri;
            args.push(pos_flag);
            args.push(&primary_ref);
        }
        let apply = run_xrandr(&args);
        let ok = apply.as_ref().map(|o| o.status.success()).unwrap_or(false);
        if ok && reassert_mode {
            // Prevent GNOME Shell / Mutter from reverting a newly enabled output to 1024x768.
            std::thread::sleep(std::time::Duration::from_millis(450));
            let _ = run_xrandr(&args);
        }
        if !ok {
            // Fallback to `--auto` if custom modeline was rejected by driver
            let mut auto_args: Vec<&str> = vec!["--output", &virt, "--auto"];
            if let Some((_, Some(pri))) = Some(find_x11_virtual_and_primary()) {
                let p = pri;
                auto_args.push(pos_flag);
                auto_args.push(&p);
                let out2 = run_xrandr(&auto_args)
                    .map_err(|e| format!("xrandr 执行失败: {e}"))?;
                if !out2.status.success() {
                    return Err(format!(
                        "启用 Linux 扩展虚拟副屏 {virt} 失败: {}",
                        String::from_utf8_lossy(&out2.stderr).trim()
                    ));
                }
            } else {
                let out2 = run_xrandr(&["--output", &virt, "--auto"])
                    .map_err(|e| format!("xrandr 执行失败: {e}"))?;
                if !out2.status.success() {
                    return Err(format!(
                        "启用 Linux 扩展虚拟副屏 {virt} 失败: {}",
                        String::from_utf8_lossy(&out2.stderr).trim()
                    ));
                }
            }
        }
        Ok((virt, virt_idx, w, h))
    }

    pub fn disable_x11_virtual_display(virt: &str) {
        if !virt.is_empty() {
            let _ = run_xrandr(&["--output", virt, "--off"]);
        }
    }
}

// =============================================================================
// macOS Implementation (NodeDeckDisplay.m + CoreGraphics)
// =============================================================================

#[cfg(target_os = "macos")]
mod macos_impl {
    use super::*;
    use std::ffi::{c_char, CStr, CString};

    type CGDirectDisplayID = u32;
    type CGError = i32;

    extern "C" {
        // NodeDeckDisplay.m (crates/nodedeck-engine/native/macos_display)
        pub fn nd_vdisplay_create(
            name: *const c_char,
            width: u32,
            height: u32,
            refresh_rate: f64,
            hi_dpi: bool,
        ) -> u32;
        pub fn nd_vdisplay_position(display_id: u32, placement: i32) -> i32;
        pub fn nd_vdisplay_mirror_primary(display_id: u32) -> i32;
        pub fn nd_vdisplay_destroy();
        pub fn nd_vdisplay_current_id() -> u32;
        pub fn nd_vdisplay_is_supported() -> bool;

        pub fn nd_display_get_brightness(display_id: u32, out_brightness: *mut f32) -> i32;
        pub fn nd_display_set_brightness(display_id: u32, brightness: f32) -> i32;
        pub fn nd_display_set_blackout_lut(exclude_display_id: u32) -> i32;
        pub fn nd_display_restore_lut();

        pub fn nd_ddc_dim_all_external() -> i32;
        pub fn nd_ddc_restore_all_external();

        pub fn nd_privacy_register_escape_hotkey(callback: extern "C" fn());
        pub fn nd_privacy_unregister_escape_hotkey();
        pub fn nd_privacy_curtain_show(exclude_display_id: u32);
        pub fn nd_privacy_curtain_hide();
        pub fn nd_privacy_curtain_is_active() -> bool;

        // CoreGraphics
        fn CGGetOnlineDisplayList(
            max_displays: u32,
            online_displays: *mut CGDirectDisplayID,
            display_count: *mut u32,
        ) -> CGError;
        fn CGGetActiveDisplayList(
            max_displays: u32,
            active_displays: *mut CGDirectDisplayID,
            display_count: *mut u32,
        ) -> CGError;
        fn CGMainDisplayID() -> CGDirectDisplayID;
        fn CGDisplayPixelsWide(display: CGDirectDisplayID) -> usize;
        fn CGDisplayPixelsHigh(display: CGDirectDisplayID) -> usize;
        fn CGDisplayIsBuiltin(display: CGDirectDisplayID) -> u32;
    }

    extern "C" fn on_escape_hotkey() {
        let _ = set_privacy(false);
    }

    pub fn placement_code(placement: &str) -> i32 {
        match placement {
            "left" => 1,
            "top" => 2,
            "bottom" => 3,
            _ => 0, // right
        }
    }

    pub fn active_display_ids() -> Vec<u32> {
        let mut ids = [0u32; 16];
        let mut count: u32 = 0;
        let rc = unsafe { CGGetActiveDisplayList(16, ids.as_mut_ptr(), &mut count) };
        if rc != 0 {
            return Vec::new();
        }
        ids[..(count as usize).min(16)].to_vec()
    }

    pub fn online_display_ids() -> Vec<u32> {
        let mut ids = [0u32; 16];
        let mut count: u32 = 0;
        let rc = unsafe { CGGetOnlineDisplayList(16, ids.as_mut_ptr(), &mut count) };
        if rc != 0 {
            return Vec::new();
        }
        ids[..(count as usize).min(16)].to_vec()
    }

    fn display_name(did: u32, is_virtual: bool, is_builtin: bool) -> String {
        let mut buf = [0u8; 256];
        let len = unsafe {
            crate::macos_native::nd_macos_display_name(
                did,
                buf.as_mut_ptr() as *mut c_char,
                buf.len(),
            )
        };
        if len > 0 {
            if let Ok(s) = unsafe { CStr::from_ptr(buf.as_ptr() as *const c_char) }.to_str() {
                if !s.trim().is_empty() {
                    return s.to_string();
                }
            }
        }
        if is_virtual {
            "NodeDeck Virtual".to_string()
        } else if is_builtin {
            "Built-in Display".to_string()
        } else {
            format!("Display {did}")
        }
    }

    pub fn list_displays() -> Vec<HostDisplayInfo> {
        let ids = active_display_ids();
        let main_id = unsafe { CGMainDisplayID() };
        let active_vid = unsafe { nd_vdisplay_current_id() };
        let mut out = Vec::with_capacity(ids.len());
        for did in ids {
            let is_builtin = unsafe { CGDisplayIsBuiltin(did) } != 0;
            let is_virtual = active_vid != 0 && did == active_vid;
            let mut b: f32 = -1.0;
            let supports_backlight =
                !is_virtual && unsafe { nd_display_get_brightness(did, &mut b) } == 0;
            let width = unsafe { CGDisplayPixelsWide(did) } as i32;
            let height = unsafe { CGDisplayPixelsHigh(did) } as i32;
            out.push(HostDisplayInfo {
                id: did.to_string(),
                name: display_name(did, is_virtual, is_builtin),
                width,
                height,
                is_virtual,
                is_primary: did == main_id,
                is_builtin,
                supports_backlight,
            });
        }
        out
    }

    pub fn primary_dims() -> (u32, u32) {
        let main_id = unsafe { CGMainDisplayID() };
        if main_id != 0 {
            let w = unsafe { CGDisplayPixelsWide(main_id) } as u32;
            let h = unsafe { CGDisplayPixelsHigh(main_id) } as u32;
            if w > 0 && h > 0 {
                let cw = w.clamp(1280, 3840) & !15;
                let ch = h.clamp(720, 2160) & !15;
                return (cw.max(1280), ch.max(720));
            }
        }
        (1920, 1080)
    }

    /// Decides whether macOS Privacy Screen should activate the `NSWindowSharingNone` pure-black
    /// curtain at `CGShieldingWindowLevel()` and which `exclude_display_id` to skip (0 = cover all).
    ///
    /// - Isolated virtual display (`active_vid != 0 && active_vmode == "isolated"`): always show
    ///   curtain on physical monitors, excluding `active_vid`.
    /// - External / non-Apple physical monitor without built-in `DisplayServices` backlight control
    ///   (e.g. `P275MV 1920x1080`, `dimmed_count < physical_count`): always show `NSWindowSharingNone`
    ///   curtain so the physical panel is guaranteed pure black locally even when DDC/CI or gamma LUT
    ///   is ignored by HDR/DP pipelines, while Sunshine / ScreenCaptureKit captures right through it.
    /// - Any fallback case where no hardware blanking layer succeeded on a physical display.
    pub fn decide_curtain_policy(
        active_vid: u32,
        active_vmode: &str,
        physical_count: usize,
        dimmed_count: i32,
        ddc_dimmed: i32,
        lut_blanked: i32,
    ) -> (bool, u32) {
        let is_isolated = active_vid != 0 && active_vmode == "isolated";
        let has_uncontrolled_physical = physical_count > (dimmed_count.max(0) as usize);
        let no_hardware_blank =
            physical_count > 0 && dimmed_count <= 0 && ddc_dimmed <= 0 && lut_blanked <= 0;
        let should_show = is_isolated || has_uncontrolled_physical || no_hardware_blank;
        let exclude_id = if active_vid != 0
            && (active_vmode == "isolated" || active_vmode == "extend")
        {
            active_vid
        } else {
            0
        };
        (should_show, exclude_id)
    }

    /// 4-layer macOS Privacy Screen:
    /// 1. DisplayServices built-in hardware backlight = 0.0 (MacBook / Apple displays)
    /// 2. IOAVService DDC/CI VCP 0x10 = 0 (external monitors supporting DDC/CI)
    /// 3. Hardware scan-out gamma LUT blackout (`CGSetDisplayTransferByFormula`)
    /// 4. Pure-black click-through `NSWindow` at `CGShieldingWindowLevel()` with
    ///    `NSWindowSharingNone` (omitted from ScreenCaptureKit / Sunshine capture, guaranteeing
    ///    reliable local blackout on external monitors like `P275MV` without built-in backlight).
    pub fn set_privacy(enabled: bool) -> (bool, String) {
        if !enabled {
            unsafe { nd_privacy_unregister_escape_hotkey() };
            let to_restore: Vec<(u32, f32)> = {
                let mut g = state().lock().unwrap();
                let saved: Vec<(u32, f32)> = g.macos_saved_brightness.drain().collect();
                g.privacy_active = false;
                g.privacy_method = "none".to_string();
                saved
            };
            unsafe {
                nd_display_restore_lut();
                for (did, level) in to_restore {
                    let _ = nd_display_set_brightness(did, level);
                }
                nd_ddc_restore_all_external();
                nd_privacy_curtain_hide();
            }
            return (true, "隐私屏已关闭，显示器已恢复".to_string());
        }

        let active_vid = unsafe { nd_vdisplay_current_id() };
        let active_vmode = state().lock().unwrap().virtual_display_mode.clone();
        let physical_ids: Vec<u32> = online_display_ids()
            .into_iter()
            .filter(|&id| active_vid == 0 || id != active_vid)
            .collect();

        // Layer 1: DisplayServices hardware backlight = 0.0 on built-in / Apple displays
        let mut dimmed_count = 0i32;
        let mut newly_saved: Vec<(u32, f32)> = Vec::new();
        for &did in &physical_ids {
            let mut cur: f32 = 0.75;
            if unsafe { nd_display_get_brightness(did, &mut cur) } == 0 {
                newly_saved.push((did, cur.max(0.05)));
                if unsafe { nd_display_set_brightness(did, 0.0) } == 0 {
                    dimmed_count += 1;
                }
            }
        }

        // Layer 2: External monitor DDC/CI VCP 0x10 backlight = 0
        let ddc_dimmed = unsafe { nd_ddc_dim_all_external() };

        // Layer 3: Hardware scan-out gamma LUT blackout on ALL online physical displays
        let lut_blanked = unsafe { nd_display_set_blackout_lut(active_vid) };

        // Layer 4: ScreenCaptureKit-invisible NSWindow black curtain (`NSWindowSharingNone` at
        // `CGShieldingWindowLevel()`). Covers isolated virtual-display setups AND external
        // physical monitors lacking built-in backlight control (e.g. P275MV 1920x1080).
        let (should_show_curtain, curtain_exclude_id) = decide_curtain_policy(
            active_vid,
            &active_vmode,
            physical_ids.len(),
            dimmed_count,
            ddc_dimmed,
            lut_blanked,
        );
        let mut used_curtain = false;
        if should_show_curtain {
            unsafe {
                nd_privacy_curtain_show(curtain_exclude_id);
                used_curtain = nd_privacy_curtain_is_active();
            }
        }

        if lut_blanked > 0 || dimmed_count > 0 || ddc_dimmed > 0 || used_curtain {
            let mut parts: Vec<&str> = Vec::new();
            if dimmed_count > 0 {
                parts.push("backlight");
            }
            if ddc_dimmed > 0 {
                parts.push("ddc_backlight");
            }
            if lut_blanked > 0 {
                parts.push("gamma_lut");
            }
            if used_curtain {
                if active_vid != 0 && active_vmode == "isolated" {
                    parts.push("virtual_curtain");
                } else {
                    parts.push("sharing_none_curtain");
                }
            }
            let method = parts.join("+");
            {
                let mut g = state().lock().unwrap();
                for (k, v) in newly_saved {
                    g.macos_saved_brightness.entry(k).or_insert(v);
                }
                g.privacy_active = true;
                g.privacy_method = method;
                g.watchdog_saw_stream = false;
                g.watchdog_idle_ticks = 0;
            }
            unsafe { nd_privacy_register_escape_hotkey(on_escape_hotkey) };
            let msg = if used_curtain && active_vid != 0 && active_vmode == "isolated" {
                "隐私屏已开启（隔离虚拟屏 + 物理显示器已彻底黑屏，按 Ctrl+Option+Shift+P 可本地退出）"
            } else if used_curtain {
                "隐私屏已开启（物理外接显示器已通过免采集隐私幕布纯黑保护，远程画面不受影响；按 Ctrl+Option+Shift+P 可本地退出）"
            } else if ddc_dimmed > 0 || dimmed_count > 0 {
                "隐私屏已开启（物理显示器已纯黑 + 背光归零，远程画面不受影响；按 Ctrl+Option+Shift+P 可本地退出）"
            } else {
                "隐私屏已开启（物理显示器硬件输出已纯黑，远程画面不受影响；按 Ctrl+Option+Shift+P 可本地退出）"
            };
            return (true, msg.to_string());
        }

        if physical_ids.is_empty() && active_vid != 0 {
            let mut g = state().lock().unwrap();
            g.privacy_active = true;
            g.privacy_method = "headless_no_physical_display".to_string();
            g.watchdog_saw_stream = false;
            g.watchdog_idle_ticks = 0;
            return (true, "当前 Mac 无物理显示器连接，画面仅向远程输出".to_string());
        }

        (
            false,
            "未检测到可控制的物理显示器（主机可能处于无头模式）".to_string(),
        )
    }

    pub fn reassert_lut_if_active() {
        let active = state().lock().map(|g| g.privacy_active).unwrap_or(false);
        if active {
            let vid = unsafe { nd_vdisplay_current_id() };
            let _ = unsafe { nd_display_set_blackout_lut(vid) };
        }
    }

    pub fn create_virtual_display(name: &str, w: u32, h: u32, fps: u32, hidpi: bool) -> u32 {
        let cname = CString::new(name).unwrap_or_else(|_| CString::new("NodeDeck Virtual").unwrap());
        unsafe { nd_vdisplay_create(cname.as_ptr(), w, h, fps as f64, hidpi) }
    }
}

// =============================================================================
// Unified Public API
// =============================================================================

pub fn current_status(state_dir: &Path, ok: bool, message: &str) -> DisplayPrivacyStatus {
    #[cfg(target_os = "macos")]
    {
        let displays = macos_impl::list_displays();
        let configured = read_configured_output_name(state_dir);
        let vid = unsafe { macos_impl::nd_vdisplay_current_id() };
        let supported = unsafe { macos_impl::nd_vdisplay_is_supported() };
        let g = state().lock().unwrap();
        let vd_active = vid != 0;
        let active_display_id = configured
            .as_deref()
            .filter(|cfg| displays.iter().any(|d| d.id == *cfg))
            .map(|s| s.to_string())
            .or_else(|| if vd_active { Some(vid.to_string()) } else { None })
            .or_else(|| displays.iter().find(|d| d.is_primary).map(|d| d.id.clone()))
            .or_else(|| displays.first().map(|d| d.id.clone()))
            .unwrap_or_default();
        let vd_name = if vd_active {
            if g.macos_virtual_display_name.is_empty() {
                "NodeDeck Virtual".to_string()
            } else {
                g.macos_virtual_display_name.clone()
            }
        } else {
            String::new()
        };
        return DisplayPrivacyStatus {
            ok,
            os: "macos".to_string(),
            privacy_active: g.privacy_active,
            privacy_method: if g.privacy_active {
                g.privacy_method.clone()
            } else {
                "none".to_string()
            },
            virtual_display_active: vd_active,
            virtual_display_supported: supported,
            virtual_display_id: if vd_active { vid.to_string() } else { String::new() },
            virtual_display_name: vd_name,
            virtual_display_mode: if vd_active {
                if g.virtual_display_mode.is_empty() {
                    "isolated".to_string()
                } else {
                    g.virtual_display_mode.clone()
                }
            } else {
                "none".to_string()
            },
            virtual_display_placement: if g.virtual_display_placement.is_empty() {
                "right".to_string()
            } else {
                g.virtual_display_placement.clone()
            },
            virtual_display_width: if vd_active { g.virtual_display_width } else { 0 },
            virtual_display_height: if vd_active { g.virtual_display_height } else { 0 },
            virtual_display_fps: if vd_active { g.virtual_display_fps } else { 0 },
            virtual_display_hidpi: g.virtual_display_hidpi,
            virtual_display_backend: if supported {
                "cg_virtual_display".to_string()
            } else {
                "none".to_string()
            },
            active_display_id,
            displays,
            message: message.to_string(),
        };
    }

    #[cfg(target_os = "windows")]
    {
        let displays = win_impl::enumerate_displays();
        let configured = read_configured_output_name(state_dir);
        let attached_vd = displays.iter().find(|d| d.is_virtual);
        let any_vd = win_impl::find_any_virtual_display();
        let cached_guid = load_cached_vdd_guid(state_dir);
        let privacy_active = win_impl::is_overlay_active();
        let mut g = state().lock().unwrap();
        g.privacy_active = privacy_active;
        let virtual_active = match (&configured, attached_vd) {
            (Some(cfg), Some(vd)) => {
                cfg.eq_ignore_ascii_case(&vd.id)
                    || cached_guid
                        .as_deref()
                        .map(|cg| cfg.eq_ignore_ascii_case(cg))
                        .unwrap_or(false)
                    || (cfg.starts_with('{') && cfg.ends_with('}') && g.virtual_display_pinned)
            }
            _ => false,
        };
        let vd_id = attached_vd
            .map(|d| d.id.clone())
            .or_else(|| any_vd.as_ref().map(|v| v.0.clone()))
            .unwrap_or_default();
        let vd_name = attached_vd
            .map(|d| d.name.clone())
            .or_else(|| any_vd.as_ref().map(|v| v.1.clone()))
            .unwrap_or_default();
        let vd_supported = attached_vd.is_some() || any_vd.is_some();
        let active_display_id = if virtual_active {
            vd_id.clone()
        } else {
            configured
                .as_deref()
                .and_then(|cfg| {
                    displays.iter().find(|d| {
                        d.id.eq_ignore_ascii_case(cfg)
                            || parse_sunshine_windows_device_guid(state_dir, &d.id)
                                .map(|guid| guid.eq_ignore_ascii_case(cfg))
                                .unwrap_or(false)
                    })
                })
                .or_else(|| displays.iter().find(|d| d.is_primary))
                .or_else(|| displays.first())
                .map(|d| d.id.clone())
                .unwrap_or_default()
        };
        return DisplayPrivacyStatus {
            ok,
            os: "windows".to_string(),
            privacy_active,
            privacy_method: if privacy_active { "wda_overlay".to_string() } else { "none".to_string() },
            virtual_display_active: virtual_active,
            virtual_display_supported: vd_supported,
            virtual_display_id: vd_id,
            virtual_display_name: vd_name,
            virtual_display_mode: if virtual_active {
                if g.virtual_display_mode.is_empty() { "extend".to_string() } else { g.virtual_display_mode.clone() }
            } else {
                "none".to_string()
            },
            virtual_display_placement: if g.virtual_display_placement.is_empty() {
                "right".to_string()
            } else {
                g.virtual_display_placement.clone()
            },
            virtual_display_width: if virtual_active {
                attached_vd.map(|d| d.width.max(0) as u32).unwrap_or(g.virtual_display_width)
            } else {
                0
            },
            virtual_display_height: if virtual_active {
                attached_vd.map(|d| d.height.max(0) as u32).unwrap_or(g.virtual_display_height)
            } else {
                0
            },
            virtual_display_fps: if virtual_active { g.virtual_display_fps } else { 0 },
            virtual_display_hidpi: g.virtual_display_hidpi,
            virtual_display_backend: if vd_supported { "windows_vdd".to_string() } else { "none".to_string() },
            active_display_id,
            displays,
            message: message.to_string(),
        };
    }

    #[cfg(target_os = "linux")]
    {
        let configured = read_configured_output_name(state_dir);
        let displays = linux_impl::list_displays();
        let x99 = linux_impl::is_isolated_x99_active();
        let (x11_virt_avail, _) = linux_impl::find_x11_virtual_and_primary();
        let g = state().lock().unwrap();
        let x11_active = g.virtual_display_pinned && !g.linux_x11_virtual_output.is_empty();
        let active_display_id = if x11_active {
            g.linux_x11_virtual_output.clone()
        } else {
            configured
                .as_deref()
                .and_then(|cfg| {
                    displays.iter().find(|d| {
                        d.id.eq_ignore_ascii_case(cfg)
                            || linux_impl::find_x11_output_index(&d.id)
                                .map(|idx| idx.to_string() == cfg)
                                .unwrap_or(false)
                    })
                })
                .or_else(|| displays.iter().find(|d| d.is_primary))
                .or_else(|| displays.first())
                .map(|d| d.id.clone())
                .unwrap_or_default()
        };
        let active = x11_active || x99;
        let backend = if x11_active || x11_virt_avail.is_some() {
            "linux_x11_virtual"
        } else if x99 {
            "linux_isolated_x99"
        } else {
            "none"
        };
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
            virtual_display_active: active,
            virtual_display_supported: x11_virt_avail.is_some() || x99,
            virtual_display_id: if x11_active {
                g.linux_x11_virtual_output.clone()
            } else if x99 {
                ":99".to_string()
            } else {
                x11_virt_avail.unwrap_or_default()
            },
            virtual_display_name: if x11_active {
                format!("NodeDeck SideDisplay ({})", g.linux_x11_virtual_output)
            } else if x99 {
                "NodeDeck Isolated Virtual Display (:99)".to_string()
            } else {
                String::new()
            },
            virtual_display_mode: if x11_active {
                if g.virtual_display_mode.is_empty() { "extend".to_string() } else { g.virtual_display_mode.clone() }
            } else if x99 {
                "isolated".to_string()
            } else {
                "none".to_string()
            },
            virtual_display_placement: if g.virtual_display_placement.is_empty() {
                "right".to_string()
            } else {
                g.virtual_display_placement.clone()
            },
            virtual_display_width: if active { g.virtual_display_width } else { 0 },
            virtual_display_height: if active { g.virtual_display_height } else { 0 },
            virtual_display_fps: if active { g.virtual_display_fps } else { 0 },
            virtual_display_hidpi: g.virtual_display_hidpi,
            virtual_display_backend: backend.to_string(),
            active_display_id,
            displays,
            message: message.to_string(),
        };
    }

    #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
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
            virtual_display_mode: "none".to_string(),
            virtual_display_placement: "right".to_string(),
            virtual_display_width: 0,
            virtual_display_height: 0,
            virtual_display_fps: 0,
            virtual_display_hidpi: true,
            virtual_display_backend: "none".to_string(),
            active_display_id: String::new(),
            displays: Vec::new(),
            message: message.to_string(),
        }
    }
}

/// Switches Sunshine's capture target to a specific physical monitor (tearing down any
/// active virtual display first) and restarts Sunshine only when the output changed.
#[cfg_attr(not(any(target_os = "windows", target_os = "linux", target_os = "macos")), allow(unused_variables))]
pub fn select_physical_display(state_dir: &Path, display_id: &str) -> DisplayPrivacyStatus {
    let target_id = display_id.trim();
    if target_id.is_empty() {
        return current_status(state_dir, false, "显示器 ID 不能为空");
    }

    #[cfg(target_os = "macos")]
    {
        let displays = macos_impl::list_displays();
        let Some(target) = displays.iter().find(|d| !d.is_virtual && d.id == target_id) else {
            return current_status(state_dir, false, &format!("未找到物理显示器 (ID {target_id})"));
        };
        let had_virtual = unsafe { macos_impl::nd_vdisplay_current_id() } != 0;
        let was_bound = {
            let mut g = state().lock().unwrap();
            let b = g.macos_host_bound || g.virtual_display_pinned;
            g.virtual_display_pinned = false;
            g.macos_host_bound = false;
            g.macos_virtual_display_name.clear();
            g.virtual_display_mode = "none".to_string();
            g.virtual_display_width = 0;
            g.virtual_display_height = 0;
            g.virtual_display_fps = 0;
            b
        };
        if had_virtual {
            unsafe { macos_impl::nd_vdisplay_destroy() };
        }
        remove_virtual_display_marker(state_dir);

        let prev_output = read_configured_output_name(state_dir);
        let desired_output = if target.is_primary {
            None
        } else {
            Some(target.id.as_str())
        };
        if let Err(e) = update_host_conf_output_name(state_dir, desired_output) {
            return current_status(state_dir, false, &format!("写入 host.conf 失败: {e}"));
        }
        let changed = prev_output.as_deref() != desired_output;
        if had_virtual || was_bound || changed {
            restart_sunshine_host_if_running(state_dir);
        }
        return current_status(
            state_dir,
            true,
            &format!("已切换至显示器：{} ({}×{})", target.name, target.width, target.height),
        );
    }

    #[cfg(target_os = "windows")]
    {
        let displays = win_impl::enumerate_displays();
        let Some(target) = displays.iter().find(|d| !d.is_virtual && d.id.eq_ignore_ascii_case(target_id)) else {
            return current_status(state_dir, false, &format!("未找到物理显示器 ({target_id})"));
        };
        let (was_pinned, prev_vd) = {
            let mut g = state().lock().unwrap();
            let wp = g.virtual_display_pinned;
            let vd = std::mem::take(&mut g.virtual_display_id);
            g.virtual_display_pinned = false;
            g.virtual_display_mode = "none".to_string();
            g.virtual_display_width = 0;
            g.virtual_display_height = 0;
            g.virtual_display_fps = 0;
            (wp, vd)
        };
        let mut detached = false;
        if !prev_vd.is_empty() {
            detached = win_impl::detach_virtual_display(&prev_vd);
        }
        remove_virtual_display_marker(state_dir);

        let prev_output = read_configured_output_name(state_dir);
        let resolved_guid = if target.is_primary {
            None
        } else {
            parse_sunshine_windows_device_guid(state_dir, &target.id)
                .or_else(|| Some(target.id.clone()))
        };
        let desired_output = resolved_guid.as_deref();
        if let Err(e) = update_host_conf_output_name(state_dir, desired_output) {
            return current_status(state_dir, false, &format!("写入 host.conf 失败: {e}"));
        }
        let changed = prev_output.as_deref() != desired_output;
        if was_pinned || detached || changed {
            restart_sunshine_host_if_running(state_dir);
        }
        return current_status(
            state_dir,
            true,
            &format!("已切换至显示器：{} ({}×{})", target.name, target.width, target.height),
        );
    }

    #[cfg(target_os = "linux")]
    {
        let displays = linux_impl::list_displays();
        let Some(target) = displays.iter().find(|d| !d.is_virtual && d.id.eq_ignore_ascii_case(target_id)) else {
            return current_status(state_dir, false, &format!("未找到物理显示器 ({target_id})"));
        };
        let (was_pinned, old_virt) = {
            let mut g = state().lock().unwrap();
            let wp = g.virtual_display_pinned;
            let v = std::mem::take(&mut g.linux_x11_virtual_output);
            g.virtual_display_pinned = false;
            g.virtual_display_mode = "none".to_string();
            g.virtual_display_width = 0;
            g.virtual_display_height = 0;
            g.virtual_display_fps = 0;
            (wp, v)
        };
        let mut disabled_virt = false;
        if !old_virt.is_empty() {
            linux_impl::disable_x11_virtual_display(&old_virt);
            disabled_virt = true;
        }
        remove_virtual_display_marker(state_dir);

        let prev_output = read_configured_output_name(state_dir);
        let idx_str = linux_impl::find_x11_output_index(&target.id)
            .or_else(|| if target.is_primary { linux_impl::find_x11_primary_index() } else { None })
            .map(|i| i.to_string());
        if let Err(e) = update_host_conf_output_name(state_dir, idx_str.as_deref()) {
            return current_status(state_dir, false, &format!("写入 host.conf 失败: {e}"));
        }
        let changed = prev_output != idx_str;
        if was_pinned || disabled_virt || changed {
            restart_sunshine_host_if_running(state_dir);
        }
        return current_status(
            state_dir,
            true,
            &format!("已切换至显示器：{} ({}×{})", target.name, target.width, target.height),
        );
    }

    #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
    {
        current_status(state_dir, false, "当前平台不支持切换物理显示器")
    }
}

pub fn set_privacy_screen(state_dir: &Path, enabled: bool) -> DisplayPrivacyStatus {
    #[cfg(target_os = "macos")]
    {
        let (ok, msg) = macos_impl::set_privacy(enabled);
        return current_status(state_dir, ok, &msg);
    }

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

    #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
    {
        let _ = enabled;
        current_status(state_dir, false, "Unsupported OS")
    }
}

pub fn set_virtual_display(state_dir: &Path, req: VirtualDisplayRequest) -> DisplayPrivacyStatus {
    set_virtual_display_inner(state_dir, req, false)
}

#[cfg_attr(not(any(target_os = "windows", target_os = "linux", target_os = "macos")), allow(unused_variables))]
fn set_virtual_display_inner(
    state_dir: &Path,
    req: VirtualDisplayRequest,
    restart_only_if_running: bool,
) -> DisplayPrivacyStatus {
    #[cfg(target_os = "macos")]
    {
        if !unsafe { macos_impl::nd_vdisplay_is_supported() } {
            return current_status(state_dir, false, "当前 macOS 版本不支持 CGVirtualDisplay");
        }
        if !req.enabled {
            let should_restore_privacy = state().lock().map(|g| g.privacy_active).unwrap_or(false)
                || unsafe { macos_impl::nd_privacy_curtain_is_active() };
            if should_restore_privacy {
                let _ = macos_impl::set_privacy(false);
            }
            let had_virtual = unsafe { macos_impl::nd_vdisplay_current_id() } != 0;
            let had_output = read_configured_output_name(state_dir).is_some();
            let was_bound = {
                let mut g = state().lock().unwrap();
                let b = g.macos_host_bound;
                g.virtual_display_pinned = false;
                g.macos_host_bound = false;
                g.macos_virtual_display_name.clear();
                g.virtual_display_mode = "none".to_string();
                g.virtual_display_width = 0;
                g.virtual_display_height = 0;
                g.virtual_display_fps = 0;
                g.watchdog_saw_stream = false;
                g.watchdog_idle_ticks = 0;
                b
            };
            let _ = update_host_conf_output_name(state_dir, None);
            remove_virtual_display_marker(state_dir);
            unsafe { macos_impl::nd_vdisplay_destroy() };
            if had_virtual || had_output || was_bound {
                if restart_only_if_running {
                    restart_sunshine_host_if_running(state_dir);
                } else {
                    restart_sunshine_host(state_dir);
                }
            }
            return current_status(state_dir, true, "虚拟副屏已关闭，已切回默认物理显示器");
        }

        let mode = req.normalized_mode();
        let placement = req.normalized_placement();
        let clamped_w = req.width.clamp(800, 3840);
        let clamped_h = req.height.clamp(600, 2160);
        let clamped_fps = req.fps.clamp(24, 144);
        let hidpi = req.hidpi;

        // Fast path: live in-place repositioning/re-mode without tearing down or restarting Sunshine
        let existing_id = unsafe { macos_impl::nd_vdisplay_current_id() };
        let same_geom = {
            let g = state().lock().unwrap();
            existing_id != 0
                && g.virtual_display_width == clamped_w
                && g.virtual_display_height == clamped_h
                && g.virtual_display_fps == clamped_fps
                && g.virtual_display_hidpi == hidpi
        };
        if same_geom {
            let rc = if mode == "match_client" {
                unsafe { macos_impl::nd_vdisplay_mirror_primary(existing_id) }
            } else {
                unsafe { macos_impl::nd_vdisplay_position(existing_id, macos_impl::placement_code(placement)) }
            };
            {
                let mut g = state().lock().unwrap();
                g.virtual_display_mode = mode.to_string();
                g.virtual_display_placement = placement.to_string();
            }
            let privacy_active = state().lock().map(|g| g.privacy_active).unwrap_or(false);
            if (mode == "extend" || mode == "match_client")
                && unsafe { macos_impl::nd_privacy_curtain_is_active() }
            {
                if privacy_active {
                    let exclude = if mode == "extend" { existing_id } else { 0 };
                    unsafe { macos_impl::nd_privacy_curtain_show(exclude) };
                } else {
                    unsafe { macos_impl::nd_privacy_curtain_hide() };
                }
            }
            macos_impl::reassert_lut_if_active();
            let msg = if rc == 0 {
                match mode {
                    "extend" => format!(
                        "无线副屏已实时调整至主屏{} ({}×{}@{}Hz)",
                        placement_zh(placement),
                        clamped_w,
                        clamped_h,
                        clamped_fps
                    ),
                    "match_client" => format!("已匹配客户端比例 ({clamped_w}×{clamped_h}@{clamped_fps}Hz)"),
                    _ => format!("独立虚拟显示器已更新 ({clamped_w}×{clamped_h}@{clamped_fps}Hz)"),
                }
            } else {
                format!("虚拟副屏保持运行，但更新位置返回错误码 {rc}")
            };
            return current_status(state_dir, rc == 0, &msg);
        }

        let privacy_active_before_create =
            state().lock().map(|g| g.privacy_active).unwrap_or(false);
        if (mode == "extend" || mode == "match_client")
            && !privacy_active_before_create
            && unsafe { macos_impl::nd_privacy_curtain_is_active() }
        {
            unsafe { macos_impl::nd_privacy_curtain_hide() };
        }

        let name = match mode {
            "extend" => "NodeDeck SideDisplay",
            "match_client" => "NodeDeck MatchDisplay",
            _ => "NodeDeck Virtual",
        };
        let did = macos_impl::create_virtual_display(name, clamped_w, clamped_h, clamped_fps, hidpi);
        if did == 0 {
            return current_status(state_dir, false, "创建 macOS 虚拟副屏失败");
        }
        std::thread::sleep(std::time::Duration::from_millis(350));

        if mode == "match_client" {
            let mirror_rc = unsafe { macos_impl::nd_vdisplay_mirror_primary(did) };
            if mirror_rc != 0 {
                unsafe { macos_impl::nd_vdisplay_destroy() };
                let _ = update_host_conf_output_name(state_dir, None);
                remove_virtual_display_marker(state_dir);
                return current_status(
                    state_dir,
                    false,
                    &format!("虚拟屏镜像主屏失败 (code {mirror_rc})，已回退原生主屏"),
                );
            }
        } else {
            let _ = unsafe { macos_impl::nd_vdisplay_position(did, macos_impl::placement_code(placement)) };
        }
        macos_impl::reassert_lut_if_active();
        if privacy_active_before_create && unsafe { macos_impl::nd_privacy_curtain_is_active() } {
            let exclude = if mode == "isolated" || mode == "extend" {
                did
            } else {
                0
            };
            unsafe { macos_impl::nd_privacy_curtain_show(exclude) };
        }

        let did_str = did.to_string();
        if let Err(e) = update_host_conf_output_name(state_dir, Some(&did_str)) {
            return current_status(state_dir, false, &format!("虚拟副屏已创建 (ID {did})，但写入 host.conf 失败: {e}"));
        }
        write_virtual_display_marker(state_dir, "macos", &did_str, mode, &did_str);
        {
            let mut g = state().lock().unwrap();
            g.virtual_display_pinned = true;
            g.macos_host_bound = true;
            g.macos_virtual_display_name = name.to_string();
            g.virtual_display_mode = mode.to_string();
            g.virtual_display_placement = placement.to_string();
            g.virtual_display_width = clamped_w;
            g.virtual_display_height = clamped_h;
            g.virtual_display_fps = clamped_fps;
            g.virtual_display_hidpi = hidpi;
            g.watchdog_saw_stream = false;
            g.watchdog_idle_ticks = 0;
        }
        restart_sunshine_host(state_dir);

        let desc = match mode {
            "extend" => format!("无线扩展副屏（主屏{}）", placement_zh(placement)),
            "match_client" => "客户端比例匹配虚拟屏".to_string(),
            _ => "独立虚拟显示器".to_string(),
        };
        return current_status(
            state_dir,
            true,
            &format!("{desc}已开启 (ID {did}, {clamped_w}×{clamped_h}@{clamped_fps}Hz)"),
        );
    }

    #[cfg(target_os = "windows")]
    {
        if !req.enabled {
            let (was_pinned, detach_dev) = {
                let mut g = state().lock().unwrap();
                let wp = g.virtual_display_pinned;
                let dev = std::mem::take(&mut g.virtual_display_id);
                g.virtual_display_pinned = false;
                g.virtual_display_mode = "none".to_string();
                g.virtual_display_width = 0;
                g.virtual_display_height = 0;
                g.virtual_display_fps = 0;
                g.watchdog_saw_stream = false;
                g.watchdog_idle_ticks = 0;
                (wp, dev)
            };
            let had_output = read_configured_output_name(state_dir).is_some();
            let marker_dev = read_virtual_display_marker(state_dir)
                .map(|m| m.device_id)
                .unwrap_or_default();
            let _ = update_host_conf_output_name(state_dir, None);
            remove_virtual_display_marker(state_dir);

            // Always detach virtual monitor(s) on teardown when at least one physical monitor is
            // active so the host returns cleanly to single-screen desktop without a ghost monitor.
            let mut target_detach = if !detach_dev.is_empty() {
                Some(detach_dev.clone())
            } else if !marker_dev.is_empty() {
                Some(marker_dev.clone())
            } else {
                win_impl::find_any_virtual_display()
                    .filter(|(_, _, att)| *att)
                    .map(|(id, _, _)| id)
            };
            let mut detach_ok = true;
            let mut detached_any = false;
            if let Some(dev) = target_detach.take() {
                let active_displays = win_impl::enumerate_displays();
                let has_physical = active_displays
                    .iter()
                    .any(|d| !d.is_virtual && !d.id.eq_ignore_ascii_case(&dev));
                if has_physical {
                    detach_ok = win_impl::detach_virtual_display(&dev);
                    detached_any = true;
                }
            }
            if was_pinned || had_output || !detach_dev.is_empty() || !marker_dev.is_empty() || detached_any {
                if restart_only_if_running {
                    restart_sunshine_host_if_running(state_dir);
                } else {
                    restart_sunshine_host(state_dir);
                }
            }
            let msg = if detach_ok {
                "无线副屏已关闭，已切回默认主显示器"
            } else {
                "已切回主显示器输出，但 Windows 虚拟显示器驱动仍报告挂载，请检查系统显示设置"
            };
            return current_status(state_dir, detach_ok, msg);
        }

        let mode = req.normalized_mode();
        let placement = req.normalized_placement();
        let target_w = req.width.clamp(800, 3840);
        let target_h = req.height.clamp(600, 2160);
        let target_fps = req.fps.clamp(30, 165);

        let Some((mut dev_id, mut dev_name, was_attached)) = win_impl::find_any_virtual_display() else {
            return current_status(
                state_dir,
                false,
                "未检测到 Windows 虚拟显示驱动（支持 SudoVDA / Virtual-Display-Driver / Parsec VDD / GameViewer VDD）；请先安装开源虚拟显示驱动后再开启无线副屏。",
            );
        };

        if !was_attached {
            win_impl::ensure_extend_topology();
            if let Some((new_id, new_name, _)) = win_impl::find_any_virtual_display() {
                dev_id = new_id;
                dev_name = new_name;
            }
        }

        // Fast path: already bound to this virtual display with same resolution/fps -> live reposition in-place!
        let can_live_reposition = {
            let g = state().lock().unwrap();
            g.virtual_display_pinned
                && g.virtual_display_id.eq_ignore_ascii_case(&dev_id)
                && g.virtual_display_width == target_w
                && g.virtual_display_height == target_h
                && g.virtual_display_fps == target_fps
        };

        let (applied_w, applied_h, applied_fps) = match win_impl::configure_virtual_display_geometry(
            &dev_id, target_w, target_h, target_fps, placement,
        ) {
            Ok(dims) => dims,
            Err(_) => (target_w, target_h, target_fps),
        };

        // Verify the virtual display is genuinely attached to the Windows desktop (proprietary
        // third-party adapters like GameViewer VDD stay detached until their own service plugs in a screen).
        let is_actually_attached = win_impl::enumerate_displays()
            .iter()
            .any(|d| d.id.eq_ignore_ascii_case(&dev_id));
        if !is_actually_attached {
            return current_status(
                state_dir,
                false,
                &format!(
                    "检测到虚拟显卡 {dev_name} ({dev_id}) 但其虚拟显示器未挂载到桌面；Windows 无线副屏需要已激活的虚拟显示器（推荐使用开源 Virtual Display Driver / SudoVDA）"
                ),
            );
        }

        if can_live_reposition {
            if let Ok(mut g) = state().lock() {
                g.virtual_display_mode = mode.to_string();
                g.virtual_display_placement = placement.to_string();
            }
            return current_status(
                state_dir,
                true,
                &format!(
                    "无线副屏已实时调整至主屏{} ({}×{}@{}Hz)",
                    placement_zh(placement),
                    applied_w,
                    applied_h,
                    applied_fps
                ),
            );
        }

        // Modern Windows Sunshine (libdisplaydevice) selects displays by `{device_id}` GUID rather
        // than GDI `\\.\DISPLAYx`. Resolve the GUID from Sunshine's `host.log` or cached file.
        let mut sunshine_target = parse_sunshine_windows_device_guid(state_dir, &dev_id)
            .or_else(|| load_cached_vdd_guid(state_dir));
        if sunshine_target.is_none() {
            // Trigger one clean Sunshine discovery cycle so `host.log` prints the newly attached VDD's GUID.
            let _ = update_host_conf_output_name(state_dir, None);
            restart_sunshine_host(state_dir);
            sunshine_target = parse_sunshine_windows_device_guid(state_dir, &dev_id);
        }
        if let Some(ref guid) = sunshine_target {
            save_cached_vdd_guid(state_dir, guid);
        }
        let output_value = sunshine_target.as_deref().unwrap_or(&dev_id);
        if let Err(e) = update_host_conf_output_name(state_dir, Some(output_value)) {
            return current_status(state_dir, false, &format!("写入 host.conf 失败: {e}"));
        }
        write_virtual_display_marker(state_dir, "windows", &dev_id, mode, output_value);
        if let Ok(mut g) = state().lock() {
            g.virtual_display_pinned = true;
            g.virtual_display_id = dev_id.clone();
            g.virtual_display_mode = mode.to_string();
            g.virtual_display_placement = placement.to_string();
            g.virtual_display_width = applied_w;
            g.virtual_display_height = applied_h;
            g.virtual_display_fps = applied_fps;
            g.virtual_display_hidpi = req.hidpi;
            g.watchdog_saw_stream = false;
            g.watchdog_idle_ticks = 0;
        }
        restart_sunshine_host(state_dir);
        let label = if mode == "extend" {
            format!("无线扩展副屏（主屏{}）", placement_zh(placement))
        } else {
            "独立虚拟显示器".to_string()
        };
        return current_status(
            state_dir,
            true,
            &format!("{label}已开启：{} ({}, {}×{}@{}Hz)", dev_name, dev_id, applied_w, applied_h, applied_fps),
        );
    }

    #[cfg(target_os = "linux")]
    {
        if !req.enabled {
            let (was_pinned, old_virt) = {
                let mut g = state().lock().unwrap();
                let wp = g.virtual_display_pinned;
                let v = std::mem::take(&mut g.linux_x11_virtual_output);
                g.virtual_display_pinned = false;
                g.virtual_display_mode = "none".to_string();
                g.virtual_display_width = 0;
                g.virtual_display_height = 0;
                g.virtual_display_fps = 0;
                g.watchdog_saw_stream = false;
                g.watchdog_idle_ticks = 0;
                (wp, v)
            };
            let prev_output_name = read_configured_output_name(state_dir);
            let marker_virt = read_virtual_display_marker(state_dir)
                .map(|m| m.device_id)
                .unwrap_or_default();
            let had_marker = !marker_virt.is_empty();
            // After restart `g.linux_x11_virtual_output` is empty — fall back to marker or live xrandr scan
            // so `xrandr --output <virt> --off` ALWAYS executes!
            let target_virt = if !old_virt.is_empty() {
                Some(old_virt)
            } else if had_marker {
                Some(marker_virt)
            } else {
                linux_impl::find_x11_virtual_and_primary().0
            };
            let mut disabled_output = false;
            if let Some(ref virt) = target_virt {
                if !virt.is_empty() {
                    linux_impl::disable_x11_virtual_display(virt);
                    disabled_output = true;
                }
            }
            let primary_idx_str = linux_impl::find_x11_primary_index().map(|i| i.to_string());
            let _ = update_host_conf_output_name(state_dir, primary_idx_str.as_deref());
            remove_virtual_display_marker(state_dir);
            let output_changed = prev_output_name.is_some() && prev_output_name != primary_idx_str;
            if disabled_output || had_marker || was_pinned || output_changed {
                if restart_only_if_running {
                    restart_sunshine_host_if_running(state_dir);
                } else {
                    restart_sunshine_host(state_dir);
                }
            }
            return current_status(state_dir, true, "虚拟副屏已关闭，已切回默认物理显示器");
        }

        let mode = req.normalized_mode();
        let placement = req.normalized_placement();
        let (target_w, target_h) = linux_impl::clamp_linux_virtual_dims(req.width, req.height);
        let target_fps = req.fps.clamp(30, 120);

        if mode == "extend" {
            let can_live_reposition = {
                let g = state().lock().unwrap();
                g.virtual_display_pinned
                    && !g.linux_x11_virtual_output.is_empty()
                    && g.virtual_display_width == target_w
                    && g.virtual_display_height == target_h
                    && g.virtual_display_fps == target_fps
            };
            match linux_impl::enable_x11_virtual_display(
                target_w,
                target_h,
                target_fps,
                placement,
                !can_live_reposition,
            ) {
                Ok((virt_name, virt_idx, eff_w, eff_h)) => {
                    if can_live_reposition {
                        if let Ok(mut g) = state().lock() {
                            g.virtual_display_placement = placement.to_string();
                        }
                        return current_status(
                            state_dir,
                            true,
                            &format!("Linux 无线副屏 ({virt_name}) 已实时调整至主屏{}", placement_zh(placement)),
                        );
                    }
                    // Sunshine's Linux X11 backend (`x11grab.cpp`) selects displays by 0-based
                    // XRandR output index (`id: N`), NOT by string name (`Virtual-2-1`).
                    let idx_str = virt_idx.to_string();
                    let _ = update_host_conf_output_name(state_dir, Some(&idx_str));
                    write_virtual_display_marker(state_dir, "linux", &virt_name, "extend", &idx_str);
                    if let Ok(mut g) = state().lock() {
                        g.virtual_display_pinned = true;
                        g.linux_x11_virtual_output = virt_name.clone();
                        g.virtual_display_mode = "extend".to_string();
                        g.virtual_display_placement = placement.to_string();
                        g.virtual_display_width = eff_w;
                        g.virtual_display_height = eff_h;
                        g.virtual_display_fps = target_fps;
                        g.virtual_display_hidpi = req.hidpi;
                        g.watchdog_saw_stream = false;
                        g.watchdog_idle_ticks = 0;
                    }
                    restart_sunshine_host(state_dir);
                    return current_status(
                        state_dir,
                        true,
                        &format!(
                            "Linux 无线扩展副屏已开启 ({virt_name} [id:{virt_idx}], 主屏{}, {eff_w}×{eff_h}@{target_fps}Hz)",
                            placement_zh(placement)
                        ),
                    );
                }
                Err(err) => {
                    return current_status(state_dir, false, &err);
                }
            }
        }

        let x99 = linux_impl::is_isolated_x99_active();
        if x99 {
            return current_status(state_dir, true, "独立虚拟显示器 (:99) 已在运行中");
        }
        // Fallback for Linux X11 hosts that have a VKMS/EVDI/Virtual-* output (e.g. Virtual-2-1):
        // bind Sunshine exclusively to that virtual output and blank physical outputs via privacy screen.
        match linux_impl::enable_x11_virtual_display(
            target_w,
            target_h,
            target_fps,
            placement,
            true,
        ) {
            Ok((virt_name, virt_idx, eff_w, eff_h)) => {
                let idx_str = virt_idx.to_string();
                let _ = update_host_conf_output_name(state_dir, Some(&idx_str));
                write_virtual_display_marker(state_dir, "linux", &virt_name, "isolated", &idx_str);
                if let Ok(mut g) = state().lock() {
                    g.virtual_display_pinned = true;
                    g.linux_x11_virtual_output = virt_name.clone();
                    g.virtual_display_mode = "isolated".to_string();
                    g.virtual_display_placement = placement.to_string();
                    g.virtual_display_width = eff_w;
                    g.virtual_display_height = eff_h;
                    g.virtual_display_fps = target_fps;
                    g.virtual_display_hidpi = req.hidpi;
                    g.watchdog_saw_stream = false;
                    g.watchdog_idle_ticks = 0;
                }
                restart_sunshine_host(state_dir);
                return current_status(
                    state_dir,
                    true,
                    &format!(
                        "Linux 仅虚拟屏已开启 ({virt_name} [id:{virt_idx}], {eff_w}×{eff_h}@{target_fps}Hz)"
                    ),
                );
            }
            Err(_) => {
                return current_status(
                    state_dir,
                    false,
                    "请在该 Linux 主机的「主机配置」中将显示模式切换为「独立虚拟屏 (:99)」并应用。",
                );
            }
        }
    }

    #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
    {
        let _ = (state_dir, req);
        current_status(state_dir, false, "Unsupported OS")
    }
}

/// Startup self-healing: if a prior crash left a virtual display attached, `active_virtual_display.json`
/// present, or `output_name` pinned in `host.conf` while no stream is active, detach/disable it,
/// clear `output_name` & marker, and reload Sunshine if it is already running.
pub fn cleanup_orphaned_virtual_output_on_boot(state_dir: &Path) {
    #[cfg(target_os = "macos")]
    {
        let port = read_configured_port(state_dir);
        if nodedeck_core::platform::macos::has_active_stream_session(port) {
            return;
        }
        let configured = read_configured_output_name(state_dir);
        let marker_exists = has_virtual_display_marker(state_dir);
        let active_ids = macos_impl::active_display_ids();
        let orphaned_id = configured
            .as_deref()
            .and_then(|s| s.parse::<u32>().ok())
            .map(|id| !active_ids.contains(&id))
            .unwrap_or(false);
        if orphaned_id || marker_exists {
            let _ = update_host_conf_output_name(state_dir, None);
            remove_virtual_display_marker(state_dir);
            restart_sunshine_host_if_running(state_dir);
        }
    }
    #[cfg(target_os = "windows")]
    {
        let port = read_configured_port(state_dir);
        if nodedeck_core::platform::windows::has_active_stream_session(port) {
            return;
        }
        let marker_exists = has_virtual_display_marker(state_dir);
        let configured_output = read_configured_output_name(state_dir);
        let displays = win_impl::enumerate_displays();
        let has_physical = displays.iter().any(|d| !d.is_virtual);
        let attached_vdds: Vec<String> = displays
            .iter()
            .filter(|d| d.is_virtual)
            .map(|d| d.id.clone())
            .collect();
        let has_mtt_vdd_attached = displays
            .iter()
            .any(|d| d.is_virtual && win_impl::is_preferred_open_vdd(&d.name));

        let should_heal = marker_exists || configured_output.is_some() || has_mtt_vdd_attached;
        if !should_heal {
            return;
        }

        let mut changed = false;
        if has_physical {
            for dev_id in &attached_vdds {
                let _ = win_impl::detach_virtual_display(dev_id);
                changed = true;
            }
        }
        if configured_output.is_some() {
            let _ = update_host_conf_output_name(state_dir, None);
            changed = true;
        }
        if marker_exists {
            remove_virtual_display_marker(state_dir);
            changed = true;
        }
        if changed {
            restart_sunshine_host_if_running(state_dir);
        }
    }
    #[cfg(target_os = "linux")]
    {
        let port = read_configured_port(state_dir);
        if nodedeck_core::platform::linux::has_active_stream_session(port) {
            return;
        }
        let marker = read_virtual_display_marker(state_dir);
        let configured_output = read_configured_output_name(state_dir);
        if marker.is_none() && configured_output.is_none() {
            return;
        }
        let target_virt = marker
            .as_ref()
            .map(|m| m.device_id.clone())
            .filter(|s| !s.is_empty())
            .or_else(|| linux_impl::find_x11_virtual_and_primary().0);
        if let Some(virt) = target_virt {
            linux_impl::disable_x11_virtual_display(&virt);
        }
        let _ = update_host_conf_output_name(state_dir, None);
        remove_virtual_display_marker(state_dir);
        restart_sunshine_host_if_running(state_dir);
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
    {
        let _ = state_dir;
    }
}

/// Host-side safety watchdog: if Privacy Screen or Virtual Display was enabled by a remote client
/// and that client crashes or disconnects abnormally, automatically restore physical displays
/// once Sunshine has no active streaming session for consecutive ticks.
#[cfg_attr(not(any(target_os = "windows", target_os = "linux", target_os = "macos")), allow(dead_code))]
pub fn watchdog_tick(state_dir: &Path, has_active_stream: bool) {
    #[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
    {
        // On macOS, re-assert scan-out blackout LUT on every tick while privacy is active so
        // Night Shift / True Tone / display reconfiguration can never unblank physical monitors.
        #[cfg(target_os = "macos")]
        macos_impl::reassert_lut_if_active();

        let (should_restore_privacy, should_restore_vd) = {
            let mut g = state().lock().unwrap();
            #[cfg(target_os = "macos")]
            let vd_live = g.virtual_display_pinned || unsafe { macos_impl::nd_vdisplay_current_id() } != 0;
            #[cfg(not(target_os = "macos"))]
            let vd_live = g.virtual_display_pinned;
            let active = g.privacy_active || vd_live;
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
            // Restore after 2 ticks (~10s) once a stream was seen, or after 4 ticks (~20s) if stream never attached.
            let threshold = if g.watchdog_saw_stream { 2 } else { 4 };
            if g.watchdog_idle_ticks >= threshold {
                let p = g.privacy_active;
                let v = vd_live;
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
            let _ = set_virtual_display_inner(state_dir, VirtualDisplayRequest::disabled(), true);
        }
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
    {
        let _ = (state_dir, has_active_stream);
    }
}

/// Detects the primary local monitor's real pixel dimensions (aligned to 16, clamped to sane streaming range)
/// so `"native"` resolution reflects the real screen instead of a hardcoded 2560x1440 placeholder.
pub fn detect_primary_monitor_dims() -> (u32, u32) {
    #[cfg(target_os = "macos")]
    {
        return macos_impl::primary_dims();
    }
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
    #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
    {
        (1920, 1080)
    }
}

pub fn restore_all_on_exit(state_dir: &Path) {
    let _ = set_privacy_screen(state_dir, false);
    #[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
    {
        let was_vd = state().lock().map(|g| g.virtual_display_pinned).unwrap_or(false);
        #[cfg(target_os = "macos")]
        let has_live_mac_vd = unsafe { macos_impl::nd_vdisplay_current_id() } != 0;
        #[cfg(not(target_os = "macos"))]
        let has_live_mac_vd = false;
        if was_vd || has_live_mac_vd || has_virtual_display_marker(state_dir) {
            let _ = set_virtual_display_inner(state_dir, VirtualDisplayRequest::disabled(), true);
        }
    }
}

#[cfg(all(test, target_os = "macos"))]
mod macos_tests {
    use super::macos_impl;

    #[test]
    fn external_monitor_without_backlight_activates_sharing_none_curtain_fallback() {
        // External monitor (e.g. P275MV 1920x1080): supports_backlight == false -> dimmed_count == 0
        // Even if gamma LUT returns 1 (or 0 on HDR/DP), NSWindowSharingNone curtain MUST activate
        // covering all physical displays (exclude_id == 0) so ScreenCaptureKit captures right through it.
        assert_eq!(
            macos_impl::decide_curtain_policy(0, "none", 1, 0, 0, 1),
            (true, 0)
        );
        assert_eq!(
            macos_impl::decide_curtain_policy(0, "none", 1, 0, 0, 0),
            (true, 0)
        );
        assert_eq!(
            macos_impl::decide_curtain_policy(0, "none", 1, 0, 1, 1),
            (true, 0)
        );

        // Built-in MacBook display (dimmed_count == physical_count == 1) with no virtual display:
        // hardware backlight + LUT already black out the screen completely.
        assert_eq!(
            macos_impl::decide_curtain_policy(0, "none", 1, 1, 0, 1),
            (false, 0)
        );

        // MacBook built-in + external monitor (physical_count == 2, dimmed_count == 1):
        // external monitor still lacks built-in backlight -> activate curtain!
        assert_eq!(
            macos_impl::decide_curtain_policy(0, "none", 2, 1, 0, 2),
            (true, 0)
        );

        // Isolated virtual display mode: always activate curtain excluding the virtual display ID.
        assert_eq!(
            macos_impl::decide_curtain_policy(42, "isolated", 1, 1, 0, 1),
            (true, 42)
        );

        // Extended virtual display mode with an external physical monitor: exclude virtual display ID.
        assert_eq!(
            macos_impl::decide_curtain_policy(42, "extend", 1, 0, 0, 1),
            (true, 42)
        );

        // Headless Mac with only virtual display (physical_count == 0, match_client): no curtain.
        assert_eq!(
            macos_impl::decide_curtain_policy(42, "match_client", 0, 0, 0, 0),
            (false, 0)
        );
    }
}
