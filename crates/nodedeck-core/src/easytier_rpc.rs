//! Zero-dependency native TCP RPC client for EasyTier (`easytier-core` RPC portal).
//!
//! Replaces spawning `easytier-cli -o json peer` + `easytier-cli -o json route` on every
//! poll cycle with direct uncompressed protobuf-framed TCP RPC against `127.0.0.1:15888`
//! (or a custom room portal such as `127.0.0.1:15889`). This eliminates `easytier-cli.exe`
//! from desktop bundles and removes repetitive `CreateProcess` churn on Windows.

use std::collections::{BTreeMap, HashMap};
use std::io::{Read, Write};
use std::net::{Ipv4Addr, SocketAddr, TcpStream, ToSocketAddrs};
use std::time::Duration;

use crate::mesh::MeshPeerTransport;

pub const DEFAULT_EASYTIER_RPC_PORTAL: &str = "127.0.0.1:15888";

const IO_TIMEOUT: Duration = Duration::from_millis(800);
const MAX_FRAME_BYTES: usize = 4 * 1024 * 1024;
const MAX_PIECES: u32 = 256;

/// Queries a running `easytier-core` RPC portal directly over loopback TCP and returns
/// live peer transport records equivalent to `easytier-cli -o json peer` + `route`.
///
/// Returns `None` if the portal is unreachable or does not speak the expected EasyTier v2
/// RPC protocol (allowing callers to optionally fall back if needed).
pub fn fetch_live_peer_transports_rpc(rpc_portal: Option<&str>) -> Option<Vec<MeshPeerTransport>> {
    let portal = rpc_portal
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(DEFAULT_EASYTIER_RPC_PORTAL);
    let addr = resolve_portal_addr(portal)?;
    let mut stream = TcpStream::connect_timeout(&addr, IO_TIMEOUT).ok()?;
    let _ = stream.set_read_timeout(Some(IO_TIMEOUT));
    let _ = stream.set_write_timeout(Some(IO_TIMEOUT));
    let _ = stream.set_nodelay(true);

    // 1. WebClientService::ListInstance (method 5) -> instance UUID
    // Request body: field 3 (timeout_ms) = 5000 (varint 0x88 0x27)
    let list_inst_resp = rpc_call(&mut stream, 1, "WebClientService", 5, &[0x18, 0x88, 0x27])?;
    let inst_uuid = extract_first_instance_uuid(&list_inst_resp)?;

    // Build PeerManageRpc request: field 2 = InstanceIdWrapper { field 1 = Uuid { ... } }, field 3 = 5000
    let mut req_body = Vec::with_capacity(inst_uuid.len() + 16);
    let inst_inner = pb_ld(1, &pb_ld(1, &inst_uuid));
    req_body.extend_from_slice(&pb_ld(2, &inst_inner));
    req_body.extend_from_slice(&[0x18, 0x88, 0x27]);

    // 2. PeerManageRpc::ListPeer (method 1)
    let peer_resp = rpc_call(&mut stream, 2, "PeerManageRpc", 1, &req_body)?;
    // 3. PeerManageRpc::ListRoute (method 3)
    let route_resp = rpc_call(&mut stream, 3, "PeerManageRpc", 3, &req_body)?;

    let peer_conns = decode_list_peer_response(&peer_resp);
    let routes = decode_list_route_response(&route_resp);
    if routes.is_empty() && peer_conns.is_empty() {
        return Some(Vec::new());
    }

    // Build lookup maps by peer_id and hostname for relay resolution
    let mut host_by_peer_id: HashMap<u32, String> = HashMap::new();
    for r in &routes {
        if !r.hostname.is_empty() {
            host_by_peer_id.insert(r.peer_id, r.hostname.clone());
        }
    }

    let mut proto_by_host: HashMap<String, String> = HashMap::new();
    let mut loss_by_host: HashMap<String, f64> = HashMap::new();
    for r in &routes {
        if let Some(conn) = peer_conns.get(&r.peer_id) {
            let hkey = r.hostname.to_lowercase();
            if !hkey.is_empty() {
                if !conn.tunnel_proto.is_empty() {
                    proto_by_host.insert(hkey.clone(), conn.tunnel_proto.clone());
                }
                if let Some(loss) = conn.loss_rate_pct {
                    loss_by_host.insert(hkey, loss);
                }
            }
        }
    }

    let mut out = Vec::with_capacity(routes.len());
    for r in &routes {
        if r.cost == 0 {
            continue;
        }
        let ipv4 = r.ipv4.clone();
        let hostname = r.hostname.clone();
        if ipv4.is_empty() && hostname.is_empty() {
            continue;
        }

        let is_p2p = r.cost <= 1;
        let hop_count: u8 = if is_p2p {
            1
        } else {
            r.cost.clamp(2, 255) as u8
        };
        let conn = peer_conns.get(&r.peer_id);

        let relay_via = if !is_p2p && r.next_hop_peer_id != 0 && r.next_hop_peer_id != r.peer_id {
            host_by_peer_id
                .get(&r.next_hop_peer_id)
                .cloned()
                .unwrap_or_default()
        } else {
            String::new()
        };

        let mut proto = conn.map(|c| c.tunnel_proto.clone()).unwrap_or_default();
        if !is_p2p && proto.is_empty() {
            if !relay_via.is_empty() {
                if let Some(hp) = proto_by_host.get(&relay_via.to_lowercase()) {
                    proto = hp.clone();
                }
            }
            if proto.is_empty() {
                if let Some((_, sp)) = proto_by_host
                    .iter()
                    .find(|(k, _)| k.contains("seed") || k.contains("public"))
                {
                    proto = sp.clone();
                }
            }
        }

        let latency_ms = conn
            .and_then(|c| c.latency_ms)
            .or_else(|| (r.path_latency_ms > 0).then_some(r.path_latency_ms as f64));

        let mut loss_rate_pct = conn.and_then(|c| c.loss_rate_pct).or(Some(0.0));
        if !is_p2p && loss_rate_pct.unwrap_or(0.0) == 0.0 && !relay_via.is_empty() {
            if let Some(&hop_loss) = loss_by_host.get(&relay_via.to_lowercase()) {
                if hop_loss > 0.0 {
                    loss_rate_pct = Some(hop_loss);
                }
            }
        }

        out.push(MeshPeerTransport {
            ipv4,
            hostname,
            is_p2p,
            hop_count,
            tunnel_proto: proto,
            relay_via,
            latency_ms,
            loss_rate_pct,
        });
    }

    Some(out)
}

