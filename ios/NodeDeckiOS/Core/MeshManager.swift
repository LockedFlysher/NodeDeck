import Foundation
import SwiftUI

enum MeshRuntimeState: Equatable, Sendable {
    case stopped
    case connecting
    case connected(peerCount: Int)
    case error(String)
}

struct MeshPeerTransport: Identifiable, Equatable, Sendable {
    var id: String { virtualIP.isEmpty ? hostname : virtualIP }
    let hostname: String
    let virtualIP: String
    let cost: Int
    let latencyMs: Double
    let proto: String
    let lossRate: Double

    init(
        hostname: String,
        virtualIP: String,
        cost: Int,
        latencyMs: Double,
        proto: String,
        lossRate: Double = 0
    ) {
        self.hostname = hostname
        self.virtualIP = virtualIP
        self.cost = cost
        self.latencyMs = latencyMs
        self.proto = proto
        self.lossRate = lossRate
    }

    var isDirect: Bool { cost == 1 }
    var isRelay: Bool { !isDirect }
    var isTCPRelay: Bool { !isDirect && proto.lowercased().contains("tcp") }

    var shortBadge: String {
        let p = proto.lowercased()
        if isDirect {
            if p.contains("udp") { return "P2P · UDP" }
            if p.contains("tcp") { return "P2P · TCP" }
            if !p.isEmpty { return "P2P · \(p.uppercased())" }
            return "P2P"
        } else {
            if p.contains("udp") { return "UDP Relay" }
            if p.contains("tcp") { return "TCP Relay" }
            return "Relay(\(cost))"
        }
    }
}

struct MeshProbeEndpoint: Equatable, Sendable {
    let hostId: String
    let remoteVirtualIP: String
    let localHttpPort: Int
    let localHttpsPort: Int
    let localSshPort: Int
    let localFileAgentPort: Int
    let remoteHttpPort: Int
    let remoteHttpsPort: Int
    let remoteSshPort: Int
    let remoteFileAgentPort: Int
}

struct MeshStreamEndpoint: Equatable, Sendable {
    let hostId: String
    let remoteVirtualIP: String
    let httpPort: Int
    let httpsPort: Int
}

@MainActor
final class MeshManager: ObservableObject {
    @Published var state: MeshRuntimeState = .stopped
    @Published var peers: [MeshPeerTransport] = []
    @Published var localVirtualIP: String = ""
    @Published var lastError: String?
    @Published var engineRunning: Bool = false
    @Published var recentEvents: [String] = []
    @Published private(set) var probeEndpoints: [String: MeshProbeEndpoint] = [:]
    @Published private(set) var activeStreamEndpoint: MeshStreamEndpoint?

    private var currentFingerprint: String = ""
    private var pollTask: Task<Void, Never>?

    deinit {
        pollTask?.cancel()
    }

    func peer(forVirtualIP ip: String, alias: String = "") -> MeshPeerTransport? {
        if !ip.isEmpty, let byIP = peers.first(where: { $0.virtualIP == ip }) {
            return byIP
        }
        if !alias.isEmpty, let byName = peers.first(where: { $0.hostname.caseInsensitiveCompare(alias) == .orderedSame }) {
            return byName
        }
        return nil
    }

