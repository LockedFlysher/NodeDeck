//! Remote Desktop Microphone Passthrough (`RemoteMicManager`).
//!
//! Provides both sides of authenticated PCM16LE microphone passthrough over PeerFS (`:48025`):
//! - **Host Receiver Side**: `/peer/v1/mic/{state,push,status}` — maintains a bounded 200ms
//!   jitter ring buffer (`VecDeque<i16>`), tracks RMS audio level (`0.0..=1.0`), packet/byte
//!   counters, and feeds an OS virtual-mic sink when available (Linux PulseAudio/PipeWire null
//!   sink + persistent `pacat`, or optional macOS BlackHole / Windows VB-Cable output), cleanly
//!   falling back to `"buffer"` when no virtual audio driver is present.
//! - **Client Sender Side**: `/api/stream/mic/{start,stop,status,push-test}` — captures REAL
//!   cross-platform hardware microphone PCM16LE frames (macOS `AudioToolbox` `AudioQueueNewInput`,
//!   Windows dynamic `winmm.dll` `waveIn*`, Linux `parec` / `pw-record`), computes real RMS level
//!   (`0.0..=1.0`), streams 30ms frames over PeerFS `/peer/v1/mic/push`, and guarantees clean
//!   hardware teardown on stream stop or engine shutdown.

use anyhow::{bail, Result};
use base64::Engine;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

pub const DEFAULT_MIC_SAMPLE_RATE: u32 = 48_000;
pub const DEFAULT_MIC_CHANNELS: u16 = 1;
pub const DEFAULT_CAPTURE_FRAME_MS: usize = 30;
pub const JITTER_BUFFER_MS: usize = 200;
pub const MAX_PCM_FRAME_BYTES: usize = 64 * 1024;
/// Maximum allowed base64 payload length corresponding to `MAX_PCM_FRAME_BYTES`.
pub const MAX_PCM_B64_LEN: usize = (MAX_PCM_FRAME_BYTES * 4) / 3 + 16;

pub fn clamp_sample_rate(sample_rate: u32) -> u32 {
    if sample_rate == 0 {
        DEFAULT_MIC_SAMPLE_RATE
    } else {
        sample_rate.clamp(8_000, 96_000)
    }
}

pub fn clamp_channels(channels: u16) -> u16 {
    if channels == 0 {
        DEFAULT_MIC_CHANNELS
    } else {
        channels.clamp(1, 2)
    }
}

/// Computes the exact PCM16LE byte length for one capture frame (clamped to 20ms..=40ms).
pub fn capture_frame_bytes(sample_rate: u32, channels: u16, frame_ms: usize) -> usize {
    let sr = clamp_sample_rate(sample_rate) as usize;
    let ch = clamp_channels(channels) as usize;
    let ms = frame_ms.clamp(20, 40);
    let samples = (sr * ch * ms / 1000).max(ch * 160);
    samples * 2
}

/// Computes the exact 200ms jitter ring-buffer capacity in `i16` samples.
pub fn jitter_capacity_samples(sample_rate: u32, channels: u16) -> usize {
    let sr = clamp_sample_rate(sample_rate) as usize;
    let ch = clamp_channels(channels) as usize;
    (sr * ch * JITTER_BUFFER_MS / 1000).max(160)
}

/// Decodes little-endian signed 16-bit PCM bytes into `i16` samples.
pub fn decode_pcm16le(bytes: &[u8]) -> Result<Vec<i16>> {
    if bytes.len() % 2 != 0 {
        bail!("PCM16LE payload must have an even number of bytes");
    }
    let mut out = Vec::with_capacity(bytes.len() / 2);
    for chunk in bytes.chunks_exact(2) {
        out.push(i16::from_le_bytes([chunk[0], chunk[1]]));
    }
    Ok(out)
}

/// Encodes `i16` PCM samples into little-endian bytes.
pub fn encode_pcm16le(samples: &[i16]) -> Vec<u8> {
    let mut out = Vec::with_capacity(samples.len() * 2);
    for &s in samples {
        out.extend_from_slice(&s.to_le_bytes());
    }
    out
}

/// Computes normalized RMS audio energy level in `0.0..=1.0` for PCM16LE samples.
pub fn compute_pcm16_rms_level(samples: &[i16]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    let mut sum_sq = 0.0f64;
    for &s in samples {
        let norm = (s as f64) / 32768.0;
        sum_sq += norm * norm;
    }
    let rms = (sum_sq / (samples.len() as f64)).sqrt();
    (rms as f32).clamp(0.0, 1.0)
}