fn resolve_portal_addr(portal: &str) -> Option<SocketAddr> {
    let trimmed = portal
        .trim()
        .trim_start_matches("tcp://")
        .trim_start_matches("http://");
    if let Ok(sa) = trimmed.parse::<SocketAddr>() {
        return Some(sa);
    }
    trimmed.to_socket_addrs().ok()?.next()
}

fn rpc_call(
    stream: &mut TcpStream,
    txn_id: u64,
    service: &str,
    method_idx: u64,
    body: &[u8],
) -> Option<Vec<u8>> {
    // RpcDescriptor: f2=domain_name, f3=proto_name, f4=method_index
    let mut desc = Vec::new();
    desc.extend_from_slice(&pb_ld(2, service.as_bytes()));
    desc.extend_from_slice(&pb_ld(3, service.as_bytes()));
    desc.extend_from_slice(&pb_vi(4, method_idx));

    // RpcPacket: f1=from_peer(1), f2=to_peer(1), f3=txn_id, f4=desc, f5=body,
    // f6=is_request(1), f7=total_pieces(1), f10=compression_info(algo=NONE(1), accepted=NONE(1))
    let mut pkt = Vec::with_capacity(body.len() + desc.len() + 32);
    pkt.extend_from_slice(&pb_vi(1, 1));
    pkt.extend_from_slice(&pb_vi(2, 1));
    pkt.extend_from_slice(&pb_vi(3, txn_id));
    pkt.extend_from_slice(&pb_ld(4, &desc));
    pkt.extend_from_slice(&pb_ld(5, body));
    pkt.extend_from_slice(&pb_vi(6, 1));
    pkt.extend_from_slice(&pb_vi(7, 1));
    // compression_info: field 10 = { field 1 (algo) = 1 (NONE), field 2 (accepted) = 1 (NONE) }
    pkt.extend_from_slice(&[0x52, 0x04, 0x08, 0x01, 0x10, 0x01]);

    // 20-byte frame header: [total_len][1][1][8(req)][1][pkt_len]
    let pkt_len = u32::try_from(pkt.len()).ok()?;
    let total_len = pkt_len.checked_add(16)?;
    let mut hdr = [0u8; 20];
    hdr[0..4].copy_from_slice(&total_len.to_le_bytes());
    hdr[4..8].copy_from_slice(&1u32.to_le_bytes());
    hdr[8..12].copy_from_slice(&1u32.to_le_bytes());
    hdr[12..14].copy_from_slice(&8u16.to_le_bytes());
    hdr[14..16].copy_from_slice(&1u16.to_le_bytes());
    hdr[16..20].copy_from_slice(&pkt_len.to_le_bytes());

    stream.write_all(&hdr).ok()?;
    stream.write_all(&pkt).ok()?;
    stream.flush().ok()?;

    // Read possibly multi-piece response frames for this transaction
    let mut pieces: BTreeMap<u32, Vec<u8>> = BTreeMap::new();
    let mut total_pieces: u32 = 1;

    while (pieces.len() as u32) < total_pieces {
        let mut len_buf = [0u8; 4];
        stream.read_exact(&mut len_buf).ok()?;
        let frame_len = u32::from_le_bytes(len_buf) as usize;
        if frame_len < 16 || frame_len > MAX_FRAME_BYTES {
            return None;
        }
        let mut frame = vec![0u8; frame_len];
        stream.read_exact(&mut frame).ok()?;

        let pb_slice = &frame[16..];
        let mut piece_idx: u32 = 0;
        let mut piece_total: u32 = 1;
        let mut piece_body: Option<&[u8]> = None;
        let mut resp_txn: Option<u64> = None;

        for (fn_num, val) in PbIter::new(pb_slice) {
            match (fn_num, val) {
                (3, PbVal::Varint(v)) => resp_txn = Some(v),
                (5, PbVal::Bytes(b)) => piece_body = Some(b),
                (7, PbVal::Varint(v)) => piece_total = (v as u32).clamp(1, MAX_PIECES),
                (8, PbVal::Varint(v)) => piece_idx = v as u32,
                _ => {}
            }
        }
        if let Some(rt) = resp_txn {
            if rt != txn_id {
                continue;
            }
        }
        total_pieces = piece_total;
        pieces.insert(piece_idx, piece_body.unwrap_or(&[]).to_vec());
    }

    let mut out = Vec::new();
    for (_, part) in pieces {
        out.extend_from_slice(&part);
    }
    Some(out)
}

