//! Encrypted-Mesh P2P Co-op Room Voice Chat (`NDVC` UDP port 28445 over `10.100.x.0/24`).
//!
//! Wire format (shared identically across Windows, Linux, and macOS):
//! - `[0..4]`  Magic `"NDVC"`
//! - `[4]`     Version (`1`)
//! - `[5]`     Flags (`bit 0 = speaking`)
//! - `[6..8]`  Sequence (`u16 LE`)
//! - `[8]`     Audio energy level (`0..=255`)
//! - `[9]`     UTF-8 sender display name length `N` (max 48)
//! - `[10..10+N]` Sender display name bytes
//! - `[10+N..]`   16kHz mono G.711 μ-law payload (20ms = 320 bytes, ~16 KB/s)

use base64::Engine;
use serde::Serialize;
use std::collections::{HashMap, VecDeque};
use std::net::{SocketAddr, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU16, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const MAGIC: &[u8; 4] = b"NDVC";
const VERSION: u8 = 1;
const MAX_RX_QUEUE: usize = 128;

#[derive(Debug, Clone, Serialize)]
pub struct VoiceRxFrame {
    pub ip: String,
    pub name: String,
    pub level: u8,
    pub speaking: bool,
    pub b64: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct VoiceStatusSnapshot {
    pub active: bool,
    pub speaking_ips: Vec<String>,
    pub peer_levels: HashMap<String, u8>,
}

struct PeerVoiceMeta {
    last_seen: Instant,
    speaking_until: Instant,
    level: u8,
}

struct Inner {
    running: AtomicBool,
    seq: AtomicU16,
    socket: Mutex<Option<Arc<UdpSocket>>>,
    rx_queue: Mutex<VecDeque<VoiceRxFrame>>,
    peers: Mutex<HashMap<String, PeerVoiceMeta>>,
}

#[derive(Clone)]
pub struct RoomVoiceEngine {
    inner: Arc<Inner>,
}

impl Default for RoomVoiceEngine {
    fn default() -> Self {
        Self {
            inner: Arc::new(Inner {
                running: AtomicBool::new(false),
                seq: AtomicU16::new(0),
                socket: Mutex::new(None),
                rx_queue: Mutex::new(VecDeque::with_capacity(MAX_RX_QUEUE)),
                peers: Mutex::new(HashMap::new()),
            }),
        }
    }
}

impl RoomVoiceEngine {
    pub fn start(&self) -> anyhow::Result<()> {
        if self.inner.running.load(Ordering::SeqCst) {
            return Ok(());
        }
        let bind_addr = format!("0.0.0.0:{}", nodedeck_core::ROOM_VOICE_UDP_PORT);
        let sock = UdpSocket::bind(&bind_addr)
            .or_else(|_| UdpSocket::bind("0.0.0.0:0"))?;
        let _ = sock.set_read_timeout(Some(Duration::from_millis(120)));
        let sock_arc = Arc::new(sock);
        *self.inner.socket.lock().unwrap() = Some(Arc::clone(&sock_arc));
        self.inner.running.store(true, Ordering::SeqCst);

        let inner = Arc::clone(&self.inner);
        std::thread::spawn(move || {
            let mut buf = [0u8; 2048];
            while inner.running.load(Ordering::SeqCst) {
                match sock_arc.recv_from(&mut buf) {
                    Ok((n, src)) => {
                        if let Some(frame) = parse_packet(&buf[..n], src) {
                            let now = Instant::now();
                            {
                                let mut peers = inner.peers.lock().unwrap();
                                let entry = peers.entry(frame.ip.clone()).or_insert(PeerVoiceMeta {
                                    last_seen: now,
                                    speaking_until: now,
                                    level: 0,
                                });
                                entry.last_seen = now;
                                entry.level = frame.level;
                                if frame.speaking {
                                    entry.speaking_until = now + Duration::from_millis(450);
                                }
                            }
                            if !frame.b64.is_empty() {
                                let mut q = inner.rx_queue.lock().unwrap();
                                while q.len() >= MAX_RX_QUEUE {
                                    q.pop_front();
                                }
                                q.push_back(frame);
                            }
                        }
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock || e.kind() == std::io::ErrorKind::TimedOut => {}
                    Err(_) => {
                        std::thread::sleep(Duration::from_millis(20));
                    }
                }
            }
        });
        Ok(())
    }

    pub fn stop(&self) {
        self.inner.running.store(false, Ordering::SeqCst);
        *self.inner.socket.lock().unwrap() = None;
        self.inner.rx_queue.lock().unwrap().clear();
        self.inner.peers.lock().unwrap().clear();
    }

    pub fn send_frames_and_poll(
        &self,
        peer_ips: &[String],
        display_name: &str,
        speaking: bool,
        level: u8,
        frames_b64: &[String],
    ) -> (Vec<VoiceRxFrame>, VoiceStatusSnapshot) {
        if !self.inner.running.load(Ordering::SeqCst) {
            let _ = self.start();
        }
        let sock_opt = self.inner.socket.lock().unwrap().clone();
        if let Some(sock) = sock_opt {
            let mut send_list: Vec<Vec<u8>> = Vec::new();
            for b64 in frames_b64 {
                if let Ok(raw) = base64::engine::general_purpose::STANDARD.decode(b64.trim()) {
                    if !raw.is_empty() && raw.len() <= 1400 {
                        send_list.push(raw);
                    }
                }
            }
            // Send heartbeat/level packet if speaking state changed or empty frame list
            if send_list.is_empty() && speaking {
                send_list.push(Vec::new());
            }
            for payload in send_list {
                let seq = self.inner.seq.fetch_add(1, Ordering::Relaxed);
                let pkt = build_packet(speaking, seq, level, display_name, &payload);
                for ip in peer_ips {
                    let clean = ip.trim();
                    if clean.is_empty() {
                        continue;
                    }
                    if let Ok(addr) = format!("{clean}:{}", nodedeck_core::ROOM_VOICE_UDP_PORT).parse::<SocketAddr>() {
                        let _ = sock.send_to(&pkt, addr);
                    }
                }
            }
        }
        let rx: Vec<VoiceRxFrame> = {
            let mut q = self.inner.rx_queue.lock().unwrap();
            q.drain(..).collect()
        };
        (rx, self.status())
    }

    pub fn status(&self) -> VoiceStatusSnapshot {
        let active = self.inner.running.load(Ordering::SeqCst);
        let now = Instant::now();
        let mut speaking_ips = Vec::new();
        let mut peer_levels = HashMap::new();
        let mut peers = self.inner.peers.lock().unwrap();
        peers.retain(|_, m| now.duration_since(m.last_seen) < Duration::from_secs(10));
        for (ip, m) in peers.iter() {
            if now <= m.speaking_until {
                speaking_ips.push(ip.clone());
                peer_levels.insert(ip.clone(), m.level);
            } else {
                peer_levels.insert(ip.clone(), 0);
            }
        }
        VoiceStatusSnapshot {
            active,
            speaking_ips,
            peer_levels,
        }
    }
}

pub fn build_packet(speaking: bool, seq: u16, level: u8, display_name: &str, ulaw_payload: &[u8]) -> Vec<u8> {
    let mut name_bytes = display_name.as_bytes();
    if name_bytes.len() > 48 {
        name_bytes = &name_bytes[..48];
    }
    let mut pkt = Vec::with_capacity(10 + name_bytes.len() + ulaw_payload.len());
    pkt.extend_from_slice(MAGIC);
    pkt.push(VERSION);
    pkt.push(if speaking { 1 } else { 0 });
    pkt.extend_from_slice(&seq.to_le_bytes());
    pkt.push(level);
    pkt.push(name_bytes.len() as u8);
    pkt.extend_from_slice(name_bytes);
    pkt.extend_from_slice(ulaw_payload);
    pkt
}

pub fn parse_packet(buf: &[u8], src: SocketAddr) -> Option<VoiceRxFrame> {
    if buf.len() < 10 || &buf[0..4] != MAGIC || buf[4] != VERSION {
        return None;
    }
    let speaking = (buf[5] & 1) != 0;
    let level = buf[8];
    let name_len = buf[9] as usize;
    if buf.len() < 10 + name_len {
        return None;
    }
    let name = String::from_utf8_lossy(&buf[10..10 + name_len]).into_owned();
    let payload = &buf[10 + name_len..];
    let b64 = if payload.is_empty() {
        String::new()
    } else {
        base64::engine::general_purpose::STANDARD.encode(payload)
    };
    Some(VoiceRxFrame {
        ip: src.ip().to_string(),
        name,
        level,
        speaking,
        b64,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn voice_packet_roundtrips_cleanly() {
        let payload = vec![0x7fu8; 320];
        let pkt = build_packet(true, 42, 180, "爱丽丝", &payload);
        let src: SocketAddr = "10.100.1.2:28445".parse().unwrap();
        let parsed = parse_packet(&pkt, src).unwrap();
        assert_eq!(parsed.ip, "10.100.1.2");
        assert_eq!(parsed.name, "爱丽丝");
        assert_eq!(parsed.level, 180);
        assert!(parsed.speaking);
        let dec = base64::engine::general_purpose::STANDARD.decode(&parsed.b64).unwrap();
        assert_eq!(dec.len(), 320);
    }
}