/// Generates a deterministic PCM16LE sine-wave test frame (useful for loopback tests and
/// `/api/stream/mic/push-test`).
pub fn generate_test_sine_pcm16le(
    sample_rate: u32,
    duration_ms: u32,
    freq_hz: f32,
    amplitude: f32,
) -> Vec<u8> {
    let sr = clamp_sample_rate(sample_rate);
    let count = ((sr as u64 * duration_ms.max(1) as u64) / 1000).max(1) as usize;
    let amp = amplitude.clamp(0.0, 1.0);
    let mut samples = Vec::with_capacity(count);
    for i in 0..count {
        let t = (i as f32) / (sr as f32);
        let v = (2.0 * std::f32::consts::PI * freq_hz * t).sin() * amp * 32767.0;
        samples.push(v.round().clamp(i16::MIN as f32, i16::MAX as f32) as i16);
    }
    encode_pcm16le(&samples)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MicReceiverStatus {
    pub active: bool,
    pub sample_rate: u32,
    pub channels: u16,
    pub packets_rx: u64,
    pub bytes_rx: u64,
    pub level: f32,
    pub last_seq: u64,
    pub buffered_samples: usize,
    pub max_buffer_samples: usize,
    pub sink_name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MicPushResult {
    pub packets_rx: u64,
    pub bytes_rx: u64,
    pub level: f32,
    pub buffered_samples: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MicSenderStatus {
    pub active: bool,
    pub host_id: String,
    pub level: f32,
    pub packets_tx: u64,
    pub sink_name: String,
    pub sample_rate: u32,
    pub channels: u16,
    pub error: String,
}

#[derive(Debug, Clone)]
pub struct RemoteMicTarget {
    pub host_id: String,
    pub peer_ip: String,
    pub peer_port: u16,
    pub peer_token: String,
    pub client_token: String,
    pub sample_rate: u32,
    pub channels: u16,
}

// =============================================================================
// Platform FFI & Real Hardware Microphone Capture (macOS / Windows / Linux)
// =============================================================================

#[cfg(target_os = "macos")]
#[cfg_attr(test, allow(dead_code))]
mod macos_mic_ffi {
    use std::ffi::{c_char, c_void};

    extern "C" {
        pub fn nd_macos_mic_permission_status() -> i32;
        pub fn nd_macos_mic_start(
            sample_rate: u32,
            channels: u16,
            out_error: *mut i32,
        ) -> *mut c_void;
        pub fn nd_macos_mic_read(
            handle: *mut c_void,
            out_buf: *mut u8,
            max_bytes: usize,
            timeout_ms: u32,
        ) -> i32;
        pub fn nd_macos_mic_stop(handle: *mut c_void);

        pub fn nd_macos_virtual_out_open(
            sample_rate: u32,
            channels: u16,
            preferred_name: *const c_char,
            out_name_buf: *mut c_char,
            out_name_len: usize,
        ) -> *mut c_void;
        pub fn nd_macos_default_speaker_open(
            sample_rate: u32,
            channels: u16,
        ) -> *mut c_void;
        pub fn nd_macos_virtual_out_write(
            handle: *mut c_void,
            data: *const u8,
            len: usize,
        ) -> bool;
        pub fn nd_macos_virtual_out_close(handle: *mut c_void);
    }

    pub fn error_message(code: i32) -> String {
        match code {
            -1 => "未授予 macOS 麦克风权限，请在「系统设置 → 隐私与安全性 → 麦克风」中允许 NodeDeck 访问麦克风。/ macOS microphone permission denied. Enable NodeDeck in System Settings -> Privacy & Security -> Microphone.".to_string(),
            -2 => "macOS 麦克风访问受系统策略限制。/ macOS microphone access is restricted by system policy.".to_string(),
            -3 => "无法打开 macOS 音频输入设备（请确认已连接可用麦克风）。/ Failed to open macOS audio input device (AudioQueueNewInput).".to_string(),
            -4 => "无法启动 macOS 麦克风采集（AudioQueueStart 失败）。/ Failed to start macOS microphone capture (AudioQueueStart).".to_string(),
            _ => format!("macOS 麦克风初始化失败（错误码 {code}）。/ Failed to initialize macOS microphone capture (error {code})."),
        }
    }
}

/// Returns the current macOS microphone TCC permission status:
/// `1` = authorized, `0` = not determined, `-1` = denied, `-2` = restricted.
#[cfg(target_os = "macos")]
pub fn macos_mic_permission_status() -> i32 {
    unsafe { macos_mic_ffi::nd_macos_mic_permission_status() }
}

#[cfg(target_os = "windows")]
#[cfg_attr(test, allow(dead_code))]
mod winmm_ffi {
    use anyhow::{bail, Result};
    use std::ffi::c_void;
    use std::mem::{size_of, zeroed};
    use std::ptr::null_mut;
    use windows_sys::Win32::Foundation::{FreeLibrary, HMODULE};
    use windows_sys::Win32::System::LibraryLoader::{GetProcAddress, LoadLibraryA};

    pub const WAVE_MAPPER: u32 = 0xFFFF_FFFF;
    pub const WAVE_FORMAT_PCM: u16 = 1;
    pub const CALLBACK_NULL: u32 = 0;
    pub const WHDR_DONE: u32 = 0x0000_0001;
    pub const WHDR_PREPARED: u32 = 0x0000_0002;
    pub const MMSYSERR_NOERROR: u32 = 0;

    pub type HWAVEIN = *mut c_void;
    pub type HWAVEOUT = *mut c_void;

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub struct WaveFormatEx {
        pub w_format_tag: u16,
        pub n_channels: u16,
        pub n_samples_per_sec: u32,
        pub n_avg_bytes_per_sec: u32,
        pub n_block_align: u16,
        pub w_bits_per_sample: u16,
        pub cb_size: u16,
    }

    #[repr(C)]
    pub struct WaveHdr {
        pub lp_data: *mut u8,
        pub dw_buffer_length: u32,
        pub dw_bytes_recorded: u32,
        pub dw_user: usize,
        pub dw_flags: u32,
        pub dw_loops: u32,
        pub lp_next: *mut WaveHdr,
        pub reserved: usize,
    }

    #[repr(C)]
    pub struct WaveOutCapsW {
        pub w_mid: u16,
        pub w_pid: u16,
        pub v_driver_version: u32,
        pub sz_pname: [u16; 32],
        pub dw_formats: u32,
        pub w_channels: u16,
        pub w_reserved1: u16,
        pub dw_support: u32,
    }

    pub type WaveInOpenFn = unsafe extern "system" fn(
        *mut HWAVEIN,
        u32,
        *const WaveFormatEx,
        usize,
        usize,
        u32,
    ) -> u32;
    pub type WaveInHeaderFn = unsafe extern "system" fn(HWAVEIN, *mut WaveHdr, u32) -> u32;
    pub type WaveInSimpleFn = unsafe extern "system" fn(HWAVEIN) -> u32;

    pub type WaveOutGetNumDevsFn = unsafe extern "system" fn() -> u32;
    pub type WaveOutGetDevCapsWFn = unsafe extern "system" fn(usize, *mut WaveOutCapsW, u32) -> u32;
    pub type WaveOutOpenFn = unsafe extern "system" fn(
        *mut HWAVEOUT,
        u32,
        *const WaveFormatEx,
        usize,
        usize,
        u32,
    ) -> u32;
    pub type WaveOutHeaderFn = unsafe extern "system" fn(HWAVEOUT, *mut WaveHdr, u32) -> u32;
    pub type WaveOutSimpleFn = unsafe extern "system" fn(HWAVEOUT) -> u32;

    unsafe fn load_sym<T>(hmod: HMODULE, name: &[u8]) -> Result<T> {
        let p = GetProcAddress(hmod, name.as_ptr());
        match p {
            Some(f) => Ok(std::mem::transmute_copy(&f)),
            None => bail!(
                "Failed to resolve winmm.dll symbol {}",
                String::from_utf8_lossy(name)
            ),
        }
    }

    pub struct WinmmCapture {
        hmod: HMODULE,
        hwi: HWAVEIN,
        wave_in_unprepare_header: WaveInHeaderFn,
        wave_in_add_buffer: WaveInHeaderFn,
        wave_in_reset: WaveInSimpleFn,
        wave_in_close: WaveInSimpleFn,
        buffers: Vec<Box<[u8]>>,
        headers: Vec<Box<WaveHdr>>,
        next_idx: usize,
    }

    unsafe impl Send for WinmmCapture {}

    impl WinmmCapture {
        pub fn open(sample_rate: u32, channels: u16, frame_bytes: usize) -> Result<Self> {
            unsafe {
                let hmod = LoadLibraryA(b"winmm.dll\0".as_ptr());
                if hmod.is_null() {
                    bail!("无法加载 Windows winmm.dll 音频库。/ Failed to load winmm.dll.");
                }

                let init_res: Result<Self> = (|| {
                    let wave_in_open: WaveInOpenFn = load_sym(hmod, b"waveInOpen\0")?;
                    let wave_in_prepare_header: WaveInHeaderFn =
                        load_sym(hmod, b"waveInPrepareHeader\0")?;
                    let wave_in_unprepare_header: WaveInHeaderFn =
                        load_sym(hmod, b"waveInUnprepareHeader\0")?;
                    let wave_in_add_buffer: WaveInHeaderFn =
                        load_sym(hmod, b"waveInAddBuffer\0")?;
                    let wave_in_start: WaveInSimpleFn = load_sym(hmod, b"waveInStart\0")?;
                    let wave_in_reset: WaveInSimpleFn = load_sym(hmod, b"waveInReset\0")?;
                    let wave_in_close: WaveInSimpleFn = load_sym(hmod, b"waveInClose\0")?;

                    let block_align = channels * 2;
                    let wfx = WaveFormatEx {
                        w_format_tag: WAVE_FORMAT_PCM,
                        n_channels: channels,
                        n_samples_per_sec: sample_rate,
                        n_avg_bytes_per_sec: sample_rate * (block_align as u32),
                        n_block_align: block_align,
                        w_bits_per_sample: 16,
                        cb_size: 0,
                    };

                    let mut hwi: HWAVEIN = null_mut();
                    let rc = wave_in_open(&mut hwi, WAVE_MAPPER, &wfx, 0, 0, CALLBACK_NULL);
                    if rc != MMSYSERR_NOERROR || hwi.is_null() {
                        bail!(
                            "无法打开 Windows 麦克风输入设备（waveInOpen 错误码 {rc}，请检查麦克风连接及系统隐私权限）。/ Failed to open Windows microphone via waveInOpen (code {rc})."
                        );
                    }

                    let num_bufs = 4usize;
                    let mut buffers: Vec<Box<[u8]>> = Vec::with_capacity(num_bufs);
                    let mut headers: Vec<Box<WaveHdr>> = Vec::with_capacity(num_bufs);

                    for _ in 0..num_bufs {
                        let mut buf = vec![0u8; frame_bytes].into_boxed_slice();
                        let mut hdr = Box::new(WaveHdr {
                            lp_data: buf.as_mut_ptr(),
                            dw_buffer_length: frame_bytes as u32,
                            dw_bytes_recorded: 0,
                            dw_user: 0,
                            dw_flags: 0,
                            dw_loops: 0,
                            lp_next: null_mut(),
                            reserved: 0,
                        });
                        let prc = wave_in_prepare_header(
                            hwi,
                            &mut *hdr as *mut WaveHdr,
                            size_of::<WaveHdr>() as u32,
                        );
                        if prc != MMSYSERR_NOERROR {
                            wave_in_reset(hwi);
                            for h in &mut headers {
                                let _ = wave_in_unprepare_header(
                                    hwi,
                                    &mut **h as *mut WaveHdr,
                                    size_of::<WaveHdr>() as u32,
                                );
                            }
                            let _ = wave_in_close(hwi);
                            bail!("waveInPrepareHeader failed (code {prc})");
                        }
                        let arc = wave_in_add_buffer(
                            hwi,
                            &mut *hdr as *mut WaveHdr,
                            size_of::<WaveHdr>() as u32,
                        );
                        if arc != MMSYSERR_NOERROR {
                            wave_in_reset(hwi);
                            let _ = wave_in_unprepare_header(
                                hwi,
                                &mut *hdr as *mut WaveHdr,
                                size_of::<WaveHdr>() as u32,
                            );
                            for h in &mut headers {
                                let _ = wave_in_unprepare_header(
                                    hwi,
                                    &mut **h as *mut WaveHdr,
                                    size_of::<WaveHdr>() as u32,
                                );
                            }
                            let _ = wave_in_close(hwi);
                            bail!("waveInAddBuffer failed (code {arc})");
                        }
                        buffers.push(buf);
                        headers.push(hdr);
                    }

                    let src = wave_in_start(hwi);
                    if src != MMSYSERR_NOERROR {
                        wave_in_reset(hwi);
                        for h in &mut headers {
                            let _ = wave_in_unprepare_header(
                                hwi,
                                &mut **h as *mut WaveHdr,
                                size_of::<WaveHdr>() as u32,
                            );
                        }
                        let _ = wave_in_close(hwi);
                        bail!("waveInStart failed (code {src})");
                    }

                    Ok(Self {
                        hmod,
                        hwi,
                        wave_in_unprepare_header,
                        wave_in_add_buffer,
                        wave_in_reset,
                        wave_in_close,
                        buffers,
                        headers,
                        next_idx: 0,
                    })
                })();

                if init_res.is_err() {
                    FreeLibrary(hmod);
                }
                init_res
            }
        }

        pub fn read_frame(&mut self, out: &mut [u8], timeout_ms: u32) -> Result<usize> {
            let deadline = std::time::Instant::now() + std::time::Duration::from_millis(timeout_ms as u64);
            let idx = self.next_idx;
            loop {
                let flags = unsafe { std::ptr::read_volatile(&self.headers[idx].dw_flags) };
                if (flags & WHDR_DONE) != 0 {
                    let recorded = unsafe {
                        std::ptr::read_volatile(&self.headers[idx].dw_bytes_recorded) as usize
                    };
                    let n = recorded.min(self.buffers[idx].len()).min(out.len()) & !1usize;
                    if n > 0 {
                        out[..n].copy_from_slice(&self.buffers[idx][..n]);
                    }
                    self.headers[idx].dw_bytes_recorded = 0;
                    self.headers[idx].dw_flags &= !WHDR_DONE;
                    let arc = unsafe {
                        (self.wave_in_add_buffer)(
                            self.hwi,
                            &mut *self.headers[idx] as *mut WaveHdr,
                            size_of::<WaveHdr>() as u32,
                        )
                    };
                    if arc != MMSYSERR_NOERROR {
                        bail!("Windows microphone buffer re-queue failed (code {arc})");
                    }
                    self.next_idx = (idx + 1) % self.headers.len();
                    return Ok(n);
                }
                if std::time::Instant::now() >= deadline {
                    return Ok(0);
                }
                std::thread::sleep(std::time::Duration::from_millis(4));
            }
        }
    }

    impl Drop for WinmmCapture {
        fn drop(&mut self) {
            unsafe {
                let _ = (self.wave_in_reset)(self.hwi);
                for hdr in &mut self.headers {
                    let _ = (self.wave_in_unprepare_header)(
                        self.hwi,
                        &mut **hdr as *mut WaveHdr,
                        size_of::<WaveHdr>() as u32,
                    );
                }
                let _ = (self.wave_in_close)(self.hwi);
                self.headers.clear();
                self.buffers.clear();
                FreeLibrary(self.hmod);
            }
        }
    }

    /// Optional non-blocking Windows virtual audio output device (e.g. VB-Cable).
    pub struct WinmmVirtualOut {
        pub device_name: String,
        hmod: HMODULE,
        hwo: HWAVEOUT,
        wave_out_prepare_header: WaveOutHeaderFn,
        wave_out_unprepare_header: WaveOutHeaderFn,
        wave_out_write: WaveOutHeaderFn,
        wave_out_reset: WaveOutSimpleFn,
        wave_out_close: WaveOutSimpleFn,
        slots: Vec<(Box<[u8]>, Box<WaveHdr>)>,
    }

    unsafe impl Send for WinmmVirtualOut {}

    impl WinmmVirtualOut {
        pub fn try_open_default(sample_rate: u32, channels: u16) -> Option<Self> {
            unsafe {
                let hmod = LoadLibraryA(b"winmm.dll\0".as_ptr());
                if hmod.is_null() {
                    return None;
                }
                let init_res: Option<Self> = (|| {
                    let wave_out_open: WaveOutOpenFn = load_sym(hmod, b"waveOutOpen\0").ok()?;
                    let wave_out_prepare_header: WaveOutHeaderFn =
                        load_sym(hmod, b"waveOutPrepareHeader\0").ok()?;
                    let wave_out_unprepare_header: WaveOutHeaderFn =
                        load_sym(hmod, b"waveOutUnprepareHeader\0").ok()?;
                    let wave_out_write: WaveOutHeaderFn =
                        load_sym(hmod, b"waveOutWrite\0").ok()?;
                    let wave_out_reset: WaveOutSimpleFn =
                        load_sym(hmod, b"waveOutReset\0").ok()?;
                    let wave_out_close: WaveOutSimpleFn =
                        load_sym(hmod, b"waveOutClose\0").ok()?;

                    let block_align = channels * 2;
                    let wfx = WaveFormatEx {
                        w_format_tag: WAVE_FORMAT_PCM,
                        n_channels: channels,
                        n_samples_per_sec: sample_rate,
                        n_avg_bytes_per_sec: sample_rate * (block_align as u32),
                        n_block_align: block_align,
                        w_bits_per_sample: 16,
                        cb_size: 0,
                    };
                    let mut hwo: HWAVEOUT = null_mut();
                    const WAVE_MAPPER: u32 = u32::MAX;
                    let rc = wave_out_open(&mut hwo, WAVE_MAPPER, &wfx, 0, 0, CALLBACK_NULL);
                    if rc != MMSYSERR_NOERROR || hwo.is_null() {
                        return None;
                    }
                    let mut slots = Vec::with_capacity(8);
                    for _ in 0..8 {
                        let buf = vec![0u8; 16384].into_boxed_slice();
                        let hdr = Box::new(WaveHdr {
                            lp_data: null_mut(),
                            dw_buffer_length: 0,
                            dw_bytes_recorded: 0,
                            dw_user: 0,
                            dw_flags: 0,
                            dw_loops: 0,
                            lp_next: null_mut(),
                            reserved: 0,
                        });
                        slots.push((buf, hdr));
                    }
                    Some(Self {
                        device_name: "default".to_string(),
                        hmod,
                        hwo,
                        wave_out_prepare_header,
                        wave_out_unprepare_header,
                        wave_out_write,
                        wave_out_reset,
                        wave_out_close,
                        slots,
                    })
                })();
                if init_res.is_none() {
                    FreeLibrary(hmod);
                }
                init_res
            }
        }

        pub fn try_open(sample_rate: u32, channels: u16) -> Option<Self> {
            let preferred = std::env::var("NODEDECK_MIC_SINK")
                .ok()
                .map(|s| s.trim().to_ascii_lowercase())
                .filter(|s| !s.is_empty());

            unsafe {
                let hmod = LoadLibraryA(b"winmm.dll\0".as_ptr());
                if hmod.is_null() {
                    return None;
                }

                let init_res: Option<Self> = (|| {
                    let get_num_devs: WaveOutGetNumDevsFn =
                        load_sym(hmod, b"waveOutGetNumDevs\0").ok()?;
                    let get_dev_caps: WaveOutGetDevCapsWFn =
                        load_sym(hmod, b"waveOutGetDevCapsW\0").ok()?;
                    let wave_out_open: WaveOutOpenFn = load_sym(hmod, b"waveOutOpen\0").ok()?;
                    let wave_out_prepare_header: WaveOutHeaderFn =
                        load_sym(hmod, b"waveOutPrepareHeader\0").ok()?;
                    let wave_out_unprepare_header: WaveOutHeaderFn =
                        load_sym(hmod, b"waveOutUnprepareHeader\0").ok()?;
                    let wave_out_write: WaveOutHeaderFn =
                        load_sym(hmod, b"waveOutWrite\0").ok()?;
                    let wave_out_reset: WaveOutSimpleFn =
                        load_sym(hmod, b"waveOutReset\0").ok()?;
                    let wave_out_close: WaveOutSimpleFn =
                        load_sym(hmod, b"waveOutClose\0").ok()?;

                    let num = get_num_devs();
                    let mut matched: Option<(u32, String)> = None;
                    for id in 0..num {
                        let mut caps: WaveOutCapsW = zeroed();
                        if get_dev_caps(id as usize, &mut caps, size_of::<WaveOutCapsW>() as u32)
                            != MMSYSERR_NOERROR
                        {
                            continue;
                        }
                        let end = caps
                            .sz_pname
                            .iter()
                            .position(|&c| c == 0)
                            .unwrap_or(caps.sz_pname.len());
                        let name = String::from_utf16_lossy(&caps.sz_pname[..end]).trim().to_string();
                        let low = name.to_ascii_lowercase();
                        let is_match = if let Some(ref pref) = preferred {
                            low == *pref || low.contains(pref)
                        } else {
                            low.contains("cable input")
                                || low.contains("vb-audio")
                                || low.contains("vbcable")
                                || low.contains("virtual audio")
                                || low.contains("nodedeck")
                        };
                        if is_match {
                            matched = Some((id, name));
                            break;
                        }
                    }

                    let (dev_id, device_name) = matched?;
                    let block_align = channels * 2;
                    let wfx = WaveFormatEx {
                        w_format_tag: WAVE_FORMAT_PCM,
                        n_channels: channels,
                        n_samples_per_sec: sample_rate,
                        n_avg_bytes_per_sec: sample_rate * (block_align as u32),
                        n_block_align: block_align,
                        w_bits_per_sample: 16,
                        cb_size: 0,
                    };
                    let mut hwo: HWAVEOUT = null_mut();
                    let rc = wave_out_open(&mut hwo, dev_id, &wfx, 0, 0, CALLBACK_NULL);
                    if rc != MMSYSERR_NOERROR || hwo.is_null() {
                        return None;
                    }

                    let mut slots = Vec::with_capacity(8);
                    for _ in 0..8 {
                        let buf = vec![0u8; 16384].into_boxed_slice();
                        let hdr = Box::new(WaveHdr {
                            lp_data: null_mut(),
                            dw_buffer_length: 0,
                            dw_bytes_recorded: 0,
                            dw_user: 0,
                            dw_flags: 0,
                            dw_loops: 0,
                            lp_next: null_mut(),
                            reserved: 0,
                        });
                        slots.push((buf, hdr));
                    }

                    Some(Self {
                        device_name,
                        hmod,
                        hwo,
                        wave_out_prepare_header,
                        wave_out_unprepare_header,
                        wave_out_write,
                        wave_out_reset,
                        wave_out_close,
                        slots,
                    })
                })();

                if init_res.is_none() {
                    FreeLibrary(hmod);
                }
                init_res
            }
        }

        pub fn write_pcm(&mut self, raw_bytes: &[u8]) -> bool {
            if raw_bytes.is_empty() {
                return true;
            }
            for chunk in raw_bytes.chunks(16384) {
                let mut free_idx: Option<usize> = None;
                for (i, (_, hdr)) in self.slots.iter_mut().enumerate() {
                    let flags = unsafe { std::ptr::read_volatile(&hdr.dw_flags) };
                    if (flags & WHDR_PREPARED) == 0 {
                        free_idx = Some(i);
                        break;
                    }
                    if (flags & WHDR_DONE) != 0 {
                        let _ = unsafe {
                            (self.wave_out_unprepare_header)(
                                self.hwo,
                                &mut **hdr as *mut WaveHdr,
                                size_of::<WaveHdr>() as u32,
                            )
                        };
                        hdr.dw_flags = 0;
                        free_idx = Some(i);
                        break;
                    }
                }
                let Some(idx) = free_idx else {
                    // Non-blocking: drop frame cleanly if device queue is full.
                    return true;
                };
                let (buf, hdr) = &mut self.slots[idx];
                buf[..chunk.len()].copy_from_slice(chunk);
                hdr.lp_data = buf.as_mut_ptr();
                hdr.dw_buffer_length = chunk.len() as u32;
                hdr.dw_flags = 0;
                unsafe {
                    if (self.wave_out_prepare_header)(
                        self.hwo,
                        &mut **hdr as *mut WaveHdr,
                        size_of::<WaveHdr>() as u32,
                    ) != MMSYSERR_NOERROR
                    {
                        return false;
                    }
                    if (self.wave_out_write)(
                        self.hwo,
                        &mut **hdr as *mut WaveHdr,
                        size_of::<WaveHdr>() as u32,
                    ) != MMSYSERR_NOERROR
                    {
                        let _ = (self.wave_out_unprepare_header)(
                            self.hwo,
                            &mut **hdr as *mut WaveHdr,
                            size_of::<WaveHdr>() as u32,
                        );
                        return false;
                    }
                }
            }
            true
        }
    }

    impl Drop for WinmmVirtualOut {
        fn drop(&mut self) {
            unsafe {
                let _ = (self.wave_out_reset)(self.hwo);
                for (_, hdr) in &mut self.slots {
                    if (hdr.dw_flags & WHDR_PREPARED) != 0 {
                        let _ = (self.wave_out_unprepare_header)(
                            self.hwo,
                            &mut **hdr as *mut WaveHdr,
                            size_of::<WaveHdr>() as u32,
                        );
                    }
                }
                let _ = (self.wave_out_close)(self.hwo);
                self.slots.clear();
                FreeLibrary(self.hmod);
            }
        }
    }
}

#[cfg(not(test))]
struct HardwareMicCapture {
    #[cfg(target_os = "macos")]
    handle: *mut std::ffi::c_void,
    #[cfg(target_os = "windows")]
    winmm: winmm_ffi::WinmmCapture,
    #[cfg(target_os = "linux")]
    child: std::process::Child,
    #[cfg(target_os = "linux")]
    stdout: std::process::ChildStdout,
}

#[cfg(not(test))]
unsafe impl Send for HardwareMicCapture {}

#[cfg(not(test))]
impl HardwareMicCapture {
    fn open(sample_rate: u32, channels: u16, frame_bytes: usize) -> Result<Self> {
        #[cfg(target_os = "macos")]
        {
            let _ = frame_bytes;
            let mut err_code: i32 = 0;
            let handle =
                unsafe { macos_mic_ffi::nd_macos_mic_start(sample_rate, channels, &mut err_code) };
            if handle.is_null() {
                bail!("{}", macos_mic_ffi::error_message(err_code));
            }
            Ok(Self { handle })
        }
        #[cfg(target_os = "windows")]
        {
            let winmm = winmm_ffi::WinmmCapture::open(sample_rate, channels, frame_bytes)?;
            Ok(Self { winmm })
        }
        #[cfg(target_os = "linux")]
        {
            let _ = frame_bytes;
            use std::process::{Command, Stdio};
            let rate_arg = format!("--rate={sample_rate}");
            let ch_arg = format!("--channels={channels}");
            let mut child = Command::new("parec")
                .args(["--raw", "--format=s16le", &rate_arg, &ch_arg])
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .spawn()
                .or_else(|_| {
                    Command::new("pw-record")
                        .args([
                            "--raw",
                            "--format",
                            "s16",
                            "--rate",
                            &sample_rate.to_string(),
                            "--channels",
                            &channels.to_string(),
                            "-",
                        ])
                        .stdin(Stdio::null())
                        .stdout(Stdio::piped())
                        .stderr(Stdio::null())
                        .spawn()
                })
                .map_err(|_| {
                    anyhow::anyhow!(
                        "未找到 Linux 麦克风采集工具（需要 PulseAudio `parec` 或 PipeWire `pw-record`）。/ No Linux microphone capture binary found (install pulseaudio-utils `parec` or pipewire `pw-record`)."
                    )
                })?;

            let stdout = child.stdout.take().ok_or_else(|| {
                let _ = child.kill();
                let _ = child.wait();
                anyhow::anyhow!("Failed to open Linux microphone capture stdout pipe")
            })?;
            Ok(Self { child, stdout })
        }
        #[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
        {
            let _ = (sample_rate, channels, frame_bytes);
            bail!("Hardware microphone capture is not supported on this platform")
        }
    }

    #[cfg(target_os = "linux")]
    fn child_pid(&self) -> u32 {
        self.child.id()
    }

    fn read_frame(&mut self, buf: &mut [u8], timeout_ms: u32) -> Result<usize> {
        #[cfg(target_os = "macos")]
        {
            let rc = unsafe {
                macos_mic_ffi::nd_macos_mic_read(
                    self.handle,
                    buf.as_mut_ptr(),
                    buf.len(),
                    timeout_ms,
                )
            };
            if rc < 0 {
                bail!("macOS microphone capture stream ended");
            }
            Ok(rc as usize)
        }
        #[cfg(target_os = "windows")]
        {
            self.winmm.read_frame(buf, timeout_ms)
        }
        #[cfg(target_os = "linux")]
        {
            let _ = timeout_ms;
            use std::io::Read;
            self.stdout
                .read_exact(buf)
                .map_err(|e| anyhow::anyhow!("Linux microphone capture stream closed: {e}"))?;
            Ok(buf.len())
        }
        #[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
        {
            let _ = (buf, timeout_ms);
            bail!("Hardware microphone capture is not supported on this platform")
        }
    }
}

#[cfg(not(test))]
impl Drop for HardwareMicCapture {
    fn drop(&mut self) {
        #[cfg(target_os = "macos")]
        {
            if !self.handle.is_null() {
                unsafe { macos_mic_ffi::nd_macos_mic_stop(self.handle) };
                self.handle = std::ptr::null_mut();
            }
        }
        #[cfg(target_os = "linux")]
        {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}

// =============================================================================
// Optional Desktop Virtual-Mic Sink (cleanly non-fatal; falls back to "buffer")
// =============================================================================

#[cfg(test)]
#[derive(Default)]
struct TestSinkRecorder {
    written: Vec<u8>,
    closed: bool,
    fail_writes: bool,
}

struct VirtualMicSink {
    name: String,
    #[cfg(target_os = "linux")]
    child: Option<std::process::Child>,
    #[cfg(target_os = "linux")]
    created_module_id: Option<String>,
    #[cfg(target_os = "macos")]
    macos_out: *mut std::ffi::c_void,
    #[cfg(target_os = "windows")]
    winmm_out: Option<winmm_ffi::WinmmVirtualOut>,
    #[cfg(test)]
    test_recorder: Option<Arc<Mutex<TestSinkRecorder>>>,
}

unsafe impl Send for VirtualMicSink {}

impl VirtualMicSink {
    /// Attempts to open an OS virtual-mic sink:
    /// - **Linux**: reuses `NODEDECK_MIC_SINK` or existing `nodedeck_virtual_mic` / `nodedeck_mic`,
    ///   or creates `nodedeck_virtual_mic` via `pactl load-module module-null-sink`, then spawns a
    ///   persistent `pacat --playback --device=...` process.
    /// - **macOS**: opens an installed virtual audio output device (e.g. BlackHole / VB-Cable)
    ///   via CoreAudio/AudioQueue if present.
    /// - **Windows**: opens an installed virtual audio output device (e.g. VB-Cable) via `winmm.dll`
    ///   if present.
    /// Returns `None` cleanly (with no error) when no virtual mic driver is available, in which
    /// case the receiver reports `sink_name: "buffer"`.
    fn try_open(sample_rate: u32, channels: u16) -> Option<Self> {
        if cfg!(test) {
            return None;
        }
        #[cfg(target_os = "linux")]
        {
            use std::process::{Command, Stdio};
            let explicit = std::env::var("NODEDECK_MIC_SINK")
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());

            let mut created_module_id: Option<String> = None;
            let device = explicit
                .or_else(|| {
                    let out = Command::new("pactl")
                        .args(["list", "short", "sinks"])
                        .stdin(Stdio::null())
                        .stderr(Stdio::null())
                        .output()
                        .ok()?;
                    if !out.status.success() {
                        return None;
                    }
                    let text = String::from_utf8_lossy(&out.stdout);
                    for line in text.lines() {
                        let name = line.split_whitespace().nth(1)?;
                        if name.eq_ignore_ascii_case("nodedeck_mic")
                            || name.to_ascii_lowercase().contains("nodedeck_virtual_mic")
                        {
                            return Some(name.to_string());
                        }
                    }
                    None
                })
                .or_else(|| {
                    // Create a dedicated PulseAudio/PipeWire null sink (`nodedeck_virtual_mic`)
                    // whose `.monitor` source acts as a virtual microphone for remote Linux apps.
                    let out = Command::new("pactl")
                        .args([
                            "load-module",
                            "module-null-sink",
                            "sink_name=nodedeck_virtual_mic",
                            "sink_properties=device.description=NodeDeck_Virtual_Mic",
                        ])
                        .stdin(Stdio::null())
                        .stderr(Stdio::null())
                        .output()
                        .ok()?;
                    if !out.status.success() {
                        return None;
                    }
                    let mod_id = String::from_utf8_lossy(&out.stdout).trim().to_string();
                    if !mod_id.is_empty() {
                        created_module_id = Some(mod_id);
                    }
                    Some("nodedeck_virtual_mic".to_string())
                })?;

            let child = match Command::new("pacat")
                .args([
                    "--playback",
                    &format!("--device={device}"),
                    "--raw",
                    "--format=s16le",
                    &format!("--rate={sample_rate}"),
                    &format!("--channels={channels}"),
                ])
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
            {
                Ok(c) => c,
                Err(_) => {
                    if let Some(mod_id) = created_module_id.take() {
                        let _ = Command::new("pactl")
                            .args(["unload-module", &mod_id])
                            .stdin(Stdio::null())
                            .stdout(Stdio::null())
                            .stderr(Stdio::null())
                            .status();
                    }
                    return None;
                }
            };
            Some(Self {
                name: device,
                child: Some(child),
                created_module_id,
                #[cfg(test)]
                test_recorder: None,
            })
        }
        #[cfg(target_os = "macos")]
        {
            use std::ffi::{c_char, CStr, CString};
            let pref = std::env::var("NODEDECK_MIC_SINK")
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .and_then(|s| CString::new(s).ok());
            let pref_ptr = pref.as_ref().map(|c| c.as_ptr()).unwrap_or(std::ptr::null());
            let mut name_buf = [0u8; 256];
            let handle = unsafe {
                macos_mic_ffi::nd_macos_virtual_out_open(
                    sample_rate,
                    channels,
                    pref_ptr,
                    name_buf.as_mut_ptr() as *mut c_char,
                    name_buf.len(),
                )
            };
            if handle.is_null() {
                return None;
            }
            let name = unsafe { CStr::from_ptr(name_buf.as_ptr() as *const c_char) }
                .to_string_lossy()
                .trim()
                .to_string();
            let sink_name = if name.is_empty() {
                "virtual_audio".to_string()
            } else {
                name
            };
            Some(Self {
                name: sink_name,
                macos_out: handle,
                #[cfg(test)]
                test_recorder: None,
            })
        }
        #[cfg(target_os = "windows")]
        {
            let winmm_out = winmm_ffi::WinmmVirtualOut::try_open(sample_rate, channels)?;
            let name = winmm_out.device_name.clone();
            Some(Self {
                name,
                winmm_out: Some(winmm_out),
                #[cfg(test)]
                test_recorder: None,
            })
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "windows")))]
        {
            let _ = (sample_rate, channels);
            None
        }
    }

    #[cfg(test)]
    fn new_test_sink(name: &str, recorder: Arc<Mutex<TestSinkRecorder>>) -> Self {
        Self {
            name: name.to_string(),
            #[cfg(target_os = "linux")]
            child: None,
            #[cfg(target_os = "linux")]
            created_module_id: None,
            #[cfg(target_os = "macos")]
            macos_out: std::ptr::null_mut(),
            #[cfg(target_os = "windows")]
            winmm_out: None,
            test_recorder: Some(recorder),
        }
    }

    fn write_pcm(&mut self, raw_bytes: &[u8]) -> bool {
        #[cfg(test)]
        if let Some(ref rec) = self.test_recorder {
            let mut g = rec.lock().unwrap();
            if g.closed || g.fail_writes {
                return false;
            }
            g.written.extend_from_slice(raw_bytes);
            return true;
        }
        #[cfg(target_os = "linux")]
        {
            use std::io::Write;
            if let Some(ref mut child) = self.child {
                if let Some(ref mut stdin) = child.stdin {
                    return stdin.write_all(raw_bytes).and_then(|_| stdin.flush()).is_ok();
                }
            }
            false
        }
        #[cfg(target_os = "macos")]
        {
            if !self.macos_out.is_null() {
                return unsafe {
                    macos_mic_ffi::nd_macos_virtual_out_write(
                        self.macos_out,
                        raw_bytes.as_ptr(),
                        raw_bytes.len(),
                    )
                };
            }
            false
        }
        #[cfg(target_os = "windows")]
        {
            if let Some(ref mut out) = self.winmm_out {
                return out.write_pcm(raw_bytes);
            }
            false
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "windows")))]
        {
            let _ = raw_bytes;
            true
        }
    }

    fn close(&mut self) {
        #[cfg(test)]
        if let Some(ref rec) = self.test_recorder {
            rec.lock().unwrap().closed = true;
        }
        #[cfg(target_os = "linux")]
        {
            if let Some(mut child) = self.child.take() {
                drop(child.stdin.take());
                let _ = child.kill();
                let _ = child.wait();
            }
            if let Some(mod_id) = self.created_module_id.take() {
                use std::process::{Command, Stdio};
                let _ = Command::new("pactl")
                    .args(["unload-module", &mod_id])
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status();
            }
        }
        #[cfg(target_os = "macos")]
        {
            if !self.macos_out.is_null() {
                unsafe { macos_mic_ffi::nd_macos_virtual_out_close(self.macos_out) };
                self.macos_out = std::ptr::null_mut();
            }
        }
        #[cfg(target_os = "windows")]
        {
            let _ = self.winmm_out.take();
        }
    }
}

