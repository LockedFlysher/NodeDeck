//! Fast, zero-PowerShell local host telemetry collector for PeerFS `GET /peer/v1/metrics`.
//!
//! - **Windows**: Pure Win32 APIs (`GetSystemTimes` delta, `GlobalMemoryStatusEx`,
//!   `GetDiskFreeSpaceExW`, `GetTickCount64`, Registry `advapi32` for OS/CPU/GPU adapter info)
//!   plus a 5s background-cached `nvidia-smi` sampler -> HTTP response always <15ms.
//! - **Linux**: Pure `/proc/stat` delta, `/proc/meminfo`, `/proc/loadavg`, `/proc/uptime`,
//!   `/proc/cpuinfo`, `/etc/os-release`, plus 5s background-cached `df -kP /` & `nvidia-smi`/DRM GPU sampler.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalGpuMetric {
    pub index: i32,
    pub name: String,
    pub util_percent: f64,
    pub mem_used_mb: u64,
    pub mem_total_mb: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub temp_c: Option<i32>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LocalHostMetrics {
    pub ok: bool,
    pub os: String,
    pub cpu_percent: f64,
    pub cpu_cores: i32,
    pub mem_used_mb: u64,
    pub mem_total_mb: u64,
    pub disk_used_pct: f64,
    pub disk_free_gb: f64,
    pub disk_total_gb: f64,
    pub load_1m: f64,
    pub load_5m: f64,
    pub load_15m: f64,
    pub uptime: String,
    pub hostname: String,
    pub os_version: String,
    pub kernel: String,
    pub arch: String,
    pub cpu_model: String,
    pub gpus: Vec<LocalGpuMetric>,
}

#[derive(Debug, Clone)]
struct StaticHostInfo {
    os: String,
    hostname: String,
    os_version: String,
    kernel: String,
    arch: String,
    cpu_model: String,
    cpu_cores: i32,
}

#[derive(Default)]
struct SlowCache {
    gpus: Vec<LocalGpuMetric>,
    #[cfg(not(target_os = "windows"))]
    disk: Option<(f64, f64, f64)>, // (used_pct, free_gb, total_gb)
    last_updated: Option<Instant>,
}

static STATIC_INFO: OnceLock<StaticHostInfo> = OnceLock::new();
static SLOW_CACHE: OnceLock<Mutex<SlowCache>> = OnceLock::new();
static SLOW_REFRESHING: AtomicBool = AtomicBool::new(false);

fn round1(v: f64) -> f64 {
    if !v.is_finite() {
        return 0.0;
    }
    (v * 10.0).round() / 10.0
}

pub fn format_uptime_secs(total_secs: u64) -> String {
    let days = total_secs / 86_400;
    let hours = (total_secs % 86_400) / 3_600;
    let mins = (total_secs % 3_600) / 60;
    if days > 0 {
        format!("{days}d {hours}h {mins}m")
    } else if hours > 0 {
        format!("{hours}h {mins}m")
    } else {
        format!("{mins}m")
    }
}

fn slow_cache() -> &'static Mutex<SlowCache> {
    SLOW_CACHE.get_or_init(|| Mutex::new(SlowCache::default()))
}

fn static_host_info() -> &'static StaticHostInfo {
    STATIC_INFO.get_or_init(collect_static_host_info)
}

fn trigger_slow_cache_refresh_async() {
    if SLOW_REFRESHING.swap(true, Ordering::SeqCst) {
        return;
    }
    std::thread::spawn(|| {
        let gpus = collect_gpus_blocking();
        #[cfg(not(target_os = "windows"))]
        let disk = collect_unix_root_disk();
        if let Ok(mut g) = slow_cache().lock() {
            g.gpus = gpus;
            #[cfg(not(target_os = "windows"))]
            {
                if disk.is_some() {
                    g.disk = disk;
                }
            }
            g.last_updated = Some(Instant::now());
        }
        SLOW_REFRESHING.store(false, Ordering::SeqCst);
    });
}

/// Pre-warms static hardware info, CPU baseline sample, and GPU/disk cache in a background
/// thread so even the first `GET /peer/v1/metrics` responds in <5ms.
pub fn warm_local_metrics_cache() {
    std::thread::spawn(|| {
        let _ = static_host_info();
        let _ = sample_cpu_percent();
        trigger_slow_cache_refresh_async();
    });
}

/// Collects real local machine metrics quickly (<15ms) using OS syscalls/procfs plus a 5s
/// background-refreshed GPU cache.
pub fn collect_local_metrics() -> LocalHostMetrics {
    let info = static_host_info();
    let cpu_percent = round1(sample_cpu_percent());
    let (mem_used_mb, mem_total_mb) = sample_memory_mb();
    let (load_1m, load_5m, load_15m) = sample_load_avg();
    let uptime = format_uptime_secs(sample_uptime_secs());

    let (gpus, need_refresh) = {
        let g = slow_cache().lock().unwrap();
        let stale = g
            .last_updated
            .map(|t| t.elapsed() >= Duration::from_secs(5))
            .unwrap_or(true);
        (g.gpus.clone(), stale)
    };
    if need_refresh {
        trigger_slow_cache_refresh_async();
    }

    let (disk_used_pct, disk_free_gb, disk_total_gb) = sample_root_disk();

    LocalHostMetrics {
        ok: true,
        os: info.os.clone(),
        cpu_percent,
        cpu_cores: info.cpu_cores,
        mem_used_mb,
        mem_total_mb,
        disk_used_pct: round1(disk_used_pct),
        disk_free_gb: round1(disk_free_gb),
        disk_total_gb: round1(disk_total_gb),
        load_1m: round1(load_1m),
        load_5m: round1(load_5m),
        load_15m: round1(load_15m),
        uptime,
        hostname: info.hostname.clone(),
        os_version: info.os_version.clone(),
        kernel: info.kernel.clone(),
        arch: info.arch.clone(),
        cpu_model: info.cpu_model.clone(),
        gpus,
    }
}

pub fn collect_local_metrics_json() -> Value {
    serde_json::to_value(collect_local_metrics()).unwrap_or_else(|_| serde_json::json!({"ok": false}))
}

