import Darwin
import Foundation

// MARK: - Control Plane DTOs

struct ControlPlaneUser: Codable, Equatable, Sendable {
    let username: String
    let displayName: String
    let avatar: String

    enum CodingKeys: String, CodingKey {
        case username
        case displayName = "display_name"
        case avatar
    }

    init(username: String = "", displayName: String = "", avatar: String = "") {
        self.username = username
        self.displayName = displayName
        self.avatar = avatar
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        avatar = try c.decodeIfPresent(String.self, forKey: .avatar) ?? ""
    }
}

struct ControlPlaneDevice: Codable, Identifiable, Equatable, Sendable {
    var id: String { deviceId }
    let deviceId: String
    let deviceName: String
    let platform: String
    let role: String
    let virtualIp: String
    let virtualCidr: String
    let sshUser: String
    let sshPort: Int
    let sunshineHttpPort: Int
    let sunshineHttpsPort: Int
    let sunshineEnabled: Bool
    let lanIps: [String]
    let macAddresses: [String]
    let online: Bool
    let lastSeen: Int64

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case deviceName = "device_name"
        case platform
        case role
        case virtualIp = "virtual_ip"
        case virtualCidr = "virtual_cidr"
        case sshUser = "ssh_user"
        case sshPort = "ssh_port"
        case sunshineHttpPort = "sunshine_http_port"
        case sunshineHttpsPort = "sunshine_https_port"
        case sunshineEnabled = "sunshine_enabled"
        case lanIps = "lan_ips"
        case macAddresses = "mac_addresses"
        case online
        case lastSeen = "last_seen"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try c.decode(String.self, forKey: .deviceId)
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? "Device"
        platform = try c.decodeIfPresent(String.self, forKey: .platform) ?? "unknown"
        role = try c.decodeIfPresent(String.self, forKey: .role) ?? "controller"
        virtualIp = try c.decodeIfPresent(String.self, forKey: .virtualIp) ?? ""
        virtualCidr = try c.decodeIfPresent(String.self, forKey: .virtualCidr) ?? ""
        sshUser = try c.decodeIfPresent(String.self, forKey: .sshUser) ?? ""
        sshPort = try c.decodeIfPresent(Int.self, forKey: .sshPort) ?? 22
        sunshineHttpPort = try c.decodeIfPresent(Int.self, forKey: .sunshineHttpPort) ?? 47989
        sunshineHttpsPort = try c.decodeIfPresent(Int.self, forKey: .sunshineHttpsPort) ?? 47984
        sunshineEnabled = try c.decodeIfPresent(Bool.self, forKey: .sunshineEnabled) ?? false
        lanIps = try c.decodeIfPresent([String].self, forKey: .lanIps) ?? []
        macAddresses = try c.decodeIfPresent([String].self, forKey: .macAddresses) ?? []
        online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
        lastSeen = try c.decodeIfPresent(Int64.self, forKey: .lastSeen) ?? 0
    }
}

enum WakeOnLan {
    static func parseMac(_ input: String) -> [UInt8]? {
        let hex = input.trimmingCharacters(in: .whitespacesAndNewlines).filter { $0.isHexDigit }
        guard hex.count == 12 else { return nil }
        var bytes: [UInt8] = []
        var idx = hex.startIndex
        for _ in 0..<6 {
            let next = hex.index(idx, offsetBy: 2)
            guard let v = UInt8(hex[idx..<next], radix: 16) else { return nil }
            bytes.append(v)
            idx = next
        }
        if bytes.allSatisfy({ $0 == 0x00 }) || bytes.allSatisfy({ $0 == 0xFF }) || (bytes[0] & 0x01) != 0 {
            return nil
        }
        return bytes
    }

    static func buildMagicPacket(macBytes: [UInt8]) -> Data {
        var data = Data(capacity: 102)
        data.append(contentsOf: [UInt8](repeating: 0xFF, count: 6))
        for _ in 0..<16 {
            data.append(contentsOf: macBytes)
        }
        return data
    }