    func startOrSync(account: AccountSession, hosts: [HostRecord], preferredStreamHost: HostRecord?) async {
        guard account.isLoggedIn, let mesh = account.mesh, !account.virtualIp.isEmpty else {
            stop()
            return
        }

        let meshHosts = hosts
            .filter { !$0.virtualIP.isEmpty }
            .sorted { $0.id < $1.id }

        // Assign deterministic local probe ports per synced host (HTTP, HTTPS, SSH, Peer File Agent 48025: 36000..36800)
        var nextEndpoints: [String: MeshProbeEndpoint] = [:]
        for (idx, h) in meshHosts.enumerated() {
            let base = 36000 + idx * 4
            nextEndpoints[h.id] = MeshProbeEndpoint(
                hostId: h.id,
                remoteVirtualIP: h.virtualIP,
                localHttpPort: base,
                localHttpsPort: base + 1,
                localSshPort: base + 2,
                localFileAgentPort: base + 3,
                remoteHttpPort: h.httpPort,
                remoteHttpsPort: h.httpsPort,
                remoteSshPort: h.sshPort > 0 ? h.sshPort : 22,
                remoteFileAgentPort: 48025
            )
        }

        let chosenStreamHost: HostRecord? = {
            if let preferred = preferredStreamHost, !preferred.virtualIP.isEmpty {
                return preferred
            }
            if let current = activeStreamEndpoint,
               let match = meshHosts.first(where: { $0.id == current.hostId }) {
                return match
            }
            return meshHosts.first
        }()

        let streamEndpoint: MeshStreamEndpoint? = chosenStreamHost.map {
            MeshStreamEndpoint(
                hostId: $0.id,
                remoteVirtualIP: $0.virtualIP,
                httpPort: $0.httpPort,
                httpsPort: $0.httpsPort
            )
        }

        let toml = Self.buildNoTunToml(
            account: account,
            mesh: mesh,
            probeEndpoints: Array(nextEndpoints.values).sorted { $0.localHttpPort < $1.localHttpPort },
            streamEndpoint: streamEndpoint
        )

        self.probeEndpoints = nextEndpoints
        self.activeStreamEndpoint = streamEndpoint
        self.localVirtualIP = account.virtualIp

        if toml == currentFingerprint, case .connected = state {
            return
        }
        if toml == currentFingerprint, case .connecting = state {
            return
        }

        currentFingerprint = toml
        lastError = nil
        state = .connecting

        let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            var errPtr: UnsafeMutablePointer<CChar>? = nil
            let rc = toml.withCString { cStr in
                nd_et_start(cStr, &errPtr)
            }
            if rc == 0 {
                return .success(())
            }
            let msg: String
            if let errPtr {
                msg = String(cString: errPtr)
                nd_et_free_string(errPtr)
            } else {
                msg = "EasyTier failed to start (code \(rc))"
            }
            return .failure(NSError(domain: "NodeDeckMesh", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg]))
        }.value

        switch result {
        case .success:
            startPolling()
            // Give EasyTier a brief moment to connect to seed & discover peers
            try? await Task.sleep(nanoseconds: 900_000_000)
            await refreshLivePeers()
        case .failure(let err):
            currentFingerprint = ""
            lastError = err.localizedDescription
            state = .error(err.localizedDescription)
        }
    }

    /// Ensures the 6 Sunshine TCP/UDP stream ports on 127.0.0.1 are forwarded to `targetHost.virtualIP`
    /// and waits briefly for the EasyTier peer route to become reachable.
    func ensureStreamTunnel(account: AccountSession, hosts: [HostRecord], targetHost: HostRecord) async -> Bool {
        guard account.isLoggedIn, !targetHost.virtualIP.isEmpty else { return false }
        let needsReload = activeStreamEndpoint?.hostId != targetHost.id
            || activeStreamEndpoint?.remoteVirtualIP != targetHost.virtualIP
            || activeStreamEndpoint?.httpPort != targetHost.httpPort
            || currentFingerprint.isEmpty

        if needsReload {
            await startOrSync(account: account, hosts: hosts, preferredStreamHost: targetHost)
        }

        // Wait up to 6 seconds for EasyTier peer route to appear
        for _ in 0..<20 {
            await refreshLivePeers()
            if peer(forVirtualIP: targetHost.virtualIP, alias: targetHost.alias) != nil {
                return true
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return !currentFingerprint.isEmpty
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        currentFingerprint = ""
        probeEndpoints = [:]
        activeStreamEndpoint = nil
        peers = []
        localVirtualIP = ""
        lastError = nil
        state = .stopped
        Task.detached(priority: .utility) {
            _ = nd_et_stop()
        }
    }

    // MARK: - Live Peer Polling

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                await self.refreshLivePeers()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    func refreshLivePeers() async {
        guard !currentFingerprint.isEmpty else { return }
        let jsonStr: String? = await Task.detached(priority: .utility) {
            guard let ptr = nd_et_collect_info_json() else { return nil }
            let str = String(cString: ptr)
            nd_et_free_string(ptr)
            return str
        }.value

        guard let jsonStr, let data = jsonStr.data(using: .utf8) else { return }
        let diag = Self.parseRunningInfo(data: data, myIP: localVirtualIP)
        self.peers = diag.peers
        self.engineRunning = diag.running
        self.recentEvents = diag.events
        if let errMsg = diag.errorMsg, !errMsg.isEmpty {
            self.lastError = errMsg
            self.state = .error(errMsg)
        } else if diag.running {
            self.lastError = nil
            self.state = .connected(peerCount: diag.peers.count)
        } else if case .error = self.state {
            // Keep explicit error
        } else {
            self.state = .connecting
        }
    }

    // MARK: - TOML Builder (No-TUN Userspace Smoltcp + Port Forwarding)

    static func expandSeedUris(_ raw: String) -> [String] {
        let tokens = raw
            .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",")))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if tokens.count > 1 {
            let udps = tokens.filter { $0.hasPrefix("udp://") }
            let others = tokens.filter { !$0.hasPrefix("udp://") }
            var out: [String] = []
            for u in udps + others where !out.contains(u) { out.append(u) }
            return out
        }
        var ordered: [String] = []
        for uri in tokens {
            if uri.hasPrefix("tcp://") {
                let udpUri = "udp://" + uri.dropFirst("tcp://".count)
                if !ordered.contains(udpUri) { ordered.append(udpUri) }
                if !ordered.contains(uri) { ordered.append(uri) }
            } else {
                if !ordered.contains(uri) { ordered.append(uri) }
            }
        }
        return ordered
    }

    private static func escapeToml(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    static func buildNoTunToml(
        account: AccountSession,
        mesh: ControlPlaneMeshInfo,
        probeEndpoints: [MeshProbeEndpoint],
        streamEndpoint: MeshStreamEndpoint?
    ) -> String {
        let ipv4Cidr = account.virtualCidr.contains("/") ? account.virtualCidr : "\(account.virtualIp)/24"
        let hostname = account.deviceName.isEmpty ? "iPad" : account.deviceName
        let seeds = expandSeedUris(mesh.seedUri)

        var lines: [String] = []
        lines.append("instance_name = \"nodedeck-ios-mesh\"")
        lines.append("hostname = \"\(escapeToml(hostname))\"")
        lines.append("ipv4 = \"\(escapeToml(ipv4Cidr))\"")
        // Ephemeral UDP listener (port 0 avoids conflict if restarted quickly inside LiveContainer)
        lines.append("listeners = [\"udp://0.0.0.0:0\"]")
        lines.append("")
        lines.append("[network_identity]")
        lines.append("network_name = \"\(escapeToml(mesh.networkName))\"")
        lines.append("network_secret = \"\(escapeToml(mesh.networkSecret))\"")
        lines.append("")

        for uri in seeds {
            lines.append("[[peer]]")
            lines.append("uri = \"\(escapeToml(uri))\"")
            lines.append("")
        }

        // Probe forwards (unique local TCP ports for every synced host)
        var addedForwards = Set<String>()
        func addForward(proto: String, localPort: Int, dstIP: String, dstPort: Int) {
            guard localPort > 1024, localPort <= 65535, dstPort > 0, dstPort <= 65535 else { return }
            let key = "\(proto):\(localPort)"
            guard !addedForwards.contains(key) else { return }
            addedForwards.insert(key)
            lines.append("[[port_forward]]")
            lines.append("bind_addr = \"127.0.0.1:\(localPort)\"")
            lines.append("dst_addr = \"\(dstIP):\(dstPort)\"")
            lines.append("proto = \"\(proto)\"")
            lines.append("")
        }

        for ep in probeEndpoints {
            addForward(proto: "tcp", localPort: ep.localHttpPort, dstIP: ep.remoteVirtualIP, dstPort: ep.remoteHttpPort)
            addForward(proto: "tcp", localPort: ep.localHttpsPort, dstIP: ep.remoteVirtualIP, dstPort: ep.remoteHttpsPort)
            addForward(proto: "tcp", localPort: ep.localSshPort, dstIP: ep.remoteVirtualIP, dstPort: ep.remoteSshPort)
            addForward(proto: "tcp", localPort: ep.localFileAgentPort, dstIP: ep.remoteVirtualIP, dstPort: ep.remoteFileAgentPort)
        }

        // Full 6-port Sunshine TCP + UDP forwards for the active streaming host
        if let st = streamEndpoint {
            let p = st.httpPort
            let httpsP = st.httpsPort
            addForward(proto: "tcp", localPort: httpsP, dstIP: st.remoteVirtualIP, dstPort: httpsP)
            addForward(proto: "tcp", localPort: p, dstIP: st.remoteVirtualIP, dstPort: p)
            addForward(proto: "tcp", localPort: p + 21, dstIP: st.remoteVirtualIP, dstPort: p + 21) // RTSP
            addForward(proto: "udp", localPort: p + 9, dstIP: st.remoteVirtualIP, dstPort: p + 9)   // Video RTP
            addForward(proto: "udp", localPort: p + 10, dstIP: st.remoteVirtualIP, dstPort: p + 10) // Control ENet
            addForward(proto: "udp", localPort: p + 11, dstIP: st.remoteVirtualIP, dstPort: p + 11) // Audio RTP
        }

        lines.append("[flags]")
        lines.append("no_tun = true")
        lines.append("use_smoltcp = true")
        lines.append("bind_device = false")
        lines.append("enable_ipv6 = false")
        lines.append("default_protocol = \"udp\"")
        lines.append("multi_thread = true")
        lines.append("latency_first = true")
        lines.append("disable_tcp_hole_punching = true")
        lines.append("disable_sym_hole_punching = true")
        lines.append("disable_upnp = true")
        lines.append("")

        return lines.joined(separator: "\n")
    }

    // MARK: - Running Info JSON Parser

    private static func formatIPv4UInt32(_ addr: UInt32) -> String {
        let a = (addr >> 24) & 0xFF
        let b = (addr >> 16) & 0xFF
        let c = (addr >> 8) & 0xFF
        let d = addr & 0xFF
        return "\(a).\(b).\(c).\(d)"
    }

    private static func extractIPv4(from dict: [String: Any]) -> String {
        if let ipv4Obj = dict["ipv4_addr"] as? [String: Any] {
            if let addrDict = ipv4Obj["address"] as? [String: Any],
               let raw = addrDict["addr"] as? NSNumber {
                return formatIPv4UInt32(raw.uint32Value)
            }
            if let raw = ipv4Obj["addr"] as? NSNumber {
                return formatIPv4UInt32(raw.uint32Value)
            }
        }
        if let str = dict["ipv4_addr"] as? String {
            return str.components(separatedBy: "/").first ?? str
        }
        return ""
    }

    private static func parseRunningInfo(
        data: Data,
        myIP: String
    ) -> (running: Bool, errorMsg: String?, events: [String], peers: [MeshPeerTransport]) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (false, nil, [], [])
        }
        var result: [MeshPeerTransport] = []
        var anyRunning = false
        var firstError: String? = nil
        var events: [String] = []

        for (_, instAny) in root {
            guard let inst = instAny as? [String: Any] else { continue }
            if let r = inst["running"] as? Bool, r {
                anyRunning = true
            }
            if let e = inst["error_msg"] as? String, !e.isEmpty, firstError == nil {
                firstError = e
            }
            if let ev = inst["events"] as? [String], !ev.isEmpty {
                events = Array(ev.suffix(8))
            }

            if let pairs = inst["peer_route_pairs"] as? [[String: Any]] {
                for pair in pairs {
                    guard let route = pair["route"] as? [String: Any] else { continue }
                    let ip = extractIPv4(from: route)
                    let hostname = (route["hostname"] as? String) ?? ""
                    let cost = (route["cost"] as? Int) ?? 1
                    if ip.isEmpty || ip == myIP { continue }

                    var proto = ""
                    var latencyMs: Double = 0
                    var lossRate: Double = 0
                    if let peer = pair["peer"] as? [String: Any],
                       let conns = peer["conns"] as? [[String: Any]],
                       let first = conns.first {
                        if let tunnel = first["tunnel"] as? [String: Any],
                           let tType = tunnel["tunnel_type"] as? String {
                            proto = tType
                        }
                        if let stats = first["stats"] as? [String: Any],
                           let latUs = (stats["latency_us"] as? NSNumber)?.doubleValue {
                            latencyMs = latUs / 1000.0
                        }
                        if let lr = (first["loss_rate"] as? NSNumber)?.doubleValue {
                            lossRate = lr
                        } else if let stats = first["stats"] as? [String: Any],
                                  let lr = (stats["loss_rate"] as? NSNumber)?.doubleValue {
                            lossRate = lr
                        }
                    } else if let pathLat = (route["path_latency"] as? NSNumber)?.doubleValue {
                        latencyMs = pathLat
                    }
                    if lossRate == 0, let lr = (route["loss_rate"] as? NSNumber)?.doubleValue {
                        lossRate = lr
                    }

                    result.append(MeshPeerTransport(
                        hostname: hostname,
                        virtualIP: ip,
                        cost: cost,
                        latencyMs: latencyMs,
                        proto: proto,
                        lossRate: max(0, min(1, lossRate))
                    ))
                }
            } else if let routes = inst["routes"] as? [[String: Any]] {
                for route in routes {
                    let ip = extractIPv4(from: route)
                    let hostname = (route["hostname"] as? String) ?? ""
                    let cost = (route["cost"] as? Int) ?? 1
                    if ip.isEmpty || ip == myIP { continue }
                    let lat = (route["path_latency"] as? NSNumber)?.doubleValue ?? 0
                    result.append(MeshPeerTransport(
                        hostname: hostname,
                        virtualIP: ip,
                        cost: cost,
                        latencyMs: lat,
                        proto: cost == 1 ? "udp" : "relay"
                    ))
                }
            }
        }

        var dedup: [String: MeshPeerTransport] = [:]
        for p in result {
            if let existing = dedup[p.virtualIP] {
                if p.cost < existing.cost || (p.cost == existing.cost && p.latencyMs > 0 && (existing.latencyMs == 0 || p.latencyMs < existing.latencyMs)) {
                    dedup[p.virtualIP] = p
                }
            } else {
                dedup[p.virtualIP] = p
            }
        }
        return (anyRunning, firstError, events, Array(dedup.values).sorted { $0.virtualIP < $1.virtualIP })
    }
}