// =============================================================================
// Shared Parsers (unit-tested on all platforms)
// =============================================================================

pub fn parse_nvidia_smi_csv(raw: &str) -> Vec<LocalGpuMetric> {
    let mut out = Vec::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let cols: Vec<&str> = trimmed.split(',').map(|s| s.trim()).collect();
        if cols.len() < 5 {
            continue;
        }
        let Ok(index) = cols[0].parse::<i32>() else {
            continue;
        };
        let name = cols[1].to_string();
        let util_percent = round1(cols[2].parse::<f64>().unwrap_or(0.0).clamp(0.0, 100.0));
        let mem_used_mb = cols[3].parse::<f64>().unwrap_or(0.0).max(0.0).round() as u64;
        let mem_total_mb = cols[4].parse::<f64>().unwrap_or(0.0).max(0.0).round() as u64;
        let temp_c = cols
            .get(5)
            .and_then(|s| s.parse::<f64>().ok())
            .map(|t| t.round() as i32);
        out.push(LocalGpuMetric {
            index,
            name,
            util_percent,
            mem_used_mb,
            mem_total_mb,
            temp_c,
        });
    }
    out
}

pub fn parse_proc_stat_cpu_totals(raw: &str) -> Option<(u64, u64)> {
    let first = raw.lines().next()?.trim();
    if !first.starts_with("cpu") {
        return None;
    }
    let vals: Vec<u64> = first
        .split_whitespace()
        .skip(1)
        .filter_map(|s| s.parse::<u64>().ok())
        .collect();
    if vals.len() < 4 {
        return None;
    }
    let idle = vals[3].saturating_add(*vals.get(4).unwrap_or(&0));
    let total: u64 = vals.iter().copied().sum();
    Some((idle, total))
}

pub fn parse_proc_meminfo_mb(raw: &str) -> (u64, u64) {
    let mut total_kb: u64 = 0;
    let mut avail_kb: Option<u64> = None;
    let mut free_kb: u64 = 0;
    let mut buffers_kb: u64 = 0;
    let mut cached_kb: u64 = 0;
    for line in raw.lines() {
        let mut parts = line.split_whitespace();
        let Some(key) = parts.next() else { continue };
        let Some(val) = parts.next().and_then(|s| s.parse::<u64>().ok()) else {
            continue;
        };
        match key {
            "MemTotal:" => total_kb = val,
            "MemAvailable:" => avail_kb = Some(val),
            "MemFree:" => free_kb = val,
            "Buffers:" => buffers_kb = val,
            "Cached:" => cached_kb = val,
            _ => {}
        }
    }
    let avail = avail_kb.unwrap_or_else(|| free_kb.saturating_add(buffers_kb).saturating_add(cached_kb));
    let used_kb = total_kb.saturating_sub(avail);
    (used_kb / 1024, total_kb / 1024)
}

pub fn parse_df_kp_root(raw: &str) -> Option<(f64, f64, f64)> {
    // Filesystem 1024-blocks Used Available Capacity Mounted on
    for line in raw.lines().skip(1) {
        let cols: Vec<&str> = line.split_whitespace().collect();
        if cols.len() >= 5 {
            if let (Ok(total_kb), Ok(used_kb), Ok(avail_kb)) = (
                cols[1].parse::<f64>(),
                cols[2].parse::<f64>(),
                cols[3].parse::<f64>(),
            ) {
                if total_kb > 0.0 {
                    let total_gb = total_kb / (1024.0 * 1024.0);
                    let free_gb = avail_kb / (1024.0 * 1024.0);
                    let used_pct = (used_kb / total_kb * 100.0).clamp(0.0, 100.0);
                    return Some((used_pct, free_gb, total_gb));
                }
            }
        }
    }
    None
}

fn query_nvidia_smi() -> Vec<LocalGpuMetric> {
    let args = [
        "--query-gpu=index,name,utilization.gpu,memory.used,memory.total,temperature.gpu",
        "--format=csv,noheader,nounits",
    ];
    #[allow(unused_mut)]
    let mut candidates: Vec<&str> = vec!["nvidia-smi"];
    #[cfg(target_os = "windows")]
    {
        candidates.push(r"C:\Windows\System32\nvidia-smi.exe");
        candidates.push(r"C:\Program Files\NVIDIA Corporation\NVSMI\nvidia-smi.exe");
    }
    #[cfg(target_os = "linux")]
    {
        candidates.push("/usr/bin/nvidia-smi");
        candidates.push("/usr/local/bin/nvidia-smi");
    }
    for bin in candidates {
        let mut cmd = Command::new(bin);
        cmd.args(args);
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(0x0800_0000);
        }
        if let Ok(out) = cmd.output() {
            if out.status.success() {
                let txt = String::from_utf8_lossy(&out.stdout);
                let parsed = parse_nvidia_smi_csv(&txt);
                if !parsed.is_empty() {
                    return parsed;
                }
            }
        }
    }
    Vec::new()
}

// =============================================================================
// Windows Native Syscall Implementation (Zero PowerShell)
// =============================================================================

#[cfg(target_os = "windows")]
mod imp {
    use super::*;

    #[repr(C)]
    #[derive(Default, Copy, Clone)]
    struct FileTime {
        dw_low_date_time: u32,
        dw_high_date_time: u32,
    }

    impl FileTime {
        fn to_u64(self) -> u64 {
            ((self.dw_high_date_time as u64) << 32) | (self.dw_low_date_time as u64)
        }
    }

    #[repr(C)]
    struct MemoryStatusEx {
        dw_length: u32,
        dw_memory_load: u32,
        ull_total_phys: u64,
        ull_avail_phys: u64,
        ull_total_page_file: u64,
        ull_avail_page_file: u64,
        ull_total_virtual: u64,
        ull_avail_virtual: u64,
        ull_avail_extended_virtual: u64,
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn GetSystemTimes(
            lp_idle_time: *mut FileTime,
            lp_kernel_time: *mut FileTime,
            lp_user_time: *mut FileTime,
        ) -> i32;
        fn GlobalMemoryStatusEx(lp_buffer: *mut MemoryStatusEx) -> i32;
        fn GetDiskFreeSpaceExW(
            lp_directory_name: *const u16,
            lp_free_bytes_available_to_caller: *mut u64,
            lp_total_number_of_bytes: *mut u64,
            lp_total_number_of_free_bytes: *mut u64,
        ) -> i32;
        fn GetTickCount64() -> u64;
    }