impl Drop for VirtualMicSink {
    fn drop(&mut self) {
        self.close();
    }
}

// =============================================================================
// Manager Implementation (Receiver + Sender)
// =============================================================================

struct ReceiverInner {
    active: bool,
    sample_rate: u32,
    channels: u16,
    packets_rx: u64,
    bytes_rx: u64,
    last_level: f32,
    last_seq: u64,
    sink_name: String,
    jitter_buf: VecDeque<i16>,
    max_buffer_samples: usize,
    sink: Option<VirtualMicSink>,
}

impl Default for ReceiverInner {
    fn default() -> Self {
        let max_buf = jitter_capacity_samples(DEFAULT_MIC_SAMPLE_RATE, DEFAULT_MIC_CHANNELS);
        Self {
            active: false,
            sample_rate: DEFAULT_MIC_SAMPLE_RATE,
            channels: DEFAULT_MIC_CHANNELS,
            packets_rx: 0,
            bytes_rx: 0,
            last_level: 0.0,
            last_seq: 0,
            sink_name: "buffer".to_string(),
            jitter_buf: VecDeque::with_capacity(max_buf),
            max_buffer_samples: max_buf,
            sink: None,
        }
    }
}

impl ReceiverInner {
    fn status(&self) -> MicReceiverStatus {
        MicReceiverStatus {
            active: self.active,
            sample_rate: self.sample_rate,
            channels: self.channels,
            packets_rx: self.packets_rx,
            bytes_rx: self.bytes_rx,
            level: self.last_level,
            last_seq: self.last_seq,
            buffered_samples: self.jitter_buf.len(),
            max_buffer_samples: self.max_buffer_samples,
            sink_name: self.sink_name.clone(),
        }
    }
}