fn extract_first_instance_uuid(resp: &[u8]) -> Option<Vec<u8>> {
    // RpcResponse { field 1 = ListInstanceResponse { field 1 = Uuid } }
    let inner = first_bytes_field(resp, 1)?;
    let uuid_bytes = first_bytes_field(inner, 1)?;
    if uuid_bytes.is_empty() {
        return None;
    }
    Some(uuid_bytes.to_vec())
}

#[derive(Debug, Default)]
struct DecodedPeerConn {
    tunnel_proto: String,
    latency_ms: Option<f64>,
    loss_rate_pct: Option<f64>,
}

fn decode_list_peer_response(resp: &[u8]) -> HashMap<u32, DecodedPeerConn> {
    let mut map = HashMap::new();
    let Some(payload) = first_bytes_field(resp, 1) else {
        return map;
    };
    for (fn_num, val) in PbIter::new(payload) {
        if fn_num != 1 {
            continue;
        }
        let PbVal::Bytes(peer_msg) = val else {
            continue;
        };
        let mut peer_id: u32 = 0;
        let mut best_conn: Option<DecodedPeerConn> = None;

        for (pf, pv) in PbIter::new(peer_msg) {
            match (pf, pv) {
                (1, PbVal::Varint(v)) => peer_id = v as u32,
                (2, PbVal::Bytes(conn_msg)) => {
                    let parsed = decode_peer_conn_info(conn_msg);
                    let replace = match (&best_conn, parsed.latency_ms) {
                        (None, _) => true,
                        (Some(cur), Some(new_lat)) => cur
                            .latency_ms
                            .map(|cl| new_lat < cl)
                            .unwrap_or(true),
                        _ => false,
                    };
                    if replace {
                        best_conn = Some(parsed);
                    }
                }
                _ => {}
            }
        }
        if peer_id != 0 {
            if let Some(c) = best_conn {
                map.insert(peer_id, c);
            }
        }
    }
    map
}

