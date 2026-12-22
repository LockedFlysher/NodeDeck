//! Wake-on-LAN (WoL) magic packet generation, LAN MAC discovery, and ARP neighbor lookup.
//!
//! Works across Windows, Linux, and macOS with zero extra crate dependencies.

use std::collections::HashSet;
use std::net::{Ipv4Addr, SocketAddrV4, UdpSocket};
#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
use std::process::Command;

/// Parses a MAC address in `AA:BB:CC:DD:EE:FF`, `AA-BB-CC-DD-EE-FF`, or `AABBCCDDEEFF` format.
/// Rejects all-zero, broadcast (`FF:FF:FF:FF:FF:FF`), and multicast addresses (LSB of first byte = 1).
pub fn parse_mac(input: &str) -> Option<[u8; 6]> {
    let hex: String = input
        .trim()
        .chars()
        .filter(|c| *c != ':' && *c != '-' && *c != '.')
        .collect();
    if hex.len() != 12 {
        return None;
    }
    let mut out = [0u8; 6];
    for i in 0..6 {
        out[i] = u8::from_str_radix(&hex[i * 2..i * 2 + 2], 16).ok()?;
    }
    if out == [0u8; 6] || out == [0xFFu8; 6] || (out[0] & 0x01) != 0 {
        return None;
    }
    Some(out)
}

/// Formats a 6-byte MAC address as uppercase colon-separated hex (`AA:BB:CC:DD:EE:FF`).
pub fn format_mac(mac: [u8; 6]) -> String {
    format!(
        "{:02X}:{:02X}:{:02X}:{:02X}:{:02X}:{:02X}",
        mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]
    )
}

/// Builds a standard 102-byte AMD/IEEE Wake-on-LAN magic packet:
/// 6 bytes of `0xFF` followed by 16 repetitions of the target 6-byte MAC address.
pub fn build_magic_packet(mac: [u8; 6]) -> [u8; 102] {
    let mut packet = [0xFFu8; 102];
    for i in 0..16 {
        let off = 6 + i * 6;
        packet[off..off + 6].copy_from_slice(&mac);
    }
    packet
}

/// Normalizes and deduplicates a slice of MAC address strings (preserving order, capped at 8).
pub fn normalize_mac_list(macs: &[String]) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for raw in macs {
        if let Some(bytes) = parse_mac(raw) {
            let norm = format_mac(bytes);
            if seen.insert(norm.clone()) {
                out.push(norm);
                if out.len() >= 8 {
                    break;
                }
            }
        }
    }
    out
}

/// Discovers physical LAN/Wi-Fi MAC addresses of this machine for Wake-on-LAN registration.
pub fn discover_local_mac_addresses() -> Vec<String> {
    #[cfg(not(any(target_os = "linux", target_os = "windows", target_os = "macos")))]
    {
        Vec::new()
    }

    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    {
    let mut raw = Vec::new();

    #[cfg(target_os = "linux")]
    {
        if let Ok(entries) = std::fs::read_dir("/sys/class/net") {
            for entry in entries.flatten() {
                let name = entry.file_name().to_string_lossy().into_owned();
                if is_virtual_linux_iface(&name) {
                    continue;
                }
                let path = entry.path();
                // Prefer real hardware interfaces that have a `/device` symlink in sysfs.
                if !path.join("device").exists() {
                    continue;
                }
                if let Ok(addr) = std::fs::read_to_string(path.join("address")) {
                    raw.push(addr.trim().to_string());
                }
            }
        }
    }

    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        if let Ok(out) = Command::new("getmac")
            .args(["/FO", "CSV", "/NH"])
            .creation_flags(CREATE_NO_WINDOW)
            .output()
        {
            let text = String::from_utf8_lossy(&out.stdout);
            for line in text.lines() {
                // Format: "AA-BB-CC-DD-EE-FF","\Device\Tcpip_{...}"
                let trimmed = line.trim();
                if let Some(first) = trimmed.split(',').next() {
                    let cand = first.trim().trim_matches('"');
                    if parse_mac(cand).is_some() {
                        raw.push(cand.to_string());
                    }
                }
            }
        }
    }

    #[cfg(target_os = "macos")]
    {
        if let Ok(out) = Command::new("/sbin/ifconfig").output() {
            let text = String::from_utf8_lossy(&out.stdout);
            let mut in_en = false;
            for line in text.lines() {
                if !line.starts_with('\t') && !line.starts_with(' ') {
                    in_en = line.starts_with("en");
                    continue;
                }
                if in_en {
                    let t = line.trim();
                    if let Some(rest) = t.strip_prefix("ether ") {
                        if let Some(mac) = rest.split_whitespace().next() {
                            raw.push(mac.to_string());
                        }
                    }
                }
            }
        }
    }

    normalize_mac_list(&raw)
    }
}