    #[link(name = "advapi32")]
    extern "system" {
        fn RegOpenKeyExW(
            h_key: isize,
            lp_sub_key: *const u16,
            ul_options: u32,
            sam_desired: u32,
            phk_result: *mut isize,
        ) -> i32;
        fn RegQueryValueExW(
            h_key: isize,
            lp_value_name: *const u16,
            lp_reserved: *mut u32,
            lp_type: *mut u32,
            lp_data: *mut u8,
            lpcb_data: *mut u32,
        ) -> i32;
        fn RegCloseKey(h_key: isize) -> i32;
    }

    const HKEY_LOCAL_MACHINE: isize = 0x8000_0002u32 as i32 as isize;
    const KEY_READ: u32 = 0x20019;
    const REG_SZ: u32 = 1;
    const REG_EXPAND_SZ: u32 = 2;
    const REG_BINARY: u32 = 3;
    const REG_DWORD: u32 = 4;
    const REG_QWORD: u32 = 11;

    fn wide(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }

    fn reg_read_string(subkey: &str, value_name: &str) -> Option<String> {
        unsafe {
            let mut hkey: isize = 0;
            let sk = wide(subkey);
            if RegOpenKeyExW(HKEY_LOCAL_MACHINE, sk.as_ptr(), 0, KEY_READ, &mut hkey) != 0 {
                return None;
            }
            let vn = wide(value_name);
            let mut ty: u32 = 0;
            let mut len: u32 = 0;
            let rc1 = RegQueryValueExW(
                hkey,
                vn.as_ptr(),
                std::ptr::null_mut(),
                &mut ty,
                std::ptr::null_mut(),
                &mut len,
            );
            if rc1 != 0 || len == 0 || (ty != REG_SZ && ty != REG_EXPAND_SZ) {
                RegCloseKey(hkey);
                return None;
            }
            let mut buf = vec![0u8; len as usize];
            let rc2 = RegQueryValueExW(
                hkey,
                vn.as_ptr(),
                std::ptr::null_mut(),
                &mut ty,
                buf.as_mut_ptr(),
                &mut len,
            );
            RegCloseKey(hkey);
            if rc2 != 0 {
                return None;
            }
            let u16s: Vec<u16> = buf
                .chunks_exact(2)
                .map(|c| u16::from_le_bytes([c[0], c[1]]))
                .take_while(|&c| c != 0)
                .collect();
            let s = String::from_utf16_lossy(&u16s).trim().to_string();
            if s.is_empty() { None } else { Some(s) }
        }
    }

    fn reg_read_u64(subkey: &str, value_name: &str) -> Option<u64> {
        unsafe {
            let mut hkey: isize = 0;
            let sk = wide(subkey);
            if RegOpenKeyExW(HKEY_LOCAL_MACHINE, sk.as_ptr(), 0, KEY_READ, &mut hkey) != 0 {
                return None;
            }
            let vn = wide(value_name);
            let mut ty: u32 = 0;
            let mut buf = [0u8; 8];
            let mut len: u32 = buf.len() as u32;
            let rc = RegQueryValueExW(
                hkey,
                vn.as_ptr(),
                std::ptr::null_mut(),
                &mut ty,
                buf.as_mut_ptr(),
                &mut len,
            );
            RegCloseKey(hkey);
            if rc != 0 {
                return None;
            }
            match ty {
                REG_QWORD if len >= 8 => Some(u64::from_le_bytes(buf)),
                REG_DWORD if len >= 4 => Some(u32::from_le_bytes([buf[0], buf[1], buf[2], buf[3]]) as u64),
                REG_BINARY if len >= 8 => Some(u64::from_le_bytes(buf)),
                REG_BINARY if len >= 4 => Some(u32::from_le_bytes([buf[0], buf[1], buf[2], buf[3]]) as u64),
                _ => None,
            }
        }
    }

    fn read_system_times() -> Option<(u64, u64, u64)> {
        let mut idle = FileTime::default();
        let mut kernel = FileTime::default();
        let mut user = FileTime::default();
        let ok = unsafe { GetSystemTimes(&mut idle, &mut kernel, &mut user) };
        if ok == 0 {
            return None;
        }
        Some((idle.to_u64(), kernel.to_u64(), user.to_u64()))
    }

    struct CpuPrev {
        idle: u64,
        kernel: u64,
        user: u64,
        sampled_at: Instant,
        last_pct: f64,
    }

    static CPU_PREV: OnceLock<Mutex<Option<CpuPrev>>> = OnceLock::new();

    pub fn sample_cpu_percent() -> f64 {
        let cell = CPU_PREV.get_or_init(|| Mutex::new(None));
        let mut guard = cell.lock().unwrap();
        let Some((idle, kernel, user)) = read_system_times() else {
            return 0.0;
        };
        let now = Instant::now();
        if let Some(ref mut prev) = *guard {
            if now.duration_since(prev.sampled_at) < Duration::from_millis(300) {
                return prev.last_pct;
            }
            let d_idle = idle.saturating_sub(prev.idle);
            let d_kernel = kernel.saturating_sub(prev.kernel);
            let d_user = user.saturating_sub(prev.user);
            let total = d_kernel.saturating_add(d_user);
            let pct = if total > 0 {
                let busy = total.saturating_sub(d_idle);
                (busy as f64 / total as f64 * 100.0).clamp(0.0, 100.0)
            } else {
                prev.last_pct
            };
            prev.idle = idle;
            prev.kernel = kernel;
            prev.user = user;
            prev.sampled_at = now;
            prev.last_pct = pct;
            pct
        } else {
            // Cold first sample: record baseline immediately (0ms wait if warmed; tiny 50ms fallback if not)
            drop(guard);
            std::thread::sleep(Duration::from_millis(50));
            let (idle2, kernel2, user2) = read_system_times().unwrap_or((idle, kernel, user));
            let d_idle = idle2.saturating_sub(idle);
            let d_kernel = kernel2.saturating_sub(kernel);
            let d_user = user2.saturating_sub(user);
            let total = d_kernel.saturating_add(d_user);
            let pct = if total > 0 {
                let busy = total.saturating_sub(d_idle);
                (busy as f64 / total as f64 * 100.0).clamp(0.0, 100.0)
            } else {
                0.0
            };
            let mut g2 = cell.lock().unwrap();
            *g2 = Some(CpuPrev {
                idle: idle2,
                kernel: kernel2,
                user: user2,
                sampled_at: Instant::now(),
                last_pct: pct,
            });
            pct
        }
    }