struct SenderInner {
    active: bool,
    host_id: String,
    target: Option<RemoteMicTarget>,
    level: f32,
    packets_tx: u64,
    seq: u64,
    sink_name: String,
    sample_rate: u32,
    channels: u16,
    error: String,
    stop_flag: Arc<AtomicBool>,
    task_abort: Option<tokio::task::AbortHandle>,
    #[cfg(all(target_os = "linux", not(test)))]
    capture_pid: u32,
}

impl Default for SenderInner {
    fn default() -> Self {
        Self {
            active: false,
            host_id: String::new(),
            target: None,
            level: 0.0,
            packets_tx: 0,
            seq: 0,
            sink_name: String::new(),
            sample_rate: DEFAULT_MIC_SAMPLE_RATE,
            channels: DEFAULT_MIC_CHANNELS,
            error: String::new(),
            stop_flag: Arc::new(AtomicBool::new(true)),
            task_abort: None,
            #[cfg(all(target_os = "linux", not(test)))]
            capture_pid: 0,
        }
    }
}

impl SenderInner {
    fn status(&self) -> MicSenderStatus {
        MicSenderStatus {
            active: self.active,
            host_id: self.host_id.clone(),
            level: self.level,
            packets_tx: self.packets_tx,
            sink_name: self.sink_name.clone(),
            sample_rate: self.sample_rate,
            channels: self.channels,
            error: self.error.clone(),
        }
    }