    @discardableResult
    static func sendMagicPackets(macAddresses: [String], lanIps: [String] = []) -> Int {
        var seenMacs = Set<String>()
        var targets: [String] = ["255.255.255.255"]
        var seenTargets: Set<String> = ["255.255.255.255"]
        for raw in lanIps + ControlPlaneClient.discoverLanIPs() {
            let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".")
            guard parts.count == 4, let a = UInt8(parts[0]), let b = UInt8(parts[1]), let c = UInt8(parts[2]), UInt8(parts[3]) != nil else { continue }
            if a == 127 || (a == 169 && b == 254) || a == 0 { continue }
            let bcast = "\(a).\(b).\(c).255"
            if seenTargets.insert(bcast).inserted { targets.append(bcast) }
        }

        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return 0 }
        defer { Darwin.close(fd) }
        var enable: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &enable, socklen_t(MemoryLayout<Int32>.size))

        var sentCount = 0
        for raw in macAddresses {
            guard let bytes = parseMac(raw) else { continue }
            let norm = bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
            guard seenMacs.insert(norm).inserted else { continue }
            let packet = buildMagicPacket(macBytes: bytes)
            var anyOk = false
            for ip in targets {
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { continue }
                for port: UInt16 in [9, 7] {
                    addr.sin_port = port.bigEndian
                    let sent = packet.withUnsafeBytes { rawBuf -> ssize_t in
                        guard let base = rawBuf.baseAddress else { return -1 }
                        return withUnsafePointer(to: &addr) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                                Darwin.sendto(fd, base, rawBuf.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                    if sent == 102 { anyOk = true }
                }
            }
            if anyOk { sentCount += 1 }
        }
        return sentCount
    }
}

struct ControlPlaneMeshInfo: Codable, Equatable, Sendable {
    let networkName: String
    let networkSecret: String
    let subnet: String
    let seedUri: String
    let listenPort: Int

    enum CodingKeys: String, CodingKey {
        case networkName = "network_name"
        case networkSecret = "network_secret"
        case subnet
        case seedUri = "seed_uri"
        case listenPort = "listen_port"
    }
}

struct ControlPlaneActivateResponse: Codable, Sendable {
    let ok: Bool
    let commandId: Int
    let status: String
    let targetDevice: ControlPlaneDevice?

    enum CodingKeys: String, CodingKey {
        case ok
        case commandId = "command_id"
        case status
        case targetDevice = "target_device"
    }
}

struct ControlPlaneCommandStatus: Codable, Sendable {
    let id: Int
    let status: String
    let action: String
    let sunshineHttpPort: Int?
    let sunshineHttpsPort: Int?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case id, status, action, result
    }

    private struct ResultPayload: Codable {
        let sunshine_http_port: Int?
        let sunshine_https_port: Int?
        let error: String?
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        status = try c.decode(String.self, forKey: .status)
        action = try c.decodeIfPresent(String.self, forKey: .action) ?? ""
        let r = try c.decodeIfPresent(ResultPayload.self, forKey: .result)
        sunshineHttpPort = r?.sunshine_http_port
        sunshineHttpsPort = r?.sunshine_https_port
        error = r?.error
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(status, forKey: .status)
        try c.encode(action, forKey: .action)
    }
}

struct ControlPlaneStateResponse: Codable, Sendable {
    let token: String?
    let user: ControlPlaneUser
    let device: ControlPlaneDevice
    let mesh: ControlPlaneMeshInfo
    let devices: [ControlPlaneDevice]

    enum CodingKeys: String, CodingKey {
        case token, user, device, mesh, devices
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        token = try c.decodeIfPresent(String.self, forKey: .token)
        user = try c.decode(ControlPlaneUser.self, forKey: .user)
        device = try c.decode(ControlPlaneDevice.self, forKey: .device)
        mesh = try c.decode(ControlPlaneMeshInfo.self, forKey: .mesh)
        devices = try c.decodeIfPresent([ControlPlaneDevice].self, forKey: .devices) ?? []
    }
}