    pub fn sample_memory_mb() -> (u64, u64) {
        unsafe {
            let mut ms: MemoryStatusEx = std::mem::zeroed();
            ms.dw_length = std::mem::size_of::<MemoryStatusEx>() as u32;
            if GlobalMemoryStatusEx(&mut ms) == 0 {
                return (0, 0);
            }
            let total_mb = ms.ull_total_phys / (1024 * 1024);
            let used_mb = ms.ull_total_phys.saturating_sub(ms.ull_avail_phys) / (1024 * 1024);
            (used_mb, total_mb)
        }
    }

    pub fn sample_root_disk() -> (f64, f64, f64) {
        unsafe {
            let path = wide("C:\\");
            let mut free_avail: u64 = 0;
            let mut total: u64 = 0;
            let mut total_free: u64 = 0;
            if GetDiskFreeSpaceExW(path.as_ptr(), &mut free_avail, &mut total, &mut total_free) == 0
                || total == 0
            {
                return (0.0, 0.0, 0.0);
            }
            let gb = 1024.0 * 1024.0 * 1024.0;
            let total_gb = total as f64 / gb;
            let free_gb = free_avail as f64 / gb;
            let used_pct = ((total.saturating_sub(free_avail)) as f64 / total as f64 * 100.0)
                .clamp(0.0, 100.0);
            (used_pct, free_gb, total_gb)
        }
    }

    pub fn sample_load_avg() -> (f64, f64, f64) {
        (0.0, 0.0, 0.0)
    }

    pub fn sample_uptime_secs() -> u64 {
        unsafe { GetTickCount64() / 1000 }
    }