    fn signal_capture_stop(&mut self) {
        self.stop_flag.store(true, Ordering::SeqCst);
        if let Some(abort) = self.task_abort.take() {
            abort.abort();
        }
        #[cfg(all(target_os = "linux", not(test)))]
        if self.capture_pid > 0 {
            unsafe {
                libc::kill(self.capture_pid as libc::pid_t, libc::SIGTERM);
            }
            self.capture_pid = 0;
        }
    }
}

pub struct RemoteMicManager {
    receiver: Mutex<ReceiverInner>,
    sender: Arc<Mutex<SenderInner>>,
}

impl Default for RemoteMicManager {
    fn default() -> Self {
        Self::new()
    }
}

impl RemoteMicManager {
    pub fn new() -> Self {
        Self {
            receiver: Mutex::new(ReceiverInner::default()),
            sender: Arc::new(Mutex::new(SenderInner::default())),
        }
    }

    // ---- Host Receiver Side (PeerFS :48025) ----

    pub fn set_receiver_state(
        &self,
        enabled: bool,
        sample_rate: u32,
        channels: u16,
    ) -> MicReceiverStatus {
        let mut rx = self.receiver.lock().unwrap();
        if enabled {
            if let Some(mut old_sink) = rx.sink.take() {
                old_sink.close();
            }
            let sr = clamp_sample_rate(sample_rate);
            let ch = clamp_channels(channels);
            let max_buf = jitter_capacity_samples(sr, ch);
            let sink = VirtualMicSink::try_open(sr, ch);
            let sink_name = sink
                .as_ref()
                .map(|s| s.name.clone())
                .unwrap_or_else(|| "buffer".to_string());
            rx.active = true;
            rx.sample_rate = sr;
            rx.channels = ch;
            rx.packets_rx = 0;
            rx.bytes_rx = 0;
            rx.last_level = 0.0;
            rx.last_seq = 0;
            rx.sink_name = sink_name;
            rx.max_buffer_samples = max_buf;
            rx.jitter_buf = VecDeque::with_capacity(max_buf);
            rx.sink = sink;
        } else {
            if let Some(mut old_sink) = rx.sink.take() {
                old_sink.close();
            }
            rx.active = false;
            rx.last_level = 0.0;
            rx.jitter_buf.clear();
            rx.sink_name = "buffer".to_string();
        }
        rx.status()
    }

    pub fn push_receiver_frame(
        &self,
        seq: u64,
        pcm_b64: &str,
        sample_rate: Option<u32>,
    ) -> Result<MicPushResult> {
        let trimmed = pcm_b64.trim();
        if trimmed.len() > MAX_PCM_B64_LEN {
            bail!("PCM frame exceeds maximum size");
        }
        let raw_bytes = base64::engine::general_purpose::STANDARD
            .decode(trimmed)
            .map_err(|e| anyhow::anyhow!("Invalid base64 PCM payload: {e}"))?;
        if raw_bytes.len() > MAX_PCM_FRAME_BYTES {
            bail!("Decoded PCM frame exceeds {} bytes", MAX_PCM_FRAME_BYTES);
        }
        let samples = decode_pcm16le(&raw_bytes)?;
        let level = compute_pcm16_rms_level(&samples);

        let mut rx = self.receiver.lock().unwrap();
        if !rx.active {
            bail!("Remote mic receiver is not active");
        }
        if let Some(sr) = sample_rate.filter(|&v| v > 0) {
            let clamped = clamp_sample_rate(sr);
            if clamped != rx.sample_rate {
                rx.sample_rate = clamped;
                rx.max_buffer_samples = jitter_capacity_samples(clamped, rx.channels);
            }
        }

        let max_buf = rx.max_buffer_samples;
        if samples.len() >= max_buf {
            rx.jitter_buf.clear();
            let start = samples.len() - max_buf;
            rx.jitter_buf.extend(&samples[start..]);
        } else {
            let overflow = (rx.jitter_buf.len() + samples.len()).saturating_sub(max_buf);
            for _ in 0..overflow {
                rx.jitter_buf.pop_front();
            }
            rx.jitter_buf.extend(samples.iter().copied());
        }

        rx.packets_rx = rx.packets_rx.saturating_add(1);
        rx.bytes_rx = rx.bytes_rx.saturating_add(raw_bytes.len() as u64);
        rx.last_level = level;
        rx.last_seq = seq;

        if let Some(ref mut sink) = rx.sink {
            if !sink.write_pcm(&raw_bytes) {
                sink.close();
                rx.sink = None;
                rx.sink_name = "buffer".to_string();
            }
        }

        Ok(MicPushResult {
            packets_rx: rx.packets_rx,
            bytes_rx: rx.bytes_rx,
            level,
            buffered_samples: rx.jitter_buf.len(),
        })
    }

    pub fn receiver_status(&self) -> MicReceiverStatus {
        self.receiver.lock().unwrap().status()
    }

    pub fn drain_receiver_samples(&self, max_samples: usize) -> Vec<i16> {
        let mut rx = self.receiver.lock().unwrap();
        let take = max_samples.min(rx.jitter_buf.len());
        rx.jitter_buf.drain(..take).collect()
    }

    // ---- Client Sender Side (Engine UI API) ----

    pub fn sender_status(&self) -> MicSenderStatus {
        self.sender.lock().unwrap().status()
    }

    pub fn active_sender_target(&self) -> Option<RemoteMicTarget> {
        let g = self.sender.lock().unwrap();
        if g.active {
            g.target.clone()
        } else {
            None
        }
    }

