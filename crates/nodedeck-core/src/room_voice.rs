//! Encrypted-Mesh P2P Co-op Room Voice Chat (`NDVC` UDP port 28445 over `10.100.x.0/24`).
//!
//! Wire format (shared identically across Windows, Linux, and macOS):
//! - `[0..4]`      Magic `"NDVC"`
//! - `[4]`         Version / Codec:
//!                 - `1` = Legacy 16kHz mono G.711 μ-law (20ms = 320 bytes)
//!                 - `2` = HD Voice 24kHz mono 16-bit signed LE PCM (20ms = 480 samples = 960 bytes, ~48 KB/s, 96 dB SNR)
//! - `[5]`         Flags (`bit 0 = speaking`)
//! - `[6..8]`      Sequence (`u16 LE`)
//! - `[8]`         Audio energy level (`0..=255`)
//! - `[9]`         UTF-8 sender display name length `N` (max 48)
//! - `[10..10+N]`  Sender display name bytes
//! - `[10+N..]`    Audio payload (strictly <= 960 bytes so UDP packet <= 1020 bytes << EasyTier TUN MTU 1360)

use base64::Engine;
use serde::Serialize;
use std::collections::{HashMap, HashSet, VecDeque};
use std::net::{IpAddr, SocketAddr, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU16, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const MAGIC: &[u8; 4] = b"NDVC";
pub const VOICE_CODEC_ULAW_16K: u8 = 1;
pub const VOICE_CODEC_PCM16_24K: u8 = 2;
const MAX_RX_QUEUE: usize = 160;
const KEEPALIVE_INTERVAL: Duration = Duration::from_millis(1500);
/// Strictly under EasyTier TUN MTU (1360B) minus IP(20)+UDP(8)+NDVC header(58) = 1274B -> zero IPv4 fragmentation!
const MAX_ULAW_FRAME_BYTES: usize = 320;
const MAX_PCM16_FRAME_BYTES: usize = 960;

/// Returns `true` strictly for IPs inside the isolated encrypted EasyTier Co-op Room mesh (`10.100.0.0/15`).
pub fn is_room_mesh_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let [a, b, _, _] = v4.octets();
            a == 10 && (b == 100 || b == 101)
        }
        IpAddr::V6(v6) => v6
            .to_ipv4_mapped()
            .map(|v4| {
                let [a, b, _, _] = v4.octets();
                a == 10 && (b == 100 || b == 101)
            })
            .unwrap_or(false),
    }
}

/// Verifies an incoming UDP voice packet originates strictly from the `10.100.0.0/15` room subnet
/// AND matches the active room member IP allowlist (fail-closed when allowlist is empty).
pub fn is_allowed_room_voice_source(ip: IpAddr, allowed_peers: &HashSet<IpAddr>) -> bool {
    if !is_room_mesh_ip(ip) {
        return false;
    }
    allowed_peers.contains(&ip)
}

#[derive(Debug, Clone, Serialize)]
pub struct VoiceRxFrame {
    pub ip: String,
    pub name: String,
    pub level: u8,
    pub speaking: bool,
    pub codec: u8,
    pub sample_rate: u32,
    pub b64: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct VoiceStatusSnapshot {
    pub active: bool,
    pub speaking_ips: Vec<String>,
    pub peer_levels: HashMap<String, u8>,
    pub muted: bool,
    pub self_speaking: bool,
    pub self_level: u8,
    pub mic_error: String,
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
    allowed_peers: Mutex<HashSet<IpAddr>>,
    last_keepalive: Mutex<Instant>,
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
                allowed_peers: Mutex::new(HashSet::new()),
                last_keepalive: Mutex::new(Instant::now() - KEEPALIVE_INTERVAL),
            }),
        }
    }
}

