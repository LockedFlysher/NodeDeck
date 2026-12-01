#!/usr/bin/env python3
"""
Patches EasyTier v2.6.4 for high-throughput, low-latency Moonlight/Sunshine UDP streaming
in No-TUN (`[[port_forward]]` + `use_smoltcp`) mode on iOS / LiveContainer.

Root cause fixed:
- Upstream EasyTier `socks5.rs` initializes `Socks5ServerNet` with `BufferSize::default()`
  for UDP (`udp_rx_size: 8192`, `udp_rx_meta_size: 32`), which holds at most ~7 video RTP
  packets and silently drops 90%+ of every IDR keyframe burst, causing Moonlight `-101`
  (`ML_ERROR_NO_VIDEO_FRAME`) and multi-second stalls.
- This patch:
  1. Adds a direct zero-copy UDP RX fast path (`udp_fast_rx`) in `Socks5Server` that delivers
     non-fragmented UDP port-forward payloads directly via `local_sock.try_send_to(...)`,
     bypassing smoltcp, channel hops, and per-packet heap allocations entirely.
  2. Upgrades smoltcp fallback UDP/TCP ring buffers (`udp_rx_size: 4 MB`, `udp_rx_meta_size: 4096`,
     `udp_tx_size: 512 KB`, `udp_tx_meta_size: 512`, `tcp_rx/tx_size: 512 KB`) and mpsc channels
     (`1024 -> 4096`, `ChannelDevice 1000 -> 4096`).
  3. Reuses 8 KB buffers outside packet loops in `add_udp_port_forward`.
  4. Tunes `SO_RCVBUF` / `SO_SNDBUF` up to 2 MB on UDP sockets in `tunnel/common.rs` and
     `tunnel/udp.rs` to eliminate kernel UDP bursts drops on iOS.
"""
import pathlib
import sys