    pub fn collect_static_host_info() -> StaticHostInfo {
        let hostname = std::env::var("COMPUTERNAME")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "Windows".to_string());
        let cpu_model = reg_read_string(
            r"HARDWARE\DESCRIPTION\System\CentralProcessor\0",
            "ProcessorNameString",
        )
        .unwrap_or_default();
        let build_str = reg_read_string(
            r"SOFTWARE\Microsoft\Windows NT\CurrentVersion",
            "CurrentBuildNumber",
        )
        .unwrap_or_default();
        let build_num: u32 = build_str.parse().unwrap_or(0);
        let mut prod = reg_read_string(
            r"SOFTWARE\Microsoft\Windows NT\CurrentVersion",
            "ProductName",
        )
        .unwrap_or_else(|| "Windows".to_string());
        if build_num >= 22000 && prod.contains("Windows 10") {
            prod = prod.replace("Windows 10", "Windows 11");
        }
        let disp_ver = reg_read_string(
            r"SOFTWARE\Microsoft\Windows NT\CurrentVersion",
            "DisplayVersion",
        )
        .unwrap_or_default();
        let os_version = if !disp_ver.is_empty() && !prod.contains(&disp_ver) {
            format!("{prod} {disp_ver}")
        } else {
            prod
        };
        let kernel = if !build_str.is_empty() {
            format!("NT 10.0.{build_str}")
        } else {
            "Windows NT".to_string()
        };
        let cpu_cores = std::thread::available_parallelism()
            .map(|n| n.get() as i32)
            .unwrap_or(1);
        StaticHostInfo {
            os: "windows".to_string(),
            hostname,
            os_version,
            kernel,
            arch: std::env::consts::ARCH.to_string(),
            cpu_model,
            cpu_cores,
        }
    }

    use std::ffi::c_void;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct Guid {
        data1: u32,
        data2: u16,
        data3: u16,
        data4: [u8; 8],
    }

    #[repr(C)]
    struct DxgiAdapterDesc1 {
        description: [u16; 128],
        vendor_id: u32,
        device_id: u32,
        sub_sys_id: u32,
        revision: u32,
        dedicated_video_memory: usize,
        dedicated_system_memory: usize,
        shared_system_memory: usize,
        adapter_luid_low: u32,
        adapter_luid_high: i32,
        flags: u32,
    }

    #[repr(C)]
    struct DxgiQueryVideoMemoryInfo {
        budget: u64,
        current_usage: u64,
        available_for_reservation: u64,
        current_reservation: u64,
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn LoadLibraryA(lp_lib_file_name: *const u8) -> *mut c_void;
        fn GetProcAddress(h_module: *mut c_void, lp_proc_name: *const u8) -> *mut c_void;
    }

    fn is_virtual_or_software_gpu_name(name: &str) -> bool {
        let low = name.to_ascii_lowercase();
        low.contains("microsoft basic")
            || low.contains("virtual")
            || low.contains("parsec")
            || low.contains("sudomaker")
            || low.contains("iddsample")
            || low.contains("remote desktop")
            || low.contains("remote display")
            || low.contains("mttvdd")
            || low.contains("luminoncore")
            || low.contains("parallels")
            || low.contains("vmware")
            || low.contains("virtio")
            || low.contains("virtualbox")
            || low.contains("vbox")
    }

    /// Queries ONLY currently present, driver-active hardware GPUs via Win32 DXGI
    /// (`CreateDXGIFactory1` -> `EnumAdapters1` -> `GetDesc1` + `IDXGIAdapter3::QueryVideoMemoryInfo`).
    /// Unlike enumerating `Control\Class\{4d36e968-...}\000*` in Registry, DXGI never returns
    /// unplugged / previously-installed ghost GPUs (e.g. an old RX 9060 XT after upgrading to RX 9070 XT)
    /// and also reports accurate 64-bit VRAM capacity & live local VRAM usage on AMD/Intel GPUs.
    fn query_dxgi_gpus() -> Option<Vec<LocalGpuMetric>> {
        const IID_IDXGI_FACTORY1: Guid = Guid {
            data1: 0x770a_ae78,
            data2: 0xf26f,
            data3: 0x4dba,
            data4: [0xa8, 0x29, 0x25, 0x3c, 0x83, 0xd1, 0xb3, 0x87],
        };
        const IID_IDXGI_ADAPTER3: Guid = Guid {
            data1: 0x6459_67a4,
            data2: 0x1392,
            data3: 0x4310,
            data4: [0xa7, 0x98, 0x80, 0x53, 0xce, 0x3e, 0x93, 0xfd],
        };
        const DXGI_ADAPTER_FLAG_REMOTE: u32 = 1;
        const DXGI_ADAPTER_FLAG_SOFTWARE: u32 = 2;

        type CreateDxgiFactory1Fn =
            unsafe extern "system" fn(*const Guid, *mut *mut c_void) -> i32;
        type ReleaseFn = unsafe extern "system" fn(*mut c_void) -> u32;
        type QueryInterfaceFn =
            unsafe extern "system" fn(*mut c_void, *const Guid, *mut *mut c_void) -> i32;
        type EnumAdapters1Fn =
            unsafe extern "system" fn(*mut c_void, u32, *mut *mut c_void) -> i32;
        type GetDesc1Fn =
            unsafe extern "system" fn(*mut c_void, *mut DxgiAdapterDesc1) -> i32;
        type QueryVideoMemoryInfoFn =
            unsafe extern "system" fn(*mut c_void, u32, u32, *mut DxgiQueryVideoMemoryInfo) -> i32;

        static CREATE_FACTORY_FN: OnceLock<usize> = OnceLock::new();
        let fn_addr = *CREATE_FACTORY_FN.get_or_init(|| unsafe {
            let hmod = LoadLibraryA(b"dxgi.dll\0".as_ptr());
            if hmod.is_null() {
                return 0;
            }
            GetProcAddress(hmod, b"CreateDXGIFactory1\0".as_ptr()) as usize
        });
        if fn_addr == 0 {
            return None;
        }

        unsafe {
            let create_factory: CreateDxgiFactory1Fn = std::mem::transmute(fn_addr);
            let mut factory: *mut c_void = std::ptr::null_mut();
            if create_factory(&IID_IDXGI_FACTORY1, &mut factory) < 0 || factory.is_null() {
                return None;
            }

            let factory_vtbl = *(factory as *const *const *const c_void);
            let factory_release: ReleaseFn = std::mem::transmute(*factory_vtbl.add(2));
            let enum_adapters1: EnumAdapters1Fn = std::mem::transmute(*factory_vtbl.add(12));

            let mut out = Vec::new();
            let mut seen_luids: Vec<(u32, i32)> = Vec::new();
            let mut idx = 0i32;

            for adapter_i in 0..16u32 {
                let mut adapter: *mut c_void = std::ptr::null_mut();
                let hr = enum_adapters1(factory, adapter_i, &mut adapter);
                if hr < 0 || adapter.is_null() {
                    break;
                }
                let adapter_vtbl = *(adapter as *const *const *const c_void);
                let adapter_qi: QueryInterfaceFn = std::mem::transmute(*adapter_vtbl.add(0));
                let adapter_release: ReleaseFn = std::mem::transmute(*adapter_vtbl.add(2));
                let get_desc1: GetDesc1Fn = std::mem::transmute(*adapter_vtbl.add(10));

                let mut desc: DxgiAdapterDesc1 = std::mem::zeroed();
                if get_desc1(adapter, &mut desc) >= 0 {
                    let is_sw_or_remote =
                        (desc.flags & (DXGI_ADAPTER_FLAG_SOFTWARE | DXGI_ADAPTER_FLAG_REMOTE)) != 0;
                    let luid = (desc.adapter_luid_low, desc.adapter_luid_high);
                    if !is_sw_or_remote && !seen_luids.contains(&luid) {
                        let nul_pos = desc
                            .description
                            .iter()
                            .position(|&c| c == 0)
                            .unwrap_or(desc.description.len());
                        let name = String::from_utf16_lossy(&desc.description[..nul_pos])
                            .trim()
                            .to_string();
                        if !name.is_empty() && !is_virtual_or_software_gpu_name(&name) {
                            seen_luids.push(luid);
                            let mem_total_mb = (desc.dedicated_video_memory as u64) / (1024 * 1024);
                            let mut mem_used_mb = 0u64;

                            let mut adapter3: *mut c_void = std::ptr::null_mut();
                            if adapter_qi(adapter, &IID_IDXGI_ADAPTER3, &mut adapter3) >= 0
                                && !adapter3.is_null()
                            {
                                let a3_vtbl = *(adapter3 as *const *const *const c_void);
                                let a3_release: ReleaseFn = std::mem::transmute(*a3_vtbl.add(2));
                                let query_vmem: QueryVideoMemoryInfoFn =
                                    std::mem::transmute(*a3_vtbl.add(14));
                                let mut vmi: DxgiQueryVideoMemoryInfo = std::mem::zeroed();
                                // Segment group 0 = DXGI_MEMORY_SEGMENT_GROUP_LOCAL (dedicated VRAM)
                                if query_vmem(adapter3, 0, 0, &mut vmi) >= 0 {
                                    mem_used_mb = vmi.current_usage / (1024 * 1024);
                                }
                                a3_release(adapter3);
                            }

                            out.push(LocalGpuMetric {
                                index: idx,
                                name,
                                util_percent: 0.0,
                                mem_used_mb,
                                mem_total_mb,
                                temp_c: None,
                            });
                            idx += 1;
                        }
                    }
                }
                adapter_release(adapter);
            }

            factory_release(factory);
            Some(out)
        }
    }

    pub fn collect_gpus_blocking() -> Vec<LocalGpuMetric> {
        let nv = query_nvidia_smi();
        if !nv.is_empty() {
            return nv;
        }
        // Primary (instant, <1ms, zero PowerShell/WMI, live hardware ONLY):
        // DXGI enumerates only currently installed & active GPUs, never stale Registry history!
        if let Some(dxgi_gpus) = query_dxgi_gpus() {
            return dxgi_gpus;
        }
        // Last-resort headless fallback when dxgi.dll is unavailable
        let mut out = Vec::new();
        let mut idx = 0i32;
        for slot in 0..8 {
            let subkey = format!(
                r"SYSTEM\CurrentControlSet\Control\Class\{{4d36e968-e325-11ce-bfc1-08002be10318}}\{slot:04}"
            );
            let Some(name) = reg_read_string(&subkey, "DriverDesc") else {
                continue;
            };
            if is_virtual_or_software_gpu_name(&name) {
                continue;
            }
            let vram_bytes = reg_read_u64(&subkey, "HardwareInformation.qwMemorySize")
                .or_else(|| reg_read_u64(&subkey, "HardwareInformation.MemorySize"))
                .unwrap_or(0);
            let mem_total_mb = vram_bytes / (1024 * 1024);
            out.push(LocalGpuMetric {
                index: idx,
                name,
                util_percent: 0.0,
                mem_used_mb: 0,
                mem_total_mb,
                temp_c: None,
            });
            idx += 1;
        }
        out
    }
}