struct AccountSession: Codable, Equatable, Sendable {
    var serverUrl: String
    var username: String
    var displayName: String
    var avatar: String
    var token: String
    var deviceId: String
    var deviceName: String
    var virtualIp: String
    var virtualCidr: String
    var mesh: ControlPlaneMeshInfo?

    var isLoggedIn: Bool {
        !token.isEmpty && !username.isEmpty
    }

    var effectiveDisplayName: String {
        displayName.isEmpty ? username : displayName
    }

    init(
        serverUrl: String = ControlPlaneClient.defaultServerURL,
        username: String = "",
        displayName: String = "",
        avatar: String = "",
        token: String = "",
        deviceId: String = "",
        deviceName: String = "",
        virtualIp: String = "",
        virtualCidr: String = "",
        mesh: ControlPlaneMeshInfo? = nil
    ) {
        self.serverUrl = serverUrl
        self.username = username
        self.displayName = displayName
        self.avatar = avatar
        self.token = token
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.virtualIp = virtualIp
        self.virtualCidr = virtualCidr
        self.mesh = mesh
    }

    enum CodingKeys: String, CodingKey {
        case serverUrl, username, displayName, avatar, token, deviceId, deviceName, virtualIp, virtualCidr, mesh
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        serverUrl = try c.decodeIfPresent(String.self, forKey: .serverUrl) ?? ControlPlaneClient.defaultServerURL
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        avatar = try c.decodeIfPresent(String.self, forKey: .avatar) ?? ""
        token = try c.decodeIfPresent(String.self, forKey: .token) ?? ""
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId) ?? ""
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? ""
        virtualIp = try c.decodeIfPresent(String.self, forKey: .virtualIp) ?? ""
        virtualCidr = try c.decodeIfPresent(String.self, forKey: .virtualCidr) ?? ""
        mesh = try c.decodeIfPresent(ControlPlaneMeshInfo.self, forKey: .mesh)
    }
}

enum ControlPlaneError: LocalizedError {
    case invalidURL
    case serverError(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid Control Plane Server URL"
        case .serverError(let msg):
            return msg
        }
    }
}

// MARK: - Control Plane Client (iOS / iPadOS Controller-Only)

final class ControlPlaneClient: Sendable {
    static let defaultServerURL = "https://lockedflysher.duckdns.org:8443/nodedeck-api"

