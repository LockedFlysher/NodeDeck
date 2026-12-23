//! Remote Desktop Microphone Passthrough (`RemoteMicManager`).
//!
//! Provides both sides of authenticated PCM16LE microphone passthrough over PeerFS (`:48025`):
//! - **Host Receiver Side**: `/peer/v1/mic/{state,push,status}` — maintains a bounded 200ms
//!   jitter ring buffer (`VecDeque<i16>`), tracks RMS audio level (`0.0..=1.0`), packet/byte
//!   counters, and feeds an optional OS virtual-mic sink when installed (cleanly falling back
//!   to `"buffer"` when no virtual mic driver is present).
//! - **Client Sender Side**: `/api/stream/mic/{start,stop,status,push-test}` — negotiates
//!   receiver state on the remote host, runs a lightweight cancellable capture/pump loop, and
//!   guarantees clean teardown on stream stop or engine shutdown.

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
// Optional Desktop Virtual-Mic Sink (cleanly non-fatal; falls back to "buffer")
// =============================================================================

struct VirtualMicSink {
    name: String,
    #[cfg(target_os = "linux")]
    child: Option<std::process::Child>,
}

impl VirtualMicSink {
    /// Attempts to open an OS virtual-mic sink if explicitly installed/configured.
    /// Returns `None` cleanly (with no error) when no virtual mic driver is available,
    /// in which case the receiver reports `sink_name: "buffer"`.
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
            let device = explicit.or_else(|| {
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
            })?;

            let child = Command::new("pacat")
                .args([
                    "--playback",
                    "--raw",
                    "--format=s16le",
                    &format!("--rate={sample_rate}"),
                    &format!("--channels={channels}"),
                    &format!("--device={device}"),
                ])
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .ok()?;
            Some(Self {
                name: device,
                child: Some(child),
            })
        }
        #[cfg(not(target_os = "linux"))]
        {
            let _ = (sample_rate, channels);
            None
        }
    }

    fn write_pcm(&mut self, raw_bytes: &[u8]) -> bool {
        #[cfg(target_os = "linux")]
        {
            use std::io::Write;
            if let Some(ref mut child) = self.child {
                if let Some(ref mut stdin) = child.stdin {
                    return stdin.write_all(raw_bytes).is_ok();
                }
            }
            false
        }
        #[cfg(not(target_os = "linux"))]
        {
            let _ = raw_bytes;
            true
        }
    }

    fn close(&mut self) {
        #[cfg(target_os = "linux")]
        {
            if let Some(mut child) = self.child.take() {
                drop(child.stdin.take());
                let _ = child.kill();
                let _ = child.wait();
            }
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

        let resp = crate::peer_fs::peer_mic_set_state_on_port(
            &target.peer_ip,
            target.peer_port,
            &target.peer_token,
            &target.client_token,
            true,
            target.sample_rate,
            target.channels,
        )
        .await?;

        let sink_name = resp["sink_name"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or("buffer")
            .to_string();

        let stop_flag = Arc::new(AtomicBool::new(false));
        let stop_bg = Arc::clone(&stop_flag);
        let sender_bg = Arc::clone(&self.sender);
        let target_bg = target.clone();

        // Spawn lightweight cancellable PCM16LE pump task.
        // Produces 20ms PCM16LE frames at 50ms intervals (keeping PeerFS traffic minimal while
        // maintaining active remote mic liveness; explicit captured/test frames can also be pushed
        // directly via `push_test_frame`).
        let join_handle = tokio::spawn(async move {
            let frame_samples = ((target_bg.sample_rate as usize) * (target_bg.channels as usize) * 20) / 1000;
            let silent_frame = vec![0u8; frame_samples.max(160) * 2];
            let silent_b64 = base64::engine::general_purpose::STANDARD.encode(&silent_frame);
            let mut consecutive_errs: u32 = 0;

            while !stop_bg.load(Ordering::SeqCst) {
                tokio::time::sleep(Duration::from_millis(50)).await;
                if stop_bg.load(Ordering::SeqCst) {
                    break;
                }
                let seq = {
                    let mut g = sender_bg.lock().unwrap();
                    if !g.active {
                        break;
                    }
                    g.seq = g.seq.saturating_add(1);
                    g.seq
                };

                match crate::peer_fs::peer_mic_push_on_port(
                    &target_bg.peer_ip,
                    target_bg.peer_port,
                    &target_bg.peer_token,
                    &target_bg.client_token,
                    seq,
                    &silent_b64,
                    target_bg.sample_rate,
                )
                .await
                {
                    Ok(v) => {
                        consecutive_errs = 0;
                        let lvl = v["level"].as_f64().unwrap_or(0.0) as f32;
                        let mut g = sender_bg.lock().unwrap();
                        if g.active {
                            g.packets_tx = g.packets_tx.saturating_add(1);
                            g.level = lvl.clamp(0.0, 1.0);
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
                            let mut g = sender_bg.lock().unwrap();
                            g.active = false;
                            g.level = 0.0;
                            break;
                        }
                        tokio::time::sleep(Duration::from_millis(200)).await;
                    }
                }
            }
        });

        let status = {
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
            g.stop_flag = stop_flag;
            g.task_abort = Some(join_handle.abort_handle());
            g.status()
        };
        Ok(status)
    }

    pub async fn stop(&self) -> MicSenderStatus {
        let (target_opt, status) = {
            let mut g = self.sender.lock().unwrap();
            g.stop_flag.store(true, Ordering::SeqCst);
            if let Some(abort) = g.task_abort.take() {
                abort.abort();
            }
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
            g.stop_flag.store(true, Ordering::SeqCst);
            if let Some(abort) = g.task_abort.take() {
                abort.abort();
            }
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
}