#[cfg(target_os = "linux")]
fn is_virtual_linux_iface(name: &str) -> bool {
    name == "lo"
        || name.starts_with("docker")
        || name.starts_with("veth")
        || name.starts_with("br-")
        || name.starts_with("virbr")
        || name.starts_with("tun")
        || name.starts_with("tap")
        || name.starts_with("utun")
        || name.starts_with("wg")
        || name.starts_with("tailscale")
        || name.starts_with("easytier")
        || name.starts_with("zt")
}

/// Parses OS ARP/neighbor command output (`arp -a`, `arp -an`, `ip neigh`) and extracts
/// normalized MAC addresses associated with any of the target `lan_ips`.
pub fn parse_arp_output_for_ips(output: &str, lan_ips: &[String]) -> Vec<String> {
    if lan_ips.is_empty() {
        return Vec::new();
    }
    let ip_set: HashSet<&str> = lan_ips.iter().map(|s| s.trim()).filter(|s| !s.is_empty()).collect();
    let mut found = Vec::new();
    for line in output.lines() {
        let matched_ip = ip_set.iter().any(|ip| {
            // Match bounded IPv4 token (e.g. "192.168.1.10 " or "(192.168.1.10)")
            line.split(|c: char| !c.is_ascii_digit() && c != '.')
                .any(|tok| tok == *ip)
        });
        if !matched_ip {
            continue;
        }
        for tok in line.split_whitespace() {
            let clean = tok.trim_matches(|c: char| c == '(' || c == ')' || c == ',' || c == ';');
            // macOS `arp -an` sometimes omits leading zeroes in octets like `a:b:c:d:e:f`
            if let Some(norm) = parse_relaxed_colon_mac(clean) {
                found.push(norm);
            }
        }
    }
    normalize_mac_list(&found)
}

fn parse_relaxed_colon_mac(tok: &str) -> Option<String> {
    if let Some(b) = parse_mac(tok) {
        return Some(format_mac(b));
    }
    let sep = if tok.contains(':') {
        ':'
    } else if tok.contains('-') {
        '-'
    } else {
        return None;
    };
    let parts: Vec<&str> = tok.split(sep).collect();
    if parts.len() != 6 {
        return None;
    }
    let mut bytes = [0u8; 6];
    for (i, p) in parts.iter().enumerate() {
        if p.is_empty() || p.len() > 2 {
            return None;
        }
        bytes[i] = u8::from_str_radix(p, 16).ok()?;
    }
    if bytes == [0u8; 6] || bytes == [0xFFu8; 6] || (bytes[0] & 0x01) != 0 {
        return None;
    }
    Some(format_mac(bytes))
}

/// Queries the local OS ARP / neighbor cache to learn MAC addresses for a peer's known `lan_ips`.
/// This allows LAN Wake-on-LAN to work even before the Control Plane server reports `mac_addresses`.
pub fn lookup_arp_mac_for_ips(lan_ips: &[String]) -> Vec<String> {
    if lan_ips.is_empty() {
        return Vec::new();
    }

    #[cfg(target_os = "linux")]
    {
        if let Ok(out) = Command::new("ip").args(["neigh", "show"]).output() {
            let macs = parse_arp_output_for_ips(&String::from_utf8_lossy(&out.stdout), lan_ips);
            if !macs.is_empty() {
                return macs;
            }
        }
        if let Ok(out) = Command::new("arp").arg("-an").output() {
            return parse_arp_output_for_ips(&String::from_utf8_lossy(&out.stdout), lan_ips);
        }
    }

    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        if let Ok(out) = Command::new("arp")
            .arg("-a")
            .creation_flags(CREATE_NO_WINDOW)
            .output()
        {
            return parse_arp_output_for_ips(&String::from_utf8_lossy(&out.stdout), lan_ips);
        }
    }

    #[cfg(target_os = "macos")]
    {
        if let Ok(out) = Command::new("/usr/sbin/arp").arg("-an").output() {
            return parse_arp_output_for_ips(&String::from_utf8_lossy(&out.stdout), lan_ips);
        }
    }

    Vec::new()
}