impl RoomVoiceEngine {
    pub fn start(&self) -> anyhow::Result<()> {
        if self.inner.running.load(Ordering::SeqCst) {
            return Ok(());
        }
        let bind_addr = format!("0.0.0.0:{}", crate::ROOM_VOICE_UDP_PORT);
        let sock = UdpSocket::bind(&bind_addr)
            .or_else(|_| UdpSocket::bind("0.0.0.0:0"))?;
        let _ = sock.set_read_timeout(Some(Duration::from_millis(80)));
        let sock_arc = Arc::new(sock);
        *self.inner.socket.lock().unwrap() = Some(Arc::clone(&sock_arc));
        self.inner.running.store(true, Ordering::SeqCst);

        let inner = Arc::clone(&self.inner);
        std::thread::spawn(move || {
            let mut buf = [0u8; 2048];
            while inner.running.load(Ordering::SeqCst) {
                match sock_arc.recv_from(&mut buf) {
                    Ok((n, src)) => {
                        let source_ok = {
                            let allowed = inner.allowed_peers.lock().unwrap();
                            is_allowed_room_voice_source(src.ip(), &allowed)
                        };
                        if !source_ok {
                            continue;
                        }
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
                                if frame.speaking {
                                    entry.level = frame.level;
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
        self.inner.allowed_peers.lock().unwrap().clear();
    }

    pub fn update_allowed_peers(&self, peer_ips: &[String]) {
        let mut allowed = self.inner.allowed_peers.lock().unwrap();
        allowed.clear();
        for ip_s in peer_ips {
            if let Ok(ip) = ip_s.trim().parse::<IpAddr>() {
                if is_room_mesh_ip(ip) {
                    allowed.insert(ip);
                }
            }
        }
    }

    pub fn send_raw_pcm_frame(
        &self,
        peer_ips: &[String],
        display_name: &str,
        speaking: bool,
        level: u8,
        pcm_payload: &[u8],
    ) {
        self.update_allowed_peers(peer_ips);
        if !self.inner.running.load(Ordering::SeqCst) {
            return;
        }
        let Some(sock) = self.inner.socket.lock().unwrap().clone() else {
            return;
        };
        let chunks: Vec<&[u8]> = if pcm_payload.is_empty() {
            let mut last_ka = self.inner.last_keepalive.lock().unwrap();
            if speaking || last_ka.elapsed() >= KEEPALIVE_INTERVAL {
                *last_ka = Instant::now();
                vec![&[]]
            } else {
                Vec::new()
            }
        } else {
            *self.inner.last_keepalive.lock().unwrap() = Instant::now();
            pcm_payload.chunks(MAX_PCM16_FRAME_BYTES).collect()
        };
        for chunk in chunks {
            let seq = self.inner.seq.fetch_add(1, Ordering::Relaxed);
            let pkt = build_packet_with_codec(
                VOICE_CODEC_PCM16_24K,
                speaking,
                seq,
                if speaking { level } else { 0 },
                display_name,
                chunk,
            );
            for ip in peer_ips {
                let clean = ip.trim();
                if clean.is_empty() {
                    continue;
                }
                if let Ok(parsed_ip) = clean.parse::<IpAddr>() {
                    if is_room_mesh_ip(parsed_ip) {
                        let addr = SocketAddr::new(parsed_ip, crate::ROOM_VOICE_UDP_PORT);
                        let _ = sock.send_to(&pkt, addr);
                    }
                }
            }
        }
    }

    pub fn drain_rx_frames(&self) -> Vec<VoiceRxFrame> {
        let mut q = self.inner.rx_queue.lock().unwrap();
        q.drain(..).collect()
    }

    pub fn send_frames_and_poll_codec(
        &self,
        peer_ips: &[String],
        display_name: &str,
        speaking: bool,
        level: u8,
        codec: u8,
        frames_b64: &[String],
    ) -> (Vec<VoiceRxFrame>, VoiceStatusSnapshot) {
        let effective_codec = if codec == VOICE_CODEC_PCM16_24K {
            VOICE_CODEC_PCM16_24K
        } else {
            VOICE_CODEC_ULAW_16K
        };
        let max_chunk = if effective_codec == VOICE_CODEC_PCM16_24K {
            MAX_PCM16_FRAME_BYTES
        } else {
            MAX_ULAW_FRAME_BYTES
        };

        {
            let mut allowed = self.inner.allowed_peers.lock().unwrap();
            allowed.clear();
            for ip_s in peer_ips {
                if let Ok(ip) = ip_s.trim().parse::<IpAddr>() {
                    if is_room_mesh_ip(ip) {
                        allowed.insert(ip);
                    }
                }
            }
        }
        if !self.inner.running.load(Ordering::SeqCst) {
            // Do not auto-restart voice from an in-flight TX poll after explicit stop().
            return (Vec::new(), self.status());
        }
        let sock_opt = self.inner.socket.lock().unwrap().clone();
        if let Some(sock) = sock_opt {
            let mut send_list: Vec<(bool, Vec<u8>)> = Vec::new();
            for b64 in frames_b64 {
                if let Ok(raw) = base64::engine::general_purpose::STANDARD.decode(b64.trim()) {
                    if !raw.is_empty() {
                        // Chunk strictly to stay well below EasyTier MTU 1360 (never trigger IPv4 fragmentation)
                        for chunk in raw.chunks(max_chunk) {
                            send_list.push((speaking, chunk.to_vec()));
                        }
                    }
                }
            }
            if send_list.is_empty() {
                if speaking {
                    send_list.push((true, Vec::new()));
                } else {
                    // Periodic silent UDP 28445 keepalive punches stateful Windows Defender Firewall
                    // even when this peer is muted, so incoming voice from friends always arrives!
                    let mut last_ka = self.inner.last_keepalive.lock().unwrap();
                    if last_ka.elapsed() >= KEEPALIVE_INTERVAL {
                        *last_ka = Instant::now();
                        send_list.push((false, Vec::new()));
                    }
                }
            } else {
                *self.inner.last_keepalive.lock().unwrap() = Instant::now();
            }

            for (pkt_speaking, payload) in send_list {
                let seq = self.inner.seq.fetch_add(1, Ordering::Relaxed);
                let pkt = build_packet_with_codec(
                    effective_codec,
                    pkt_speaking,
                    seq,
                    if pkt_speaking { level } else { 0 },
                    display_name,
                    &payload,
                );
                for ip in peer_ips {
                    let clean = ip.trim();
                    if clean.is_empty() {
                        continue;
                    }
                    if let Ok(parsed_ip) = clean.parse::<IpAddr>() {
                        if !is_room_mesh_ip(parsed_ip) {
                            continue;
                        }
                        let addr = SocketAddr::new(parsed_ip, crate::ROOM_VOICE_UDP_PORT);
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
            muted: false,
            self_speaking: false,
            self_level: 0,
            mic_error: String::new(),
        }
    }
}

/// Legacy v1 packet builder (16kHz mono G.711 μ-law).
pub fn build_packet(speaking: bool, seq: u16, level: u8, display_name: &str, ulaw_payload: &[u8]) -> Vec<u8> {
    build_packet_with_codec(VOICE_CODEC_ULAW_16K, speaking, seq, level, display_name, ulaw_payload)
}

/// Unified v1 (16kHz μ-law) / v2 (24kHz 16-bit LE PCM HD Voice) packet builder.
pub fn build_packet_with_codec(
    codec: u8,
    speaking: bool,
    seq: u16,
    level: u8,
    display_name: &str,
    payload: &[u8],
) -> Vec<u8> {
    let ver = if codec == VOICE_CODEC_PCM16_24K {
        VOICE_CODEC_PCM16_24K
    } else {
        VOICE_CODEC_ULAW_16K
    };
    let mut name_bytes = display_name.as_bytes();
    if name_bytes.len() > 48 {
        name_bytes = &name_bytes[..48];
    }
    let mut pkt = Vec::with_capacity(10 + name_bytes.len() + payload.len());
    pkt.extend_from_slice(MAGIC);
    pkt.push(ver);
    pkt.push(if speaking { 1 } else { 0 });
    pkt.extend_from_slice(&seq.to_le_bytes());
    pkt.push(level);
    pkt.push(name_bytes.len() as u8);
    pkt.extend_from_slice(name_bytes);
    pkt.extend_from_slice(payload);
    pkt
}

pub fn parse_packet(buf: &[u8], src: SocketAddr) -> Option<VoiceRxFrame> {
    if buf.len() < 10 || &buf[0..4] != MAGIC {
        return None;
    }
    let codec = buf[4];
    let sample_rate = match codec {
        VOICE_CODEC_ULAW_16K => 16_000,
        VOICE_CODEC_PCM16_24K => 24_000,
        _ => return None,
    };
    let speaking = (buf[5] & 1) != 0;
    let level = buf[8];
    let name_len = buf[9] as usize;
    if buf.len() < 10 + name_len {
        return None;
    }
    let name = String::from_utf8_lossy(&buf[10..10 + name_len]).into_owned();
    let payload = &buf[10 + name_len..];
    if codec == VOICE_CODEC_PCM16_24K && payload.len() % 2 != 0 {
        return None;
    }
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
        codec,
        sample_rate,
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
        assert_eq!(parsed.codec, VOICE_CODEC_ULAW_16K);
        assert_eq!(parsed.sample_rate, 16_000);
        assert_eq!(
            base64::engine::general_purpose::STANDARD.decode(&parsed.b64).unwrap(),
            payload
        );

        // v2 HD 24kHz 16-bit LE PCM packet (20ms = 960 bytes, strictly < 1332B EasyTier MTU!)
        let pcm24k = vec![0x34u8; 960];
        let pkt2 = build_packet_with_codec(VOICE_CODEC_PCM16_24K, true, 43, 195, "Bob", &pcm24k);
        assert!(pkt2.len() < 1200, "v2 HD voice packet must never exceed EasyTier TUN MTU 1360");
        let parsed2 = parse_packet(&pkt2, src).unwrap();
        assert_eq!(parsed2.codec, VOICE_CODEC_PCM16_24K);
        assert_eq!(parsed2.sample_rate, 24_000);
        assert_eq!(parsed2.name, "Bob");
        assert!(parsed2.speaking);
        assert_eq!(
            base64::engine::general_purpose::STANDARD.decode(&parsed2.b64).unwrap(),
            pcm24k
        );

        // Silent firewall-punch keepalive packet must NOT set speaking=true
        let ka = build_packet_with_codec(VOICE_CODEC_PCM16_24K, false, 44, 0, "Bob", &[]);
        let parsed_ka = parse_packet(&ka, src).unwrap();
        assert!(!parsed_ka.speaking);
        assert!(parsed_ka.b64.is_empty());
    }

    #[test]
    fn room_voice_rejects_lan_wan_and_non_member_sources() {
        let mut allowed = HashSet::new();
        allowed.insert("10.100.1.2".parse::<IpAddr>().unwrap());
        allowed.insert("10.100.1.3".parse::<IpAddr>().unwrap());

        assert!(is_allowed_room_voice_source("10.100.1.2".parse().unwrap(), &allowed));
        assert!(!is_allowed_room_voice_source("10.100.1.9".parse().unwrap(), &allowed));
        assert!(!is_allowed_room_voice_source("10.99.0.1".parse().unwrap(), &allowed));
        assert!(!is_allowed_room_voice_source("192.168.1.5".parse().unwrap(), &allowed));
        assert!(!is_allowed_room_voice_source("127.0.0.1".parse().unwrap(), &allowed));
        assert!(!is_allowed_room_voice_source("8.8.8.8".parse().unwrap(), &allowed));
    }
}