// =============================================================================
// Linux / Unix Implementation
// =============================================================================

#[cfg(not(target_os = "windows"))]
mod imp {
    use super::*;
    use std::fs;

    #[cfg(not(target_os = "macos"))]
    struct CpuPrev {
        idle: u64,
        total: u64,
        sampled_at: Instant,
        last_pct: f64,
    }

    #[cfg(not(target_os = "macos"))]
    static CPU_PREV: OnceLock<Mutex<Option<CpuPrev>>> = OnceLock::new();

    pub fn sample_cpu_percent() -> f64 {
        #[cfg(target_os = "macos")]
        {
            let cores = std::thread::available_parallelism()
                .map(|n| n.get() as f64)
                .unwrap_or(1.0)
                .max(1.0);
            if let Ok(out) = Command::new("/bin/ps").args(["-A", "-o", "%cpu"]).output() {
                if out.status.success() {
                    let sum: f64 = String::from_utf8_lossy(&out.stdout)
                        .lines()
                        .skip(1)
                        .filter_map(|l| l.trim().parse::<f64>().ok())
                        .sum();
                    return (sum / cores).clamp(0.0, 100.0);
                }
            }
            return 0.0;
        }
        #[cfg(not(target_os = "macos"))]
        {
        let Ok(raw) = fs::read_to_string("/proc/stat") else {
            return 0.0;
        };
        let Some((idle, total)) = parse_proc_stat_cpu_totals(&raw) else {
            return 0.0;
        };
        let cell = CPU_PREV.get_or_init(|| Mutex::new(None));
        let mut guard = cell.lock().unwrap();
        let now = Instant::now();
        if let Some(ref mut prev) = *guard {
            if now.duration_since(prev.sampled_at) < Duration::from_millis(300) {
                return prev.last_pct;
            }
            let d_total = total.saturating_sub(prev.total);
            let d_idle = idle.saturating_sub(prev.idle);
            let pct = if d_total > 0 {
                ((d_total.saturating_sub(d_idle)) as f64 / d_total as f64 * 100.0).clamp(0.0, 100.0)
            } else {
                prev.last_pct
            };
            prev.idle = idle;
            prev.total = total;
            prev.sampled_at = now;
            prev.last_pct = pct;
            pct
        } else {
            drop(guard);
            std::thread::sleep(Duration::from_millis(50));
            let (idle2, total2) = fs::read_to_string("/proc/stat")
                .ok()
                .and_then(|r| parse_proc_stat_cpu_totals(&r))
                .unwrap_or((idle, total));
            let d_total = total2.saturating_sub(total);
            let d_idle = idle2.saturating_sub(idle);
            let pct = if d_total > 0 {
                ((d_total.saturating_sub(d_idle)) as f64 / d_total as f64 * 100.0).clamp(0.0, 100.0)
            } else {
                0.0
            };
            let mut g2 = cell.lock().unwrap();
            *g2 = Some(CpuPrev {
                idle: idle2,
                total: total2,
                sampled_at: Instant::now(),
                last_pct: pct,
            });
            pct
        }
        }
    }

    pub fn sample_memory_mb() -> (u64, u64) {
        #[cfg(target_os = "macos")]
        {
            let total_bytes = Command::new("/usr/sbin/sysctl")
                .args(["-n", "hw.memsize"])
                .output()
                .ok()
                .and_then(|o| String::from_utf8_lossy(&o.stdout).trim().parse::<u64>().ok())
                .unwrap_or(0);
            let total_mb = total_bytes / (1024 * 1024);
            if total_mb == 0 {
                return (0, 0);
            }
            if let Ok(out) = Command::new("/usr/bin/vm_stat").output() {
                if out.status.success() {
                    let txt = String::from_utf8_lossy(&out.stdout);
                    let mut page_size: u64 = 16384;
                    let mut active: u64 = 0;
                    let mut wired: u64 = 0;
                    let mut compressed: u64 = 0;
                    for line in txt.lines() {
                        if let Some(pos) = line.find("page size of ") {
                            let rest = &line[pos + "page size of ".len()..];
                            if let Some(ps) = rest.split_whitespace().next().and_then(|s| s.parse::<u64>().ok()) {
                                if ps >= 4096 {
                                    page_size = ps;
                                }
                            }
                        } else if let Some((k, v)) = line.split_once(':') {
                            let n = v.trim().trim_end_matches('.').parse::<u64>().unwrap_or(0);
                            match k.trim() {
                                "Pages active" => active = n,
                                "Pages wired down" => wired = n,
                                "Pages occupied by compressor" => compressed = n,
                                _ => {}
                            }
                        }
                    }
                    let used_mb = active
                        .saturating_add(wired)
                        .saturating_add(compressed)
                        .saturating_mul(page_size)
                        / (1024 * 1024);
                    return (used_mb.min(total_mb), total_mb);
                }
            }
            return (0, total_mb);
        }
        #[cfg(not(target_os = "macos"))]
        {
        if let Ok(raw) = fs::read_to_string("/proc/meminfo") {
            return parse_proc_meminfo_mb(&raw);
        }
        (0, 0)
        }
    }