    pub async fn start_sender(&self, mut target: RemoteMicTarget) -> Result<MicSenderStatus> {
        target.sample_rate = clamp_sample_rate(target.sample_rate);
        target.channels = clamp_channels(target.channels);
        if target.peer_port == 0 {
            target.peer_port = crate::peer_fs::PEER_FILE_AGENT_PORT;
        }

        // Stop any existing sender session cleanly first.
        let _ = self.stop().await;

        let frame_bytes = capture_frame_bytes(
            target.sample_rate,
            target.channels,
            DEFAULT_CAPTURE_FRAME_MS,
        );

        #[cfg(not(test))]
        let mut capture = {
            let sr = target.sample_rate;
            let ch = target.channels;
            match tokio::task::spawn_blocking(move || HardwareMicCapture::open(sr, ch, frame_bytes))
                .await
            {
                Ok(Ok(cap)) => cap,
                Ok(Err(e)) => {
                    let msg = e.to_string();
                    let mut g = self.sender.lock().unwrap();
                    g.active = false;
                    g.level = 0.0;
                    g.error = msg;
                    return Err(e);
                }
                Err(e) => {
                    let err = anyhow::anyhow!("Hardware microphone init task failed: {e}");
                    let mut g = self.sender.lock().unwrap();
                    g.active = false;
                    g.level = 0.0;
                    g.error = err.to_string();
                    return Err(err);
                }
            }
        };

        let resp = match crate::peer_fs::peer_mic_set_state_on_port(
            &target.peer_ip,
            target.peer_port,
            &target.peer_token,
            &target.client_token,
            true,
            target.sample_rate,
            target.channels,
        )
        .await
        {
            Ok(v) => v,
            Err(e) => {
                #[cfg(not(test))]
                drop(capture);
                let mut g = self.sender.lock().unwrap();
                g.active = false;
                g.level = 0.0;
                g.error = e.to_string();
                return Err(e);
            }
        };

        let sink_name = resp["sink_name"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or("buffer")
            .to_string();

        let stop_flag = Arc::new(AtomicBool::new(false));
        let stop_bg = Arc::clone(&stop_flag);
        let sender_bg = Arc::clone(&self.sender);
        let target_bg = target.clone();

        #[cfg(all(target_os = "linux", not(test)))]
        let linux_cap_pid = capture.child_pid();

        // Mark sender active BEFORE spawning capture/uploader tasks so the uploader never
        // observes `g.active == false` on the first frame and exits prematurely.
        {
            let mut g = self.sender.lock().unwrap();
            g.active = true;
            g.host_id = target.host_id.clone();
            g.target = Some(target.clone());
            g.level = 0.0;
            g.packets_tx = 0;
            g.seq = 0;
            g.sink_name = sink_name;
            g.sample_rate = target.sample_rate;
            g.channels = target.channels;
            g.error.clear();
            g.stop_flag = Arc::clone(&stop_flag);
            g.task_abort = None;
            #[cfg(all(target_os = "linux", not(test)))]
            {
                g.capture_pid = linux_cap_pid;
            }
        }

        #[cfg(not(test))]
        let join_handle = {
            let (tx, mut rx) = tokio::sync::mpsc::channel::<Vec<u8>>(8);
            let stop_cap = Arc::clone(&stop_flag);
            let sender_cap = Arc::clone(&self.sender);

            // Dedicated real-time blocking hardware microphone reader thread.
            if let Err(e) = std::thread::Builder::new()
                .name("nd-mic-capture".to_string())
                .spawn(move || {
                    let mut frame_buf = vec![0u8; frame_bytes];
                    while !stop_cap.load(Ordering::SeqCst) {
                        match capture.read_frame(&mut frame_buf, 60) {
                            Ok(0) => continue,
                            Ok(n) => {
                                let aligned = n & !1usize;
                                if aligned == 0 {
                                    continue;
                                }
                                match tx.try_send(frame_buf[..aligned].to_vec()) {
                                    Ok(()) => {}
                                    Err(tokio::sync::mpsc::error::TrySendError::Full(_)) => {
                                        // Drop stale frame to keep live voice latency low.
                                    }
                                    Err(tokio::sync::mpsc::error::TrySendError::Closed(_)) => {
                                        break;
                                    }
                                }
                            }
                            Err(e) => {
                                if !stop_cap.load(Ordering::SeqCst) {
                                    let mut g = sender_cap.lock().unwrap();
                                    if g.active {
                                        g.error = e.to_string();
                                        g.active = false;
                                        g.level = 0.0;
                                    }
                                }
                                break;
                            }
                        }
                    }
                    drop(capture);
                })
            {
                stop_flag.store(true, Ordering::SeqCst);
                let mut g = self.sender.lock().unwrap();
                g.active = false;
                g.target = None;
                g.error = format!("Failed to spawn microphone capture thread: {e}");
                return Err(anyhow::anyhow!("Failed to spawn microphone capture thread: {e}"));
            }

            // Async PeerFS audio frame uploader computing real PCM16LE RMS level.
            tokio::spawn(async move {
                let mut consecutive_errs: u32 = 0;

                while !stop_bg.load(Ordering::SeqCst) {
                    let raw_pcm = match rx.recv().await {
                        Some(buf) => buf,
                        None => break,
                    };
                    if stop_bg.load(Ordering::SeqCst) {
                        break;
                    }

                    let local_level = match decode_pcm16le(&raw_pcm) {
                        Ok(samples) => compute_pcm16_rms_level(&samples),
                        Err(_) => continue,
                    };
                    let pcm_b64 = base64::engine::general_purpose::STANDARD.encode(&raw_pcm);

                    let seq = {
                        let mut g = sender_bg.lock().unwrap();
                        if !g.active {
                            break;
                        }
                        g.level = local_level;
                        g.seq = g.seq.saturating_add(1);
                        g.seq
                    };

                    match crate::peer_fs::peer_mic_push_on_port(
                        &target_bg.peer_ip,
                        target_bg.peer_port,
                        &target_bg.peer_token,
                        &target_bg.client_token,
                        seq,
                        &pcm_b64,
                        target_bg.sample_rate,
                    )
                    .await
                    {
                        Ok(v) => {
                            consecutive_errs = 0;
                            let remote_lvl =
                                v["level"].as_f64().map(|x| x as f32).unwrap_or(local_level);
                            let mut g = sender_bg.lock().unwrap();
                            if g.active {
                                g.packets_tx = g.packets_tx.saturating_add(1);
                                g.level = local_level.max(remote_lvl).clamp(0.0, 1.0);
                                g.error.clear();
                            }
                        }
                        Err(e) => {
                            consecutive_errs = consecutive_errs.saturating_add(1);
                            let msg = e.to_string();
                            {
                                let mut g = sender_bg.lock().unwrap();
                                if g.active {
                                    g.error = msg.clone();
                                }
                            }
                            if msg.contains("not active") || consecutive_errs >= 10 {
                                stop_bg.store(true, Ordering::SeqCst);
                                let mut g = sender_bg.lock().unwrap();
                                g.active = false;
                                g.level = 0.0;
                                break;
                            }
                            tokio::time::sleep(Duration::from_millis(120)).await;
                        }
                    }
                }
                stop_bg.store(true, Ordering::SeqCst);
            })
        };

        #[cfg(test)]
        let join_handle = {
            let _ = (frame_bytes, sender_bg, target_bg);
            tokio::spawn(async move {
                while !stop_bg.load(Ordering::SeqCst) {
                    tokio::time::sleep(Duration::from_millis(25)).await;
                }
            })
        };

        let status = {
            let mut g = self.sender.lock().unwrap();
            g.task_abort = Some(join_handle.abort_handle());
            g.status()
        };
        Ok(status)
    }

    pub async fn stop(&self) -> MicSenderStatus {
        let (target_opt, status) = {
            let mut g = self.sender.lock().unwrap();
            g.signal_capture_stop();
            let target = g.target.take();
            g.active = false;
            g.host_id.clear();
            g.level = 0.0;
            g.sink_name.clear();
            g.error.clear();
            (target, g.status())
        };

        if let Some(t) = target_opt {
            let _ = tokio::time::timeout(
                Duration::from_millis(1500),
                crate::peer_fs::peer_mic_set_state_on_port(
                    &t.peer_ip,
                    t.peer_port,
                    &t.peer_token,
                    &t.client_token,
                    false,
                    t.sample_rate,
                    t.channels,
                ),
            )
            .await;
        }
        status
    }

    /// Synchronous cleanup helper for `AppState::shutdown_all()` — aborts any sender task and
    /// closes any active local receiver sink without blocking.
    pub fn stop_all_sync(&self) {
        {
            let mut g = self.sender.lock().unwrap();
            g.signal_capture_stop();
            g.target = None;
            g.active = false;
            g.host_id.clear();
            g.level = 0.0;
            g.sink_name.clear();
            g.error.clear();
        }
        let _ = self.set_receiver_state(false, DEFAULT_MIC_SAMPLE_RATE, DEFAULT_MIC_CHANNELS);
    }

    /// Pushes an explicit PCM16LE base64 frame to a target host over PeerFS and updates local
    /// sender counters (`packets_tx`, `level`).
    pub async fn push_test_frame(
        &self,
        target: &RemoteMicTarget,
        pcm_b64: &str,
        seq_override: Option<u64>,
    ) -> Result<Value> {
        let trimmed = pcm_b64.trim();
        let raw_bytes = base64::engine::general_purpose::STANDARD
            .decode(trimmed)
            .map_err(|e| anyhow::anyhow!("Invalid base64 PCM payload: {e}"))?;
        let samples = decode_pcm16le(&raw_bytes)?;
        let local_level = compute_pcm16_rms_level(&samples);

        let seq = {
            let mut g = self.sender.lock().unwrap();
            if let Some(s) = seq_override {
                g.seq = s;
                s
            } else {
                g.seq = g.seq.saturating_add(1);
                g.seq
            }
        };

        let port = if target.peer_port == 0 {
            crate::peer_fs::PEER_FILE_AGENT_PORT
        } else {
            target.peer_port
        };
        let sr = clamp_sample_rate(target.sample_rate);
        let resp = crate::peer_fs::peer_mic_push_on_port(
            &target.peer_ip,
            port,
            &target.peer_token,
            &target.client_token,
            seq,
            trimmed,
            sr,
        )
        .await?;

        let packets_tx = {
            let mut g = self.sender.lock().unwrap();
            g.packets_tx = g.packets_tx.saturating_add(1);
            g.level = local_level;
            g.error.clear();
            g.packets_tx
        };

        let packets_rx = resp["packets_rx"].as_u64().unwrap_or(0);
        let remote_level = resp["level"].as_f64().unwrap_or(local_level as f64) as f32;
        Ok(json!({
            "ok": true,
            "seq": seq,
            "packets_tx": packets_tx,
            "packets_rx": packets_rx,
            "level": remote_level,
            "bytes": raw_bytes.len(),
        }))
    }
}

// =============================================================================
// Co-op Room Real-Time 24kHz HD Voice Runtime (Hardware Mic TX + Default Speaker RX)
// =============================================================================

#[cfg(not(test))]
struct DefaultSpeakerOut {
    #[cfg(target_os = "macos")]
    macos_out: *mut std::ffi::c_void,
    #[cfg(target_os = "windows")]
    winmm_out: Option<winmm_ffi::WinmmVirtualOut>,
    #[cfg(target_os = "linux")]
    child: Option<std::process::Child>,
    #[cfg(target_os = "linux")]
    stdin: Option<std::process::ChildStdin>,
}

#[cfg(not(test))]
unsafe impl Send for DefaultSpeakerOut {}

#[cfg(not(test))]
impl DefaultSpeakerOut {
    fn try_open(sample_rate: u32, channels: u16) -> Option<Self> {
        #[cfg(target_os = "macos")]
        {
            let h = unsafe { macos_mic_ffi::nd_macos_default_speaker_open(sample_rate, channels) };
            if h.is_null() {
                return None;
            }
            Some(Self { macos_out: h })
        }
        #[cfg(target_os = "windows")]
        {
            let out = winmm_ffi::WinmmVirtualOut::try_open_default(sample_rate, channels)?;
            Some(Self {
                winmm_out: Some(out),
            })
        }
        #[cfg(target_os = "linux")]
        {
            use std::process::{Command, Stdio};
            let rate = sample_rate.to_string();
            let ch = channels.to_string();
            let mut child = Command::new("pacat")
                .args([
                    "--playback",
                    "--raw",
                    "--format=s16le",
                    &format!("--rate={rate}"),
                    &format!("--channels={ch}"),
                    "--latency-msec=40",
                ])
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .or_else(|_| {
                    Command::new("pw-cat")
                        .args([
                            "--playback",
                            "--raw",
                            "--format=s16",
                            "--rate",
                            &rate,
                            "--channels",
                            &ch,
                            "-",
                        ])
                        .stdin(Stdio::piped())
                        .stdout(Stdio::null())
                        .stderr(Stdio::null())
                        .spawn()
                })
                .ok()?;
            let stdin = child.stdin.take()?;
            Some(Self {
                child: Some(child),
                stdin: Some(stdin),
            })
        }
        #[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
        {
            let _ = (sample_rate, channels);
            None
        }
    }