/// Derives candidate `/24` directed broadcast IPv4 addresses plus `255.255.255.255`.
pub fn broadcast_targets_for_lan_ips(lan_ips: &[String]) -> Vec<Ipv4Addr> {
    let mut targets = vec![Ipv4Addr::BROADCAST];
    let mut seen = HashSet::new();
    seen.insert(Ipv4Addr::BROADCAST);

    for raw in lan_ips {
        if let Ok(ip) = raw.trim().parse::<Ipv4Addr>() {
            if ip.is_loopback() || ip.is_link_local() || ip.is_unspecified() {
                continue;
            }
            let [a, b, c, _] = ip.octets();
            let bcast = Ipv4Addr::new(a, b, c, 255);
            if seen.insert(bcast) {
                targets.push(bcast);
            }
        }
    }
    targets
}

/// Sends Wake-on-LAN magic packets (UDP ports 9 and 7) to limited broadcast (`255.255.255.255`)
/// and directed `/24` subnet broadcasts for both target `lan_ips` and local LAN interfaces.
///
/// Returns the number of unique valid MAC addresses for which packets were transmitted.
pub fn send_wol_magic_packets(macs: &[String], target_lan_ips: &[String]) -> usize {
    let normalized = normalize_mac_list(macs);
    if normalized.is_empty() {
        return 0;
    }

    let Ok(sock) = UdpSocket::bind("0.0.0.0:0") else {
        return 0;
    };
    if sock.set_broadcast(true).is_err() {
        return 0;
    }

    let mut all_ips = target_lan_ips.to_vec();
    all_ips.extend(crate::mesh::discover_lan_ips(""));
    let targets = broadcast_targets_for_lan_ips(&all_ips);

    let mut sent_macs = 0usize;
    for mac_str in &normalized {
        let Some(bytes) = parse_mac(mac_str) else {
            continue;
        };
        let packet = build_magic_packet(bytes);
        let mut any_ok = false;
        for bcast in &targets {
            for port in [9u16, 7u16] {
                if sock.send_to(&packet, SocketAddrV4::new(*bcast, port)).is_ok() {
                    any_ok = true;
                }
            }
        }
        if any_ok {
            sent_macs += 1;
        }
    }
    sent_macs
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_and_build_magic_packet() {
        let mac = parse_mac("aa-bb-cc-dd-ee-02").expect("valid unicast mac");
        assert_eq!(format_mac(mac), "AA:BB:CC:DD:EE:02");
        assert!(parse_mac("00:00:00:00:00:00").is_none());
        assert!(parse_mac("ff:ff:ff:ff:ff:ff").is_none());
        assert!(parse_mac("01:00:5e:00:00:01").is_none()); // multicast bit set

        let pkt = build_magic_packet(mac);
        assert_eq!(pkt.len(), 102);
        assert_eq!(&pkt[0..6], &[0xFF; 6]);
        for i in 0..16 {
            assert_eq!(&pkt[6 + i * 6..6 + (i + 1) * 6], &mac);
        }
    }

    #[test]
    fn parse_arp_across_os_formats() {
        let linux_out = "192.168.1.42 dev enp3s0 lladdr 10:20:30:40:50:60 REACHABLE\n192.168.1.1 dev enp3s0 lladdr aa:bb:cc:dd:ee:02 STALE\n";
        let macs = parse_arp_output_for_ips(linux_out, &["192.168.1.42".into()]);
        assert_eq!(macs, vec!["10:20:30:40:50:60"]);

        let win_out = "  192.168.1.55          24-4b-fe-12-34-56     dynamic\r\n";
        assert_eq!(
            parse_arp_output_for_ips(win_out, &["192.168.1.55".into()]),
            vec!["24:4B:FE:12:34:56"]
        );

        let mac_out = "? (192.168.1.88) at 4:d4:c4:1:2:3 on en0 ifscope [ethernet]\n";
        assert_eq!(
            parse_arp_output_for_ips(mac_out, &["192.168.1.88".into()]),
            vec!["04:D4:C4:01:02:03"]
        );
    }

    #[test]
    fn broadcast_targets_dedup() {
        let targets = broadcast_targets_for_lan_ips(&[
            "192.168.31.12".into(),
            "192.168.31.88".into(),
            "127.0.0.1".into(),
            "10.0.5.7".into(),
        ]);
        assert_eq!(
            targets,
            vec![
                Ipv4Addr::BROADCAST,
                Ipv4Addr::new(192, 168, 31, 255),
                Ipv4Addr::new(10, 0, 5, 255),
            ]
        );
    }
}
