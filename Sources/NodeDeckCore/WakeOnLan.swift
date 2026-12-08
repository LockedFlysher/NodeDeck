import Foundation
import Darwin

/// Cross-LAN Wake-on-LAN (WoL) helper for macOS:
/// - Discovers local physical `en*` MAC addresses via `getifaddrs(AF_LINK)` (zero subprocesses).
/// - Learns LAN peers' MAC addresses from the OS ARP cache (`arp -an`).
/// - Broadcasts 102-byte IEEE/AMD magic packets over UDP ports 9 and 7 to `255.255.255.255`
///   and directed `/24` subnet broadcast addresses.
public enum WakeOnLan {
    public static func parseMac(_ input: String) -> [UInt8]? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }

        // Support relaxed colon/hyphen octets (e.g., macOS `arp -an` outputs `4:d4:c4:1:2:3`)
        if trimmed.contains(":") || trimmed.contains("-") {
            let sep: Character = trimmed.contains(":") ? ":" : "-"
            let parts = trimmed.split(separator: sep, omittingEmptySubsequences: false)
            guard parts.count == 6 else { return nil }
            var bytes: [UInt8] = []
            bytes.reserveCapacity(6)
            for p in parts {
                guard !p.isEmpty, p.count <= 2, let v = UInt8(p, radix: 16) else { return nil }
                bytes.append(v)
            }
            return validateUnicastMac(bytes)
        }

        let hex = trimmed.filter { $0.isHexDigit }
        guard hex.count == 12 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(6)
        var idx = hex.startIndex
        for _ in 0..<6 {
            let next = hex.index(idx, offsetBy: 2)
            guard let v = UInt8(hex[idx..<next], radix: 16) else { return nil }
            bytes.append(v)
            idx = next
        }
        return validateUnicastMac(bytes)
    }

    private static func validateUnicastMac(_ bytes: [UInt8]) -> [UInt8]? {
        guard bytes.count == 6 else { return nil }
        if bytes.allSatisfy({ $0 == 0x00 }) || bytes.allSatisfy({ $0 == 0xFF }) {
            return nil
        }
        // Reject multicast MACs (LSB of first octet == 1)
        if (bytes[0] & 0x01) != 0 {
            return nil
        }
        return bytes
    }

    public static func formatMac(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    public static func normalizeMacList(_ macs: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in macs {
            if let bytes = parseMac(raw) {
                let norm = formatMac(bytes)
                if seen.insert(norm).inserted {
                    out.append(norm)
                    if out.count >= 8 { break }
                }
            }
        }
        return out
    }

    public static func buildMagicPacket(macBytes: [UInt8]) -> Data {
        var data = Data(capacity: 102)
        data.append(contentsOf: [UInt8](repeating: 0xFF, count: 6))
        for _ in 0..<16 {
            data.append(contentsOf: macBytes)
        }
        return data
    }

    /// Discovers physical `en*` Ethernet/Wi-Fi MAC addresses on this Mac via `getifaddrs` (`AF_LINK`).
    public static func discoverLocalMacAddresses() -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var raw: [String] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let name = String(cString: current.pointee.ifa_name)
            if name.hasPrefix("en"),
               let sa = current.pointee.ifa_addr,
               sa.pointee.sa_family == UInt8(AF_LINK) {
                let dl = sa.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { $0.pointee }
                if dl.sdl_alen == 6 {
                    let nlen = Int(dl.sdl_nlen)
                    let basePtr = UnsafeRawPointer(sa).advanced(by: MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) ?? 8)
                    let macPtr = basePtr.advanced(by: nlen).assumingMemoryBound(to: UInt8.self)
                    let bytes = (0..<6).map { macPtr[$0] }
                    if let valid = validateUnicastMac(bytes) {
                        raw.append(formatMac(valid))
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return normalizeMacList(raw)
    }

    /// Parses `arp -an` output to extract normalized MAC addresses matching any target `lanIps`.
    public static func parseArpOutput(_ output: String, matchingIps lanIps: [String]) -> [String] {
        let ipSet = Set(lanIps.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard !ipSet.isEmpty else { return [] }
        var found: [String] = []
        for line in output.split(whereSeparator: \.isNewline) {
            let lineStr = String(line)
            let tokens = lineStr.components(separatedBy: CharacterSet(charactersIn: " \t()"))
            guard tokens.contains(where: { ipSet.contains($0) }) else { continue }
            for tok in tokens {
                if let bytes = parseMac(tok) {
                    found.append(formatMac(bytes))
                }
            }
        }
        return normalizeMacList(found)
    }

    public static func lookupArpMacs(forIps lanIps: [String]) -> [String] {
        guard !lanIps.isEmpty else { return [] }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/arp")
        proc.arguments = ["-an"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let text = String(data: data, encoding: .utf8) ?? ""
            return parseArpOutput(text, matchingIps: lanIps)
        } catch {
            return []
        }
    }

    public static func broadcastTargets(forLanIps lanIps: [String]) -> [String] {
        var targets: [String] = ["255.255.255.255"]
        var seen: Set<String> = ["255.255.255.255"]
        for raw in lanIps {
            let ip = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = ip.split(separator: ".")
            guard parts.count == 4,
                  let a = UInt8(parts[0]),
                  let b = UInt8(parts[1]),
                  let c = UInt8(parts[2]),
                  UInt8(parts[3]) != nil else { continue }
            if a == 127 || (a == 169 && b == 254) || a == 0 { continue }
            let bcast = "\(a).\(b).\(c).255"
            if seen.insert(bcast).inserted {
                targets.append(bcast)
            }
        }
        return targets
    }

    /// Sends Wake-on-LAN magic packets (UDP ports 9 & 7) to `255.255.255.255` and directed `/24` broadcasts.
    /// Returns the number of unique MAC addresses transmitted.
    @discardableResult
    public static func sendMagicPackets(macAddresses: [String], lanIps: [String] = []) -> Int {
        let normalized = normalizeMacList(macAddresses)
        guard !normalized.isEmpty else { return 0 }

        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return 0 }
        defer { Darwin.close(fd) }

        var enable: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &enable, socklen_t(MemoryLayout<Int32>.size))

        let allIps = lanIps + EmbeddedEasyTierManager.discoverLanIPs()
        let targets = broadcastTargets(forLanIps: allIps)
        let ports: [UInt16] = [9, 7]

        var sentCount = 0
        for macStr in normalized {
            guard let bytes = parseMac(macStr) else { continue }
            let packet = buildMagicPacket(macBytes: bytes)
            var anyOk = false
            for ip in targets {
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { continue }
                for port in ports {
                    addr.sin_port = port.bigEndian
                    let sent = packet.withUnsafeBytes { rawBuf -> ssize_t in
                        guard let base = rawBuf.baseAddress else { return -1 }
                        return withUnsafePointer(to: &addr) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                                Darwin.sendto(fd, base, rawBuf.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                    if sent == 102 {
                        anyOk = true
                    }
                }
            }
            if anyOk {
                sentCount += 1
            }
        }
        return sentCount
    }
}