    fn write_pcm(&mut self, bytes: &[u8]) {
        if bytes.is_empty() {
            return;
        }
        #[cfg(target_os = "macos")]
        {
            if !self.macos_out.is_null() {
                unsafe {
                    macos_mic_ffi::nd_macos_virtual_out_write(
                        self.macos_out,
                        bytes.as_ptr(),
                        bytes.len(),
                    );
                }
            }
        }
        #[cfg(target_os = "windows")]
        {
            if let Some(ref mut w) = self.winmm_out {
                let _ = w.write_pcm(bytes);
            }
        }
        #[cfg(target_os = "linux")]
        {
            use std::io::Write;
            if let Some(ref mut sin) = self.stdin {
                let _ = sin.write_all(bytes);
            }
        }
    }
}

#[cfg(not(test))]
impl Drop for DefaultSpeakerOut {
    fn drop(&mut self) {
        #[cfg(target_os = "macos")]
        {
            if !self.macos_out.is_null() {
                unsafe { macos_mic_ffi::nd_macos_virtual_out_close(self.macos_out) };
                self.macos_out = std::ptr::null_mut();
            }
        }
        #[cfg(target_os = "windows")]
        {
            self.winmm_out.take();
        }
        #[cfg(target_os = "linux")]
        {
            self.stdin.take();
            if let Some(mut c) = self.child.take() {
                let _ = c.kill();
                let _ = c.wait();
            }
        }
    }
}

fn ulaw_decode_sample(u_val: u8) -> i16 {
    let u = !u_val;
    let t = (((u & 0x0F) as i32) << 3) + 0x84;
    let t = t << ((u & 0x70) >> 4);
    let sample = if (u & 0x80) != 0 { 0x84 - t } else { t - 0x84 };
    sample.clamp(i16::MIN as i32, i16::MAX as i32) as i16
}

/// Mixes incoming `VoiceRxFrame` packets into 24kHz mono PCM16LE bytes with `i16` saturation.
pub fn mix_room_voice_frames_24k(frames: &[nodedeck_core::room_voice::VoiceRxFrame]) -> Vec<u8> {
    let mut mixed: Vec<i32> = Vec::new();
    for frame in frames {
        if frame.b64.is_empty() {
            continue;
        }
        let Ok(raw) = base64::engine::general_purpose::STANDARD.decode(frame.b64.trim()) else {
            continue;
        };
        let samples: Vec<i16> = if frame.codec == nodedeck_core::room_voice::VOICE_CODEC_PCM16_24K {
            raw.chunks_exact(2)
                .map(|c| i16::from_le_bytes([c[0], c[1]]))
                .collect()
        } else {
            // Simple upsample 16kHz μ-law -> 24kHz (1.5x linear hold)
            let decoded: Vec<i16> = raw.iter().map(|&b| ulaw_decode_sample(b)).collect();
            let mut up = Vec::with_capacity((decoded.len() * 3) / 2);
            for (i, &s) in decoded.iter().enumerate() {
                up.push(s);
                if i % 2 == 1 {
                    up.push(s);
                }
            }
            up
        };
        if mixed.len() < samples.len() {
            mixed.resize(samples.len(), 0);
        }
        for (i, &s) in samples.iter().enumerate() {
            mixed[i] += s as i32;
        }
    }
    let mut out = Vec::with_capacity(mixed.len() * 2);
    for s in mixed {
        out.extend_from_slice(&(s.clamp(i16::MIN as i32, i16::MAX as i32) as i16).to_le_bytes());
    }
    out
}

pub struct RoomVoiceAudioRuntime {
    running: Arc<AtomicBool>,
    muted: Arc<AtomicBool>,
    self_speaking: Arc<AtomicBool>,
    self_level: Arc<std::sync::atomic::AtomicU8>,
    peer_ips: Arc<Mutex<Vec<String>>>,
    display_name: Arc<Mutex<String>>,
    mic_error: Arc<Mutex<String>>,
}

impl Default for RoomVoiceAudioRuntime {
    fn default() -> Self {
        Self::new()
    }
}

impl RoomVoiceAudioRuntime {
    pub fn new() -> Self {
        Self {
            running: Arc::new(AtomicBool::new(false)),
            muted: Arc::new(AtomicBool::new(false)),
            self_speaking: Arc::new(AtomicBool::new(false)),
            self_level: Arc::new(std::sync::atomic::AtomicU8::new(0)),
            peer_ips: Arc::new(Mutex::new(Vec::new())),
            display_name: Arc::new(Mutex::new("Player".to_string())),
            mic_error: Arc::new(Mutex::new(String::new())),
        }
    }

    pub fn update_peers(&self, peer_ips: Vec<String>, display_name: String) {
        *self.peer_ips.lock().unwrap() = peer_ips;
        if !display_name.trim().is_empty() {
            *self.display_name.lock().unwrap() = display_name;
        }
    }

    pub fn set_muted(&self, muted: bool) {
        self.muted.store(muted, Ordering::SeqCst);
        if muted {
            self.self_speaking.store(false, Ordering::SeqCst);
            self.self_level.store(0, Ordering::SeqCst);
        }
    }

    pub fn enrich_status(&self, status: &mut nodedeck_core::room_voice::VoiceStatusSnapshot) {
        status.muted = self.muted.load(Ordering::SeqCst);
        status.self_speaking = !status.muted && self.self_speaking.load(Ordering::SeqCst);
        status.self_level = if status.muted {
            0
        } else {
            self.self_level.load(Ordering::SeqCst)
        };
        status.mic_error = self.mic_error.lock().unwrap().clone();
    }

    pub fn start(
        &self,
        engine: nodedeck_core::room_voice::RoomVoiceEngine,
        peer_ips: Vec<String>,
        display_name: String,
    ) {
        self.update_peers(peer_ips, display_name);
        if self.running.swap(true, Ordering::SeqCst) {
            return;
        }
        *self.mic_error.lock().unwrap() = String::new();
        self.self_speaking.store(false, Ordering::SeqCst);
        self.self_level.store(0, Ordering::SeqCst);

        #[cfg(not(test))]
        {
            // TX Thread: real 24kHz mono PCM16LE hardware mic capture (20ms = 960 bytes)
            let running_tx = Arc::clone(&self.running);
            let muted_tx = Arc::clone(&self.muted);
            let speaking_tx = Arc::clone(&self.self_speaking);
            let level_tx = Arc::clone(&self.self_level);
            let peers_tx = Arc::clone(&self.peer_ips);
            let name_tx = Arc::clone(&self.display_name);
            let err_tx = Arc::clone(&self.mic_error);
            let engine_tx = engine.clone();
            std::thread::spawn(move || {
                const SR: u32 = 24_000;
                const CH: u16 = 1;
                const FRAME_BYTES: usize = 960; // 20ms @ 24kHz mono PCM16LE
                let mut capture = match HardwareMicCapture::open(SR, CH, FRAME_BYTES) {
                    Ok(c) => Some(c),
                    Err(e) => {
                        *err_tx.lock().unwrap() = e.to_string();
                        None
                    }
                };
                let mut buf = vec![0u8; FRAME_BYTES];
                while running_tx.load(Ordering::SeqCst) {
                    let peers = peers_tx.lock().unwrap().clone();
                    let name = name_tx.lock().unwrap().clone();
                    let is_muted = muted_tx.load(Ordering::SeqCst);

                    if let Some(ref mut cap) = capture {
                        match cap.read_frame(&mut buf, 40) {
                            Ok(n) if n >= 2 => {
                                let usable = n - (n % 2);
                                if is_muted {
                                    speaking_tx.store(false, Ordering::SeqCst);
                                    level_tx.store(0, Ordering::SeqCst);
                                    engine_tx.send_raw_pcm_frame(&peers, &name, false, 0, &[]);
                                } else {
                                    let samples: Vec<i16> = buf[..usable]
                                        .chunks_exact(2)
                                        .map(|c| i16::from_le_bytes([c[0], c[1]]))
                                        .collect();
                                    let rms = compute_pcm16_rms_level(&samples);
                                    let lvl = (rms * 255.0).round().clamp(0.0, 255.0) as u8;
                                    let is_spk = lvl >= 8;
                                    speaking_tx.store(is_spk, Ordering::SeqCst);
                                    level_tx.store(lvl, Ordering::SeqCst);
                                    if is_spk {
                                        engine_tx.send_raw_pcm_frame(
                                            &peers,
                                            &name,
                                            true,
                                            lvl,
                                            &buf[..usable],
                                        );
                                    } else {
                                        engine_tx.send_raw_pcm_frame(&peers, &name, false, 0, &[]);
                                    }
                                }
                            }
                            _ => {
                                std::thread::sleep(Duration::from_millis(10));
                            }
                        }
                    } else {
                        // Receive-only fallback: still send periodic keepalives so peer audio arrives.
                        engine_tx.send_raw_pcm_frame(&peers, &name, false, 0, &[]);
                        std::thread::sleep(Duration::from_millis(100));
                    }
                }
                speaking_tx.store(false, Ordering::SeqCst);
                level_tx.store(0, Ordering::SeqCst);
            });

            // RX Thread: drain incoming UDP voice packets and play to default speaker
            let running_rx = Arc::clone(&self.running);
            std::thread::spawn(move || {
                let mut speaker = DefaultSpeakerOut::try_open(24_000, 1);
                while running_rx.load(Ordering::SeqCst) {
                    let frames = engine.drain_rx_frames();
                    if !frames.is_empty() {
                        let mixed = mix_room_voice_frames_24k(&frames);
                        if !mixed.is_empty() {
                            if let Some(ref mut spk) = speaker {
                                spk.write_pcm(&mixed);
                            }
                        }
                    }
                    std::thread::sleep(Duration::from_millis(15));
                }
            });
        }
        #[cfg(test)]
        {
            let _ = engine;
        }
    }