    pub fn collect_unix_root_disk() -> Option<(f64, f64, f64)> {
        let out = Command::new("df").args(["-kP", "/"]).output().ok()?;
        if !out.status.success() {
            return None;
        }
        let txt = String::from_utf8_lossy(&out.stdout);
        let (used_pct, free_gb, total_gb) = parse_df_kp_root(&txt)?;
        #[cfg(target_os = "macos")]
        {
            // On macOS APFS, `/` is the tiny sealed system snapshot (`used_pct` ≈ 0%), while
            // `free_gb` / `total_gb` reflect the real APFS container capacity.
            if total_gb > 0.0 && used_pct < 1.0 && free_gb < total_gb {
                let real_pct = ((total_gb - free_gb) / total_gb * 100.0).clamp(0.0, 100.0);
                return Some((real_pct, free_gb, total_gb));
            }
        }
        Some((used_pct, free_gb, total_gb))
    }

    pub fn sample_root_disk() -> (f64, f64, f64) {
        if let Ok(g) = slow_cache().lock() {
            if let Some(d) = g.disk {
                return d;
            }
        }
        if let Some(d) = collect_unix_root_disk() {
            if let Ok(mut g) = slow_cache().lock() {
                g.disk = Some(d);
            }
            return d;
        }
        (0.0, 0.0, 0.0)
    }

    pub fn sample_load_avg() -> (f64, f64, f64) {
        #[cfg(target_os = "macos")]
        {
            if let Ok(out) = Command::new("/usr/sbin/sysctl").args(["-n", "vm.loadavg"]).output() {
                if out.status.success() {
                    let txt = String::from_utf8_lossy(&out.stdout);
                    let nums: Vec<f64> = txt
                        .trim_matches(|c: char| c == '{' || c == '}' || c.is_whitespace())
                        .split_whitespace()
                        .filter_map(|s| s.parse::<f64>().ok())
                        .collect();
                    if nums.len() >= 3 {
                        return (nums[0], nums[1], nums[2]);
                    }
                }
            }
            return (0.0, 0.0, 0.0);
        }
        #[cfg(not(target_os = "macos"))]
        {
        if let Ok(raw) = fs::read_to_string("/proc/loadavg") {
            let mut it = raw.split_whitespace();
            let l1 = it.next().and_then(|s| s.parse::<f64>().ok()).unwrap_or(0.0);
            let l5 = it.next().and_then(|s| s.parse::<f64>().ok()).unwrap_or(0.0);
            let l15 = it.next().and_then(|s| s.parse::<f64>().ok()).unwrap_or(0.0);
            return (l1, l5, l15);
        }
        (0.0, 0.0, 0.0)
        }
    }

    pub fn sample_uptime_secs() -> u64 {
        #[cfg(target_os = "macos")]
        {
            if let Ok(out) = Command::new("/usr/sbin/sysctl").args(["-n", "kern.boottime"]).output() {
                if out.status.success() {
                    let txt = String::from_utf8_lossy(&out.stdout);
                    if let Some(pos) = txt.find("sec = ") {
                        let rest = &txt[pos + "sec = ".len()..];
                        if let Some(boot) = rest.split(',').next().and_then(|s| s.trim().parse::<u64>().ok()) {
                            let now = std::time::SystemTime::now()
                                .duration_since(std::time::UNIX_EPOCH)
                                .map(|d| d.as_secs())
                                .unwrap_or(0);
                            return now.saturating_sub(boot);
                        }
                    }
                }
            }
            return 0;
        }
        #[cfg(not(target_os = "macos"))]
        {
        if let Ok(raw) = fs::read_to_string("/proc/uptime") {
            if let Some(secs) = raw.split_whitespace().next().and_then(|s| s.parse::<f64>().ok()) {
                return secs.max(0.0) as u64;
            }
        }
        0
        }
    }