    private let session: URLSession

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 15
        self.session = URLSession(configuration: cfg)
    }

    func register(
        serverUrl: String,
        username: String,
        password: String,
        inviteCode: String,
        deviceId: String,
        deviceName: String
    ) async throws -> ControlPlaneStateResponse {
        let payload: [String: Any] = [
            "username": username,
            "password": password,
            "invite_code": inviteCode,
            "device_id": deviceId,
            "device_name": deviceName,
            "platform": "ios",
            "role": "controller",
            "ssh_user": "",
            "ssh_port": 22,
            "sunshine_http_port": 47989,
            "sunshine_https_port": 47984,
            "sunshine_enabled": false,
            "lan_ips": Self.discoverLanIPs()
        ]
        return try await postJSON(serverUrl: serverUrl, path: "/api/v1/auth/register", payload: payload, token: nil)
    }

    func login(
        serverUrl: String,
        username: String,
        password: String,
        deviceId: String,
        deviceName: String
    ) async throws -> ControlPlaneStateResponse {
        let payload: [String: Any] = [
            "username": username,
            "password": password,
            "device_id": deviceId,
            "device_name": deviceName,
            "platform": "ios",
            "role": "controller",
            "ssh_user": "",
            "ssh_port": 22,
            "sunshine_http_port": 47989,
            "sunshine_https_port": 47984,
            "sunshine_enabled": false,
            "lan_ips": Self.discoverLanIPs()
        ]
        return try await postJSON(serverUrl: serverUrl, path: "/api/v1/auth/login", payload: payload, token: nil)
    }

    func heartbeat(
        serverUrl: String,
        token: String,
        deviceName: String
    ) async throws -> ControlPlaneStateResponse {
        let payload: [String: Any] = [
            "device_name": deviceName,
            "platform": "ios",
            "role": "controller",
            "ssh_user": "",
            "ssh_port": 22,
            "sunshine_http_port": 47989,
            "sunshine_https_port": 47984,
            "sunshine_enabled": false,
            "lan_ips": Self.discoverLanIPs()
        ]
        return try await postJSON(serverUrl: serverUrl, path: "/api/v1/devices/heartbeat", payload: payload, token: token)
    }

    func registerClientCert(
        serverUrl: String,
        token: String,
        deviceName: String,
        uniqueId: String,
        certPem: String
    ) async throws {
        let base = serverUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(base)/api/v1/certs/register") else {
            throw ControlPlaneError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = [
            "device_name": deviceName,
            "unique_id": uniqueId,
            "cert_pem": certPem
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let text = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw ControlPlaneError.serverError(text)
        }
    }

    func registerSshPublicKey(
        serverUrl: String,
        token: String,
        deviceName: String,
        publicKey: String
    ) async throws {
        let base = serverUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(base)/api/v1/ssh-keys/register") else {
            throw ControlPlaneError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = [
            "device_name": deviceName,
            "public_key": publicKey
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let text = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw ControlPlaneError.serverError(text)
        }
    }

    func activateDevice(
        serverUrl: String,
        token: String,
        targetDeviceId: String = "",
        targetName: String = "",
        targetIp: String = "",
        action: String = "activate_host"
    ) async throws -> ControlPlaneActivateResponse {
        let base = serverUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(base)/api/v1/devices/activate") else {
            throw ControlPlaneError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = [
            "target_device_id": targetDeviceId,
            "target_name": targetName,
            "target_ip": targetIp,
            "action": action
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = obj["error"] as? String, !err.isEmpty {
                throw ControlPlaneError.serverError(err)
            }
            throw ControlPlaneError.serverError("HTTP \(http.statusCode)")
        }
        return try JSONDecoder().decode(ControlPlaneActivateResponse.self, from: data)
    }

    func getCommandStatus(
        serverUrl: String,
        token: String,
        commandId: Int
    ) async throws -> ControlPlaneCommandStatus {
        let base = serverUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(base)/api/v1/commands/\(commandId)") else {
            throw ControlPlaneError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw ControlPlaneError.serverError("HTTP \(http.statusCode)")
        }
        return try JSONDecoder().decode(ControlPlaneCommandStatus.self, from: data)
    }

    func revokeDevice(
        serverUrl: String,
        token: String,
        deviceId: String = "",
        virtualIp: String = "",
        deviceName: String = ""
    ) async throws {
        let base = serverUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(base)/api/v1/devices/revoke") else {
            throw ControlPlaneError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = [
            "device_id": deviceId,
            "virtual_ip": virtualIp,
            "device_name": deviceName
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = obj["error"] as? String, !err.isEmpty {
                throw ControlPlaneError.serverError(err)
            }
            throw ControlPlaneError.serverError("HTTP \(http.statusCode)")
        }
    }

    func logout(serverUrl: String, token: String) async {
        let base = serverUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(base)/api/v1/auth/logout") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.httpBody = Data("{}".utf8)
        _ = try? await session.data(for: req)
    }

    private func postJSON(
        serverUrl: String,
        path: String,
        payload: [String: Any],
        token: String?
    ) async throws -> ControlPlaneStateResponse {
        let base = serverUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(base)\(path)") else {
            throw ControlPlaneError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if let token, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = obj["error"] as? String, !err.isEmpty {
                throw ControlPlaneError.serverError(err)
            }
            let text = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw ControlPlaneError.serverError(text)
        }
        return try JSONDecoder().decode(ControlPlaneStateResponse.self, from: data)
    }

    static func discoverLanIPs() -> [String] {
        var ips: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return ips }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            defer { ptr = cur.pointee.ifa_next }
            let flags = Int32(cur.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: cur.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }

            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: hostBuf)
                if !ip.hasPrefix("169.254.") && !ips.contains(ip) {
                    ips.append(ip)
                }
            }
        }
        return ips
    }
}