    pub fn stop(&self) {
        self.running.store(false, Ordering::SeqCst);
        self.self_speaking.store(false, Ordering::SeqCst);
        self.self_level.store(0, Ordering::SeqCst);
        *self.mic_error.lock().unwrap() = String::new();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pcm16le_rms_level_calculation_and_validation() {
        // Silence -> 0.0
        let silence = vec![0i16; 960];
        assert_eq!(compute_pcm16_rms_level(&silence), 0.0);
        assert_eq!(compute_pcm16_rms_level(&[]), 0.0);

        // Full-scale square wave (+32767 / -32768) -> ~1.0
        let full = vec![i16::MAX, i16::MIN, i16::MAX, i16::MIN];
        let full_lvl = compute_pcm16_rms_level(&full);
        assert!(full_lvl > 0.99 && full_lvl <= 1.0, "full_lvl={full_lvl}");

        // Half-scale sine wave (amplitude 0.5) -> RMS = 0.5 / sqrt(2) ~= 0.3535
        let sine_bytes = generate_test_sine_pcm16le(48_000, 20, 440.0, 0.5);
        assert_eq!(sine_bytes.len(), 960 * 2);
        let samples = decode_pcm16le(&sine_bytes).unwrap();
        let sine_lvl = compute_pcm16_rms_level(&samples);
        assert!(
            (sine_lvl - 0.3535).abs() < 0.02,
            "expected ~0.3535 RMS for 0.5 amp sine, got {sine_lvl}"
        );

        // Quiet speech-like tone (amplitude 0.1) -> strictly non-zero (~0.0707)
        let quiet_bytes = generate_test_sine_pcm16le(48_000, 30, 880.0, 0.1);
        assert_eq!(quiet_bytes.len(), capture_frame_bytes(48_000, 1, 30));
        let quiet_samples = decode_pcm16le(&quiet_bytes).unwrap();
        let quiet_lvl = compute_pcm16_rms_level(&quiet_samples);
        assert!(
            quiet_lvl > 0.05 && quiet_lvl < 0.09,
            "expected ~0.0707 RMS for 0.1 amp sine, got {quiet_lvl}"
        );

        // Capture frame bytes helper stays in 20ms..=40ms range
        assert_eq!(capture_frame_bytes(48_000, 1, 20), 1920);
        assert_eq!(capture_frame_bytes(48_000, 1, 30), 2880);
        assert_eq!(capture_frame_bytes(48_000, 1, 40), 3840);
        assert_eq!(capture_frame_bytes(48_000, 1, 5), 1920);
        assert_eq!(capture_frame_bytes(48_000, 1, 100), 3840);

        // Odd byte count must be rejected
        assert!(decode_pcm16le(&[0u8, 1, 2]).is_err());
    }

    #[test]
    fn receiver_jitter_buffer_stays_strictly_bounded_to_200ms() {
        let mgr = RemoteMicManager::new();
        let st = mgr.set_receiver_state(true, 48_000, 1);
        assert!(st.active);
        assert_eq!(st.sample_rate, 48_000);
        assert_eq!(st.channels, 1);
        assert_eq!(st.max_buffer_samples, 9_600);
        assert_eq!(st.sink_name, "buffer");

        // Push 15 frames of 20ms each (300ms total = 14,400 samples > 9,600 cap)
        for seq in 1..=15u64 {
            let samples = vec![seq as i16; 960];
            let b64 = base64::engine::general_purpose::STANDARD.encode(encode_pcm16le(&samples));
            let res = mgr.push_receiver_frame(seq, &b64, Some(48_000)).unwrap();
            assert_eq!(res.packets_rx, seq);
            assert!(res.buffered_samples <= 9_600);
        }

        let snap = mgr.receiver_status();
        assert_eq!(snap.packets_rx, 15);
        assert_eq!(snap.bytes_rx, 15 * 960 * 2);
        assert_eq!(snap.buffered_samples, 9_600);

        // Oldest frames (1..=5) were evicted; buffer holds frames 6..=15 in order
        let drained = mgr.drain_receiver_samples(9_600);
        assert_eq!(drained.len(), 9_600);
        assert_eq!(drained[0], 6);
        assert_eq!(*drained.last().unwrap(), 15);

        // Disabling receiver clears state and rejects subsequent pushes
        let closed = mgr.set_receiver_state(false, 48_000, 1);
        assert!(!closed.active);
        assert_eq!(closed.buffered_samples, 0);
        let b64 = base64::engine::general_purpose::STANDARD.encode(vec![0u8; 32]);
        assert!(mgr.push_receiver_frame(16, &b64, None).is_err());
    }

    #[test]
    fn receiver_playback_sink_forwards_pcm_tracks_rms_and_closes_cleanly() {
        let mgr = RemoteMicManager::new();
        let st = mgr.set_receiver_state(true, 48_000, 1);
        assert!(st.active);

        // Attach a test virtual-mic sink to verify decoded PCM forwarding + clean close on disable/drop.
        let rec = Arc::new(Mutex::new(TestSinkRecorder::default()));
        {
            let mut rx = mgr.receiver.lock().unwrap();
            rx.sink = Some(VirtualMicSink::new_test_sink(
                "nodedeck_virtual_mic",
                Arc::clone(&rec),
            ));
            rx.sink_name = "nodedeck_virtual_mic".to_string();
        }
        assert_eq!(mgr.receiver_status().sink_name, "nodedeck_virtual_mic");

        // Push a non-zero 30ms 440Hz sine wave frame
        let raw_pcm = generate_test_sine_pcm16le(48_000, 30, 440.0, 0.6);
        let b64 = base64::engine::general_purpose::STANDARD.encode(&raw_pcm);
        let res = mgr.push_receiver_frame(1, &b64, Some(48_000)).unwrap();
        assert_eq!(res.packets_rx, 1);
        assert_eq!(res.bytes_rx, raw_pcm.len() as u64);
        assert!(
            res.level > 0.35 && res.level < 0.50,
            "expected non-zero sine RMS (~0.424), got {}",
            res.level
        );
        assert_eq!(rec.lock().unwrap().written, raw_pcm);
        assert!(!rec.lock().unwrap().closed);

        // Simulate broken pipe / sink failure -> receiver degrades cleanly to "buffer" without crashing
        rec.lock().unwrap().fail_writes = true;
        let res2 = mgr.push_receiver_frame(2, &b64, Some(48_000)).unwrap();
        assert_eq!(res2.packets_rx, 2);
        assert!(rec.lock().unwrap().closed);
        assert_eq!(mgr.receiver_status().sink_name, "buffer");

        // Re-attach fresh sink and verify set_receiver_state(false) closes it cleanly
        let rec2 = Arc::new(Mutex::new(TestSinkRecorder::default()));
        {
            let mut rx = mgr.receiver.lock().unwrap();
            rx.sink = Some(VirtualMicSink::new_test_sink(
                "nodedeck_virtual_mic",
                Arc::clone(&rec2),
            ));
            rx.sink_name = "nodedeck_virtual_mic".to_string();
        }
        let off = mgr.set_receiver_state(false, 48_000, 1);
        assert!(!off.active);
        assert_eq!(off.sink_name, "buffer");
        assert!(rec2.lock().unwrap().closed);

        // Verify Drop also closes any active sink cleanly
        let rec3 = Arc::new(Mutex::new(TestSinkRecorder::default()));
        {
            let tmp_mgr = RemoteMicManager::new();
            tmp_mgr.set_receiver_state(true, 48_000, 1);
            tmp_mgr.receiver.lock().unwrap().sink = Some(VirtualMicSink::new_test_sink(
                "nodedeck_virtual_mic",
                Arc::clone(&rec3),
            ));
        }
        assert!(rec3.lock().unwrap().closed);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn macos_mic_permission_status_abi_is_callable() {
        let st = macos_mic_permission_status();
        assert!(
            (-2..=1).contains(&st),
            "unexpected macOS mic permission status code: {st}"
        );
        let denied = macos_mic_ffi::error_message(-1);
        assert!(denied.contains("麦克风") && denied.contains("Microphone"));
    }

    #[test]
    fn room_voice_24k_mixer_saturates_and_runtime_tracks_mute() {
        use nodedeck_core::room_voice::{
            VoiceRxFrame, VoiceStatusSnapshot, VOICE_CODEC_PCM16_24K,
        };
        let encode_samples = |vals: &[i16]| -> String {
            let mut bytes = Vec::with_capacity(vals.len() * 2);
            for &v in vals {
                bytes.extend_from_slice(&v.to_le_bytes());
            }
            base64::engine::general_purpose::STANDARD.encode(bytes)
        };
        let frames = vec![
            VoiceRxFrame {
                ip: "10.100.42.2".into(),
                name: "PeerA".into(),
                level: 100,
                speaking: true,
                codec: VOICE_CODEC_PCM16_24K,
                sample_rate: 24_000,
                b64: encode_samples(&[20_000, -25_000, 1_000]),
            },
            VoiceRxFrame {
                ip: "10.100.42.3".into(),
                name: "PeerB".into(),
                level: 120,
                speaking: true,
                codec: VOICE_CODEC_PCM16_24K,
                sample_rate: 24_000,
                b64: encode_samples(&[20_000, -25_000, 500]),
            },
        ];
        let mixed = mix_room_voice_frames_24k(&frames);
        let samples: Vec<i16> = mixed
            .chunks_exact(2)
            .map(|c| i16::from_le_bytes([c[0], c[1]]))
            .collect();
        assert_eq!(samples, vec![i16::MAX, i16::MIN, 1_500]);

        let rt = RoomVoiceAudioRuntime::new();
        rt.self_speaking.store(true, Ordering::SeqCst);
        rt.self_level.store(77, Ordering::SeqCst);
        let mut status = VoiceStatusSnapshot {
            active: true,
            speaking_ips: vec![],
            peer_levels: Default::default(),
            muted: false,
            self_speaking: false,
            self_level: 0,
            mic_error: String::new(),
        };
        rt.enrich_status(&mut status);
        assert!(!status.muted);
        assert!(status.self_speaking);
        assert_eq!(status.self_level, 77);

        rt.set_muted(true);
        rt.enrich_status(&mut status);
        assert!(status.muted);
        assert!(!status.self_speaking);
        assert_eq!(status.self_level, 0);
    }
}