    pub fn collect_static_host_info() -> StaticHostInfo {
        #[cfg(target_os = "macos")]
        {
            let run_str = |bin: &str, args: &[&str]| -> Option<String> {
                Command::new(bin)
                    .args(args)
                    .output()
                    .ok()
                    .filter(|o| o.status.success())
                    .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                    .filter(|s| !s.is_empty())
            };
            let hostname = std::env::var("NODEDECK_DEVICE_NAME")
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .or_else(|| run_str("/usr/sbin/scutil", &["--get", "ComputerName"]))
                .or_else(|| run_str("/usr/sbin/sysctl", &["-n", "kern.hostname"]))
                .unwrap_or_else(|| "macOS".to_string());
            let os_version = run_str("/usr/bin/sw_vers", &["-productVersion"])
                .map(|v| format!("macOS {v}"))
                .unwrap_or_else(|| "macOS".to_string());
            let kernel = run_str("/usr/sbin/sysctl", &["-n", "kern.osrelease"]).unwrap_or_default();
            let cpu_model =
                run_str("/usr/sbin/sysctl", &["-n", "machdep.cpu.brand_string"]).unwrap_or_default();
            let cpu_cores = std::thread::available_parallelism()
                .map(|n| n.get() as i32)
                .unwrap_or(1);
            return StaticHostInfo {
                os: "macos".to_string(),
                hostname,
                os_version,
                kernel,
                arch: std::env::consts::ARCH.to_string(),
                cpu_model,
                cpu_cores,
            };
        }

        #[cfg(not(target_os = "macos"))]
        {
        let os = if cfg!(target_os = "android") {
            "android"
        } else if cfg!(target_os = "ios") {
            "ios"
        } else {
            "linux"
        }
        .to_string();
        let hostname = std::env::var("NODEDECK_DEVICE_NAME")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .or_else(|| {
                fs::read_to_string("/proc/sys/kernel/hostname")
                    .or_else(|_| fs::read_to_string("/etc/hostname"))
                    .ok()
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("localhost"))
            })
            .unwrap_or_else(|| os.clone());
        let os_version = fs::read_to_string("/etc/os-release")
            .ok()
            .and_then(|txt| {
                txt.lines()
                    .find(|l| l.starts_with("PRETTY_NAME="))
                    .map(|l| l.trim_start_matches("PRETTY_NAME=").trim_matches('"').to_string())
            })
            .unwrap_or_else(|| {
                if cfg!(target_os = "android") {
                    "Android".into()
                } else if cfg!(target_os = "ios") {
                    "iOS".into()
                } else {
                    "Linux".into()
                }
            });
        let kernel = fs::read_to_string("/proc/sys/kernel/osrelease")
            .ok()
            .map(|s| s.trim().to_string())
            .unwrap_or_default();
        let cpu_model = fs::read_to_string("/proc/cpuinfo")
            .ok()
            .and_then(|txt| {
                txt.lines()
                    .find(|l| l.starts_with("model name") || l.starts_with("Model"))
                    .and_then(|l| l.split_once(':'))
                    .map(|(_, v)| v.trim().to_string())
            })
            .unwrap_or_default();
        let cpu_cores = std::thread::available_parallelism()
            .map(|n| n.get() as i32)
            .unwrap_or(1);
        StaticHostInfo {
            os,
            hostname,
            os_version,
            kernel,
            arch: std::env::consts::ARCH.to_string(),
            cpu_model,
            cpu_cores,
        }
        }
    }

    pub fn collect_gpus_blocking() -> Vec<LocalGpuMetric> {
        let nv = query_nvidia_smi();
        if !nv.is_empty() {
            return nv;
        }
        // Fallback: Linux DRM sysfs for AMD / Intel GPUs
        let mut out = Vec::new();
        let mut idx = 0i32;
        if let Ok(rd) = fs::read_dir("/sys/class/drm") {
            let mut cards: Vec<std::path::PathBuf> = rd
                .flatten()
                .map(|e| e.path())
                .filter(|p| {
                    p.file_name()
                        .and_then(|n| n.to_str())
                        .map(|n| n.starts_with("card") && n[4..].chars().all(|c| c.is_ascii_digit()))
                        .unwrap_or(false)
                })
                .collect();
            cards.sort();
            for card in cards {
                let dev = card.join("device");
                let busy = fs::read_to_string(dev.join("gpu_busy_percent"))
                    .ok()
                    .and_then(|s| s.trim().parse::<f64>().ok());
                let vram_total = fs::read_to_string(dev.join("mem_info_vram_total"))
                    .ok()
                    .and_then(|s| s.trim().parse::<u64>().ok());
                let vram_used = fs::read_to_string(dev.join("mem_info_vram_used"))
                    .ok()
                    .and_then(|s| s.trim().parse::<u64>().ok());
                if busy.is_none() && vram_total.is_none() {
                    continue;
                }
                let vendor_id = fs::read_to_string(dev.join("vendor")).unwrap_or_default();
                let name = if vendor_id.contains("0x1002") {
                    "AMD Radeon GPU".to_string()
                } else if vendor_id.contains("0x8086") {
                    "Intel GPU".to_string()
                } else {
                    "DRM GPU".to_string()
                };
                out.push(LocalGpuMetric {
                    index: idx,
                    name,
                    util_percent: round1(busy.unwrap_or(0.0).clamp(0.0, 100.0)),
                    mem_used_mb: vram_used.unwrap_or(0) / (1024 * 1024),
                    mem_total_mb: vram_total.unwrap_or(0) / (1024 * 1024),
                    temp_c: None,
                });
                idx += 1;
            }
        }
        out
    }
}

use imp::{
    collect_gpus_blocking, collect_static_host_info, sample_cpu_percent, sample_load_avg,
    sample_memory_mb, sample_root_disk, sample_uptime_secs,
};
#[cfg(not(target_os = "windows"))]
use imp::collect_unix_root_disk;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_nvidia_smi_csv_rows() {
        let csv = "0, NVIDIA GeForce RTX 4090, 23, 3450, 24564, 52\n1, NVIDIA GeForce RTX 3090, 0, 120, 24576, 39\n";
        let gpus = parse_nvidia_smi_csv(csv);
        assert_eq!(gpus.len(), 2);
        assert_eq!(gpus[0].index, 0);
        assert_eq!(gpus[0].name, "NVIDIA GeForce RTX 4090");
        assert_eq!(gpus[0].util_percent, 23.0);
        assert_eq!(gpus[0].mem_used_mb, 3450);
        assert_eq!(gpus[0].mem_total_mb, 24564);
        assert_eq!(gpus[0].temp_c, Some(52));
    }

    #[test]
    fn parses_proc_stat_and_meminfo_and_df() {
        let stat = "cpu  1000 100 500 8000 200 0 0 0 0 0\ncpu0 500 50 250 4000 100 0 0 0 0 0\n";
        assert_eq!(parse_proc_stat_cpu_totals(stat), Some((8200, 9800)));

        let meminfo = "MemTotal:       33554432 kB\nMemFree:         2097152 kB\nMemAvailable:   20971520 kB\n";
        assert_eq!(parse_proc_meminfo_mb(meminfo), (12288, 32768));

        let df = "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/nvme0n1p2 1048576000 419430400 629145600 40% /\n";
        let (pct, free_gb, total_gb) = parse_df_kp_root(df).unwrap();
        assert!((pct - 40.0).abs() < 0.1);
        assert!((free_gb - 600.0).abs() < 0.1);
        assert!((total_gb - 1000.0).abs() < 0.1);
    }

    #[test]
    fn formats_uptime_and_builds_json_schema() {
        assert_eq!(format_uptime_secs(90_060), "1d 1h 1m");
        assert_eq!(format_uptime_secs(3_720), "1h 2m");
        assert_eq!(format_uptime_secs(300), "5m");

        let v = collect_local_metrics_json();
        assert_eq!(v["ok"], serde_json::json!(true));
        assert!(v["cpu_cores"].as_i64().unwrap_or(0) >= 1);
        assert!(v["gpus"].is_array());
    }
}