fn decode_peer_conn_info(buf: &[u8]) -> DecodedPeerConn {
    let mut out = DecodedPeerConn::default();
    for (fn_num, val) in PbIter::new(buf) {
        match (fn_num, val) {
            // f5: TunnelInfo { f1: tunnel_type (string) }
            (5, PbVal::Bytes(tunnel_msg)) => {
                if let Some(t) = first_bytes_field(tunnel_msg, 1) {
                    if let Ok(s) = std::str::from_utf8(t) {
                        let s = s.trim().to_ascii_lowercase();
                        if !s.is_empty() && s != "-" {
                            out.tunnel_proto = s;
                        }
                    }
                }
            }
            // f6: PeerConnStats { f5: latency_us }
            (6, PbVal::Bytes(stats_msg)) => {
                for (sf, sv) in PbIter::new(stats_msg) {
                    if sf == 5 {
                        if let PbVal::Varint(us) = sv {
                            if us > 0 {
                                // Round to 2 decimals matching easytier-cli display
                                let ms = ((us as f64) / 10.0).round() / 100.0;
                                out.latency_ms = Some(ms);
                            }
                        }
                    }
                }
            }
            // f7: loss_rate (f32 in 0.0..=1.0)
            (7, PbVal::Fixed32(bits)) => {
                let rate = f32::from_bits(bits);
                if rate.is_finite() && rate >= 0.0 {
                    out.loss_rate_pct = Some((((rate as f64) * 1000.0).round()) / 10.0);
                }
            }
            _ => {}
        }
    }
    out
}

#[derive(Debug, Default)]
struct DecodedRoute {
    peer_id: u32,
    ipv4: String,
    next_hop_peer_id: u32,
    cost: i32,
    hostname: String,
    path_latency_ms: i32,
}

fn decode_list_route_response(resp: &[u8]) -> Vec<DecodedRoute> {
    let mut routes = Vec::new();
    let Some(payload) = first_bytes_field(resp, 1) else {
        return routes;
    };
    for (fn_num, val) in PbIter::new(payload) {
        if fn_num != 1 {
            continue;
        }
        let PbVal::Bytes(rt_msg) = val else {
            continue;
        };
        let mut rt = DecodedRoute::default();
        for (rf, rv) in PbIter::new(rt_msg) {
            match (rf, rv) {
                (1, PbVal::Varint(v)) => rt.peer_id = v as u32,
                // f2: Ipv4Inet { f1: Ipv4Addr { f1: u32 } }
                (2, PbVal::Bytes(inet_msg)) => {
                    if let Some(addr_msg) = first_bytes_field(inet_msg, 1) {
                        for (af, av) in PbIter::new(addr_msg) {
                            if af == 1 {
                                if let PbVal::Varint(ip_u32) = av {
                                    if ip_u32 != 0 {
                                        rt.ipv4 = Ipv4Addr::from(ip_u32 as u32).to_string();
                                    }
                                }
                            }
                        }
                    }
                }
                (3, PbVal::Varint(v)) => rt.next_hop_peer_id = v as u32,
                (4, PbVal::Varint(v)) => rt.cost = v as i32,
                (6, PbVal::Bytes(b)) => {
                    if let Ok(s) = std::str::from_utf8(b) {
                        rt.hostname = s.trim().to_string();
                    }
                }
                (11, PbVal::Varint(v)) => rt.path_latency_ms = v as i32,
                _ => {}
            }
        }
        routes.push(rt);
    }
    routes
}

// ---- Minimal Protobuf Wire Codec (zero external dependencies) ----

fn pb_varint(mut v: u64, out: &mut Vec<u8>) {
    while v >= 0x80 {
        out.push(((v as u8) & 0x7f) | 0x80);
        v >>= 7;
    }
    out.push(v as u8);
}

fn pb_vi(field: u32, val: u64) -> Vec<u8> {
    let mut out = Vec::with_capacity(12);
    pb_varint(((field as u64) << 3) | 0, &mut out);
    pb_varint(val, &mut out);
    out
}

fn pb_ld(field: u32, data: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(data.len() + 10);
    pb_varint(((field as u64) << 3) | 2, &mut out);
    pb_varint(data.len() as u64, &mut out);
    out.extend_from_slice(data);
    out
}

enum PbVal<'a> {
    Varint(u64),
    #[allow(dead_code)]
    Fixed64(u64),
    Bytes(&'a [u8]),
    Fixed32(u32),
}

struct PbIter<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> PbIter<'a> {
    fn new(buf: &'a [u8]) -> Self {
        Self { buf, pos: 0 }
    }

    fn read_varint(&mut self) -> Option<u64> {
        let mut val: u64 = 0;
        let mut shift = 0u32;
        while self.pos < self.buf.len() && shift < 64 {
            let b = self.buf[self.pos];
            self.pos += 1;
            val |= ((b & 0x7f) as u64) << shift;
            if (b & 0x80) == 0 {
                return Some(val);
            }
            shift += 7;
        }
        None
    }
}