def replace_once(path: pathlib.Path, old: str, new: str, label: str) -> None:
    text = path.read_text(encoding="utf-8")
    if new in text:
        print(f"  [already applied] {path.name}: {label}")
        return
    if old not in text:
        raise RuntimeError(f"Patch target not found in {path}: {label}")
    count = text.count(old)
    if count != 1:
        raise RuntimeError(f"Expected 1 occurrence in {path} for {label}, found {count}")
    path.write_text(text.replace(old, new, 1), encoding="utf-8")
    print(f"  [patched] {path.name}: {label}")


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit(f"Usage: {sys.argv[0]} <easytier-repo-root>")

    root = pathlib.Path(sys.argv[1])
    socks5 = root / "easytier/src/gateway/socks5.rs"
    ch_dev = root / "easytier/src/gateway/tokio_smoltcp/channel_device.rs"
    dev_rs = root / "easytier/src/gateway/tokio_smoltcp/device.rs"
    common_rs = root / "easytier/src/tunnel/common.rs"
    udp_rs = root / "easytier/src/tunnel/udp.rs"

    # 1. socks5.rs: upgrade BufferSize (8 KB -> 4 MB UDP RX)
    replace_once(
        socks5,
        """                Some(BufferSize {
                    tcp_rx_size: 1024 * 128,
                    tcp_tx_size: 1024 * 128,
                    ..Default::default()
                }),""",
        """                Some(BufferSize {
                    tcp_rx_size: 1024 * 512,
                    tcp_tx_size: 1024 * 512,
                    udp_rx_size: 1024 * 1024 * 4,
                    udp_tx_size: 1024 * 512,
                    udp_rx_meta_size: 4096,
                    udp_tx_meta_size: 512,
                }),""",
        "upgrade smoltcp UDP/TCP buffer sizes",
    )

    # 2. socks5.rs: add udp_fast_rx field to Socks5Server
    replace_once(
        socks5,
        """    udp_client_map: Arc<DashMap<UdpClientKey, Arc<UdpClientInfo>>>,
    udp_forward_task: Arc<DashMap<UdpClientKey, AbortOnDropHandle<()>>>,""",
        """    udp_client_map: Arc<DashMap<UdpClientKey, Arc<UdpClientInfo>>>,
    udp_forward_task: Arc<DashMap<UdpClientKey, AbortOnDropHandle<()>>>,
    udp_fast_rx: Arc<DashMap<Socks5Entry, (Arc<UdpSocket>, SocketAddr)>>,""",
        "add udp_fast_rx field",
    )

    # 3. socks5.rs: zero-copy direct UDP fast path in try_process_packet_from_peer
    replace_once(
        socks5,
        """                let Some(udp_packet) = UdpPacket::new(ipv4.payload()) else {
                    return Some(packet);
                };
                Socks5Entry {
                    dst: SocketAddr::new(ipv4.get_source().into(), udp_packet.get_source()),
                    src: SocketAddr::new(
                        ipv4.get_destination().into(),
                        udp_packet.get_destination(),
                    ),
                    entry_type: UDP_ENTRY,
                }""",
        """                let Some(udp_packet) = UdpPacket::new(ipv4.payload()) else {
                    return Some(packet);
                };
                let entry_key = Socks5Entry {
                    dst: SocketAddr::new(ipv4.get_source().into(), udp_packet.get_source()),
                    src: SocketAddr::new(
                        ipv4.get_destination().into(),
                        udp_packet.get_destination(),
                    ),
                    entry_type: UDP_ENTRY,
                };
                if let Some(fast) = self.udp_fast_rx.get(&entry_key) {
                    let udp_len = usize::from(udp_packet.get_length());
                    if udp_len >= 8 && udp_len <= ipv4.payload().len() {
                        let (ref local_sock, client_addr) = *fast;
                        if local_sock.try_send_to(&ipv4.payload()[8..udp_len], client_addr).is_ok() {
                            return None;
                        }
                    }
                }
                entry_key""",
        "direct UDP RX fast path",
    )

    # 4. socks5.rs: bump packet_sender channel capacity + initialize udp_fast_rx
    replace_once(
        socks5,
        """        let (packet_sender, packet_recv) = mpsc::channel(1024);""",
        """        let (packet_sender, packet_recv) = mpsc::channel(4096);""",
        "bump packet_sender channel to 4096",
    )
    replace_once(
        socks5,
        """            udp_client_map: Arc::new(DashMap::new()),
            udp_forward_task: Arc::new(DashMap::new()),""",
        """            udp_client_map: Arc::new(DashMap::new()),
            udp_forward_task: Arc::new(DashMap::new()),
            udp_fast_rx: Arc::new(DashMap::new()),""",
        "initialize udp_fast_rx",
    )

    # 5. socks5.rs: clear udp_fast_rx on IPv4 change in run_net_update_task
    replace_once(
        socks5,
        """        let udp_client_map = self.udp_client_map.clone();
        let cancel_tokens = self.cancel_tokens.clone();""",
        """        let udp_client_map = self.udp_client_map.clone();
        let udp_fast_rx = self.udp_fast_rx.clone();
        let cancel_tokens = self.cancel_tokens.clone();""",
        "clone udp_fast_rx into run_net_update_task",
    )
    replace_once(
        socks5,
        """                    udp_client_map.clear();""",
        """                    udp_client_map.clear();
                    udp_fast_rx.clear();""",
        "clear udp_fast_rx on IPv4 change",
    )

    # 6. socks5.rs: populate udp_fast_rx & reuse buffers in add_udp_port_forward
    replace_once(
        socks5,
        """        let udp_client_map = self.udp_client_map.clone();
        let udp_forward_task = self.udp_forward_task.clone();
        let cancel_token = CancellationToken::new();
        self.cancel_tokens
            .insert(cfg.clone(), cancel_token.clone().drop_guard());

        self.tasks.lock().unwrap().spawn(async move {
            loop {
                // we set the max buffer size of smoltcp to 8192, so we need to use a buffer size that is less than 8192 here.
                let mut buf = vec![0u8; 8192];""",
        """        let udp_client_map = self.udp_client_map.clone();
        let udp_forward_task = self.udp_forward_task.clone();
        let udp_fast_rx = self.udp_fast_rx.clone();
        let cancel_token = CancellationToken::new();
        self.cancel_tokens
            .insert(cfg.clone(), cancel_token.clone().drop_guard());

        self.tasks.lock().unwrap().spawn(async move {
            let mut buf = vec![0u8; 8192];
            loop {""",
        "reuse TX buffer and clone udp_fast_rx in add_udp_port_forward",
    )

    replace_once(
        socks5,
        """                        let socks_udp = Arc::new(sokcs_udp);
                        entries.insert(
                            client_info.entry_key.clone(),
                            Socks5EntryData::Udp((socks_udp.clone(), udp_client_key.clone())),
                        );
                        entry_count.fetch_add(1, Ordering::Relaxed);

                        let socks = socket.clone();
                        let client_addr = addr;
                        udp_forward_task.insert(
                            udp_client_key.clone(),
                            AbortOnDropHandle::new(tokio::spawn(async move {
                                loop {
                                    let mut buf = vec![0u8; 8192];
                                    match socks_udp.recv_from(&mut buf).await {""",
        """                        let socks_udp = Arc::new(sokcs_udp);
                        udp_fast_rx.insert(
                            client_info.entry_key.clone(),
                            (socket.clone(), addr),
                        );
                        entries.insert(
                            client_info.entry_key.clone(),
                            Socks5EntryData::Udp((socks_udp.clone(), udp_client_key.clone())),
                        );
                        entry_count.fetch_add(1, Ordering::Relaxed);

                        let socks = socket.clone();
                        let client_addr = addr;
                        udp_forward_task.insert(
                            udp_client_key.clone(),
                            AbortOnDropHandle::new(tokio::spawn(async move {
                                let mut buf = vec![0u8; 8192];
                                loop {
                                    match socks_udp.recv_from(&mut buf).await {""",
        "register udp_fast_rx and reuse fallback RX buffer",
    )

    # 7. socks5.rs: clean up udp_fast_rx in 30s cleanup task
    replace_once(
        socks5,
        """        // clean up task
        let udp_client_map = self.udp_client_map.clone();
        let udp_forward_task = self.udp_forward_task.clone();
        let entries = self.entries.clone();""",
        """        // clean up task
        let udp_client_map = self.udp_client_map.clone();
        let udp_forward_task = self.udp_forward_task.clone();
        let udp_fast_rx = self.udp_fast_rx.clone();
        let entries = self.entries.clone();""",
        "clone udp_fast_rx into cleanup task",
    )
    replace_once(
        socks5,
        """                entries.retain(|_, data| match data {
                    Socks5EntryData::Udp((_, udp_client_key)) => {
                        let keep = udp_client_map.contains_key(udp_client_key);
                        if !keep {
                            entry_count.fetch_sub(1, Ordering::Relaxed);
                        }
                        keep
                    }
                    _ => true,
                });

                udp_client_map.shrink_to_fit();""",
        """                entries.retain(|k, data| match data {
                    Socks5EntryData::Udp((_, udp_client_key)) => {
                        let keep = udp_client_map.contains_key(udp_client_key);
                        if !keep {
                            entry_count.fetch_sub(1, Ordering::Relaxed);
                            udp_fast_rx.remove(k);
                        }
                        keep
                    }
                    _ => true,
                });

                udp_client_map.shrink_to_fit();
                udp_fast_rx.shrink_to_fit();""",
        "evict stale udp_fast_rx entries in cleanup task",
    )

    # 8. tokio_smoltcp/channel_device.rs: bump channel capacity 1000 -> 4096
    replace_once(
        ch_dev,
        """        let (tx1, rx1) = channel(1000);
        let (tx2, rx2) = channel(1000);""",
        """        let (tx1, rx1) = channel(4096);
        let (tx2, rx2) = channel(4096);""",
        "bump ChannelDevice queues to 4096",
    )

    # 9. tokio_smoltcp/device.rs: bump DEFAULT_MAX_BURST_SIZE 100 -> 256
    replace_once(
        dev_rs,
        """pub const DEFAULT_MAX_BURST_SIZE: usize = 100;""",
        """pub const DEFAULT_MAX_BURST_SIZE: usize = 256;""",
        "bump BufferDevice burst size to 256",
    )

    # 10. tunnel/common.rs: tune UDP socket kernel buffers up to 2 MB
    replace_once(
        common_rs,
        """impl Bindable for UdpSocket {
    const TYPE: socket2::Type = socket2::Type::DGRAM;
    const PROTOCOL: Option<socket2::Protocol> = Some(socket2::Protocol::UDP);

    fn finalize(socket: socket2::Socket) -> Result<Self, TunnelError> {
        Ok(UdpSocket::from_std(socket.into())?)
    }
}""",
        """impl Bindable for UdpSocket {
    const TYPE: socket2::Type = socket2::Type::DGRAM;
    const PROTOCOL: Option<socket2::Protocol> = Some(socket2::Protocol::UDP);

    fn finalize(socket: socket2::Socket) -> Result<Self, TunnelError> {
        for sz in [2 * 1024 * 1024, 1024 * 1024, 512 * 1024, 256 * 1024] {
            if socket.set_recv_buffer_size(sz).is_ok() {
                break;
            }
        }
        for sz in [2 * 1024 * 1024, 1024 * 1024, 512 * 1024, 256 * 1024] {
            if socket.set_send_buffer_size(sz).is_ok() {
                break;
            }
        }
        Ok(UdpSocket::from_std(socket.into())?)
    }
}""",
        "tune UDP SO_RCVBUF/SO_SNDBUF up to 2MB in Bindable::finalize",
    )

    # 11. tunnel/udp.rs: tune default-bound outbound UDP peer socket buffers too
    replace_once(
        udp_rs,
        """    async fn connect_with_default_bind(
        &self,
        addr: SocketAddr,
    ) -> Result<Box<dyn Tunnel>, super::TunnelError> {
        let socket = if addr.is_ipv4() {
            UdpSocket::bind("0.0.0.0:0").await?
        } else {
            UdpSocket::bind("[::]:0").await?
        };

        return self.try_connect_with_socket(Arc::new(socket), addr).await;
    }""",
        """    async fn connect_with_default_bind(
        &self,
        addr: SocketAddr,
    ) -> Result<Box<dyn Tunnel>, super::TunnelError> {
        let socket = if addr.is_ipv4() {
            UdpSocket::bind("0.0.0.0:0").await?
        } else {
            UdpSocket::bind("[::]:0").await?
        };
        let sref = socket2::SockRef::from(&socket);
        for sz in [2 * 1024 * 1024, 1024 * 1024, 512 * 1024, 256 * 1024] {
            if sref.set_recv_buffer_size(sz).is_ok() {
                break;
            }
        }
        for sz in [2 * 1024 * 1024, 1024 * 1024, 512 * 1024, 256 * 1024] {
            if sref.set_send_buffer_size(sz).is_ok() {
                break;
            }
        }

        return self.try_connect_with_socket(Arc::new(socket), addr).await;
    }""",
        "tune outbound UDP peer tunnel SO_RCVBUF/SO_SNDBUF up to 2MB",
    )

    print("==> EasyTier UDP streaming patch applied cleanly.")


if __name__ == "__main__":
    main()