impl<'a> Iterator for PbIter<'a> {
    type Item = (u32, PbVal<'a>);

    fn next(&mut self) -> Option<Self::Item> {
        if self.pos >= self.buf.len() {
            return None;
        }
        let tag = self.read_varint()?;
        let field_num = (tag >> 3) as u32;
        let wire_type = (tag & 7) as u8;
        match wire_type {
            0 => Some((field_num, PbVal::Varint(self.read_varint()?))),
            1 => {
                if self.pos + 8 > self.buf.len() {
                    return None;
                }
                let arr: [u8; 8] = self.buf[self.pos..self.pos + 8].try_into().ok()?;
                self.pos += 8;
                Some((field_num, PbVal::Fixed64(u64::from_le_bytes(arr))))
            }
            2 => {
                let len = self.read_varint()? as usize;
                if self.pos.checked_add(len)? > self.buf.len() {
                    return None;
                }
                let slice = &self.buf[self.pos..self.pos + len];
                self.pos += len;
                Some((field_num, PbVal::Bytes(slice)))
            }
            5 => {
                if self.pos + 4 > self.buf.len() {
                    return None;
                }
                let arr: [u8; 4] = self.buf[self.pos..self.pos + 4].try_into().ok()?;
                self.pos += 4;
                Some((field_num, PbVal::Fixed32(u32::from_le_bytes(arr))))
            }
            _ => None,
        }
    }
}

fn first_bytes_field(buf: &[u8], target: u32) -> Option<&[u8]> {
    for (fn_num, val) in PbIter::new(buf) {
        if fn_num == target {
            if let PbVal::Bytes(b) = val {
                return Some(b);
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pb_roundtrip_varint_and_bytes() {
        let mut buf = Vec::new();
        buf.extend_from_slice(&pb_vi(1, 300));
        buf.extend_from_slice(&pb_ld(2, b"udp"));
        let items: Vec<_> = PbIter::new(&buf).collect();
        assert_eq!(items.len(), 2);
        assert_eq!(items[0].0, 1);
        assert!(matches!(items[0].1, PbVal::Varint(300)));
        assert_eq!(items[1].0, 2);
        assert!(matches!(items[1].1, PbVal::Bytes(b"udp")));
    }

    #[test]
    fn decode_route_extracts_ipv4_and_cost() {
        // Build Route: f1=42, f2={f1={f1=10.99.0.8}}, f3=42, f4=1, f6="peerA", f11=5
        let ip_u32 = u32::from(Ipv4Addr::new(10, 99, 0, 8)) as u64;
        let inet = pb_ld(1, &pb_vi(1, ip_u32));
        let mut rt = Vec::new();
        rt.extend_from_slice(&pb_vi(1, 42));
        rt.extend_from_slice(&pb_ld(2, &inet));
        rt.extend_from_slice(&pb_vi(3, 42));
        rt.extend_from_slice(&pb_vi(4, 1));
        rt.extend_from_slice(&pb_ld(6, b"peerA"));
        rt.extend_from_slice(&pb_vi(11, 5));
        let resp = pb_ld(1, &pb_ld(1, &rt));

        let routes = decode_list_route_response(&resp);
        assert_eq!(routes.len(), 1);
        assert_eq!(routes[0].peer_id, 42);
        assert_eq!(routes[0].ipv4, "10.99.0.8");
        assert_eq!(routes[0].hostname, "peerA");
        assert_eq!(routes[0].cost, 1);
        assert_eq!(routes[0].path_latency_ms, 5);
    }

    #[test]
    fn live_rpc_matches_local_easytier_when_running() {
        if let Some(peers) = fetch_live_peer_transports_rpc(None) {
            eprintln!("LIVE EASYTIER DIRECT RPC PEERS ({}):", peers.len());
            for p in &peers {
                eprintln!(
                    "  ip={} host={} p2p={} hops={} proto={} lat={:?} loss={:?} via={}",
                    p.ipv4, p.hostname, p.is_p2p, p.hop_count, p.tunnel_proto, p.latency_ms, p.loss_rate_pct, p.relay_via
                );
            }
            assert!(!peers.is_empty());
        }
    }
}
