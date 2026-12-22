import Foundation

public struct ControlPlaneUser: Codable, Equatable, Sendable {
    public let username: String
    public let displayName: String
    public let avatar: String

    enum CodingKeys: String, CodingKey {
        case username
        case displayName = "display_name"
        case avatar
    }

    public init(username: String = "", displayName: String = "", avatar: String = "") {
        self.username = username
        self.displayName = displayName
        self.avatar = avatar
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        avatar = try c.decodeIfPresent(String.self, forKey: .avatar) ?? ""
    }
}

public struct ControlPlaneDevice: Codable, Identifiable, Equatable, Sendable {
    public var id: String { deviceId }
    public let deviceId: String
    public let deviceName: String
    public let platform: String
    public let role: String
    public let virtualIp: String
    public let virtualCidr: String
    public let sshUser: String
    public let sshPort: Int
    public let sunshineHttpPort: Int
    public let sunshineHttpsPort: Int
    public let sunshineEnabled: Bool
    public let lanIps: [String]
    public let macAddresses: [String]
    public let online: Bool
    public let lastSeen: Int64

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

    public init(
        deviceId: String,
        deviceName: String,
        platform: String = "",
        role: String = "controller",
        virtualIp: String = "",
        virtualCidr: String = "",
        sshUser: String = "",
        sshPort: Int = 22,
        sunshineHttpPort: Int = 47989,
        sunshineHttpsPort: Int = 47984,
        sunshineEnabled: Bool = false,
        lanIps: [String] = [],
        macAddresses: [String] = [],
        online: Bool = false,
        lastSeen: Int64 = 0
    ) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.platform = platform
        self.role = role
        self.virtualIp = virtualIp
        self.virtualCidr = virtualCidr
        self.sshUser = sshUser
        self.sshPort = sshPort
        self.sunshineHttpPort = sunshineHttpPort
        self.sunshineHttpsPort = sunshineHttpsPort
        self.sunshineEnabled = sunshineEnabled
        self.lanIps = lanIps
        self.macAddresses = macAddresses
        self.online = online
        self.lastSeen = lastSeen
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId) ?? ""
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? ""
        platform = try c.decodeIfPresent(String.self, forKey: .platform) ?? ""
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

public struct ControlPlaneMeshInfo: Codable, Equatable, Sendable {
    public let networkName: String
    public let networkSecret: String
    public let subnet: String
    public let seedUri: String
    public let listenPort: Int

    enum CodingKeys: String, CodingKey {
        case networkName = "network_name"
        case networkSecret = "network_secret"
        case subnet
        case seedUri = "seed_uri"
        case listenPort = "listen_port"
    }
}

public struct ControlPlaneClientCert: Codable, Equatable, Sendable {
    public let deviceId: String
    public let deviceName: String
    public let uniqueId: String
    public let certPem: String

    public init(deviceId: String, deviceName: String, uniqueId: String, certPem: String) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.uniqueId = uniqueId
        self.certPem = certPem
    }

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case deviceName = "device_name"
        case uniqueId = "unique_id"
        case certPem = "cert_pem"
    }
}

public struct SyncedDeviceRef: Codable, Equatable, Hashable, Sendable {
    public let deviceId: String
    public let deviceName: String
    public let virtualIp: String

    public init(deviceId: String, deviceName: String, virtualIp: String) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.virtualIp = virtualIp
    }

    /// Matches an `SSHHost` against persisted cloud `SyncedDeviceRef` entries.
    /// 1. Exact `virtualIp` match (survives cold launch before first heartbeat and user host renames).
    /// 2. `deviceName` alias match ONLY when the host's alias is tracked in `syncedAliases`,
    ///    preventing false matches against hand-written non-cloud `~/.ssh/config` hosts.
    public static func match(
        host: SSHHost,
        in refs: [SyncedDeviceRef],
        syncedAliases: Set<String> = []
    ) -> SyncedDeviceRef? {
        let hostIp = host.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hostIp.isEmpty,
           let byIp = refs.first(where: { !$0.virtualIp.isEmpty && $0.virtualIp.caseInsensitiveCompare(hostIp) == .orderedSame }) {
            return byIp
        }
        let syncedLower = Set(syncedAliases.map { $0.lowercased() })
        let hostAliasesLower = Set(host.allAliases.map { $0.lowercased() })
        guard !syncedLower.isDisjoint(with: hostAliasesLower) else {
            return nil
        }
        return refs.first { ref in
            !ref.deviceName.isEmpty &&
            host.allAliases.contains { $0.caseInsensitiveCompare(ref.deviceName) == .orderedSame }
        }
    }
}

public struct ControlPlaneCommand: Codable, Equatable, Sendable {
    public let id: Int
    public let senderDeviceId: String
    public let action: String
    public let createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case id
        case senderDeviceId = "sender_device_id"
        case action
        case createdAt = "created_at"
    }
}

public struct ControlPlaneActivateResponse: Codable, Sendable {
    public let ok: Bool
    public let commandId: Int
    public let status: String
    public let targetDevice: ControlPlaneDevice?

    enum CodingKeys: String, CodingKey {
        case ok
        case commandId = "command_id"
        case status
        case targetDevice = "target_device"
    }
}

public struct ControlPlaneCommandStatus: Codable, Sendable {
    public let id: Int
    public let status: String
    public let action: String
    public let sunshineHttpPort: Int?
    public let sunshineHttpsPort: Int?
    public let error: String?

    enum CodingKeys: String, CodingKey {
        case id, status, action, result
    }

    private struct ResultPayload: Codable {
        let sunshine_http_port: Int?
        let sunshine_https_port: Int?
        let error: String?
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        status = try c.decode(String.self, forKey: .status)
        action = try c.decodeIfPresent(String.self, forKey: .action) ?? ""
        let r = try c.decodeIfPresent(ResultPayload.self, forKey: .result)
        sunshineHttpPort = r?.sunshine_http_port
        sunshineHttpsPort = r?.sunshine_https_port
        error = r?.error
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(status, forKey: .status)
        try c.encode(action, forKey: .action)
    }
}

public struct ControlPlaneStateResponse: Codable, Sendable {
    public let token: String?
    public let user: ControlPlaneUser
    public let device: ControlPlaneDevice
    public let mesh: ControlPlaneMeshInfo
    public let devices: [ControlPlaneDevice]
    public let clientCerts: [ControlPlaneClientCert]
    public let pendingCommands: [ControlPlaneCommand]

    enum CodingKeys: String, CodingKey {
        case token, user, device, mesh, devices
        case clientCerts = "client_certs"
        case pendingCommands = "pending_commands"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        token = try c.decodeIfPresent(String.self, forKey: .token)
        user = try c.decode(ControlPlaneUser.self, forKey: .user)
        device = try c.decode(ControlPlaneDevice.self, forKey: .device)
        mesh = try c.decode(ControlPlaneMeshInfo.self, forKey: .mesh)
        devices = try c.decodeIfPresent([ControlPlaneDevice].self, forKey: .devices) ?? []
        clientCerts = try c.decodeIfPresent([ControlPlaneClientCert].self, forKey: .clientCerts) ?? []
        pendingCommands = try c.decodeIfPresent([ControlPlaneCommand].self, forKey: .pendingCommands) ?? []
    }
}

public struct AccountSession: Codable, Equatable, Sendable {
    public var serverUrl: String
    public var username: String
    public var displayName: String
    public var avatar: String
    public var token: String
    public var deviceId: String
    public var deviceName: String
    public var virtualIp: String
    public var virtualCidr: String
    public var mesh: ControlPlaneMeshInfo?

    public var isLoggedIn: Bool {
        !token.isEmpty && !username.isEmpty
    }

    public var effectiveDisplayName: String {
        displayName.isEmpty ? username : displayName
    }

    public init(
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
        // Rust `nodedeck-mesh-daemon` canonical snake_case / nested keys
        case serverUrlSnake = "server_url"
        case user
        case device
    }

    private struct NestedUser: Codable {
        let username: String?
        let display_name: String?
        let avatar: String?
    }

    private struct NestedDevice: Codable {
        let device_id: String?
        let device_name: String?
        let virtual_ip: String?
        let virtual_cidr: String?
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let nestedUser = try? c.decodeIfPresent(NestedUser.self, forKey: .user)
        let nestedDevice = try? c.decodeIfPresent(NestedDevice.self, forKey: .device)

        let rawServerUrl = (try? c.decodeIfPresent(String.self, forKey: .serverUrl))
            ?? (try? c.decodeIfPresent(String.self, forKey: .serverUrlSnake))
            ?? ""
        serverUrl = rawServerUrl.isEmpty ? ControlPlaneClient.defaultServerURL : rawServerUrl

        let flatUser = (try? c.decodeIfPresent(String.self, forKey: .username)) ?? ""
        username = flatUser.isEmpty ? (nestedUser?.username ?? "") : flatUser

        let flatDisplay = (try? c.decodeIfPresent(String.self, forKey: .displayName)) ?? ""
        displayName = flatDisplay.isEmpty ? (nestedUser?.display_name ?? "") : flatDisplay

        let flatAvatar = (try? c.decodeIfPresent(String.self, forKey: .avatar)) ?? ""
        avatar = flatAvatar.isEmpty ? (nestedUser?.avatar ?? "") : flatAvatar

        token = (try? c.decodeIfPresent(String.self, forKey: .token)) ?? ""

        let flatDevId = (try? c.decodeIfPresent(String.self, forKey: .deviceId)) ?? ""
        deviceId = flatDevId.isEmpty ? (nestedDevice?.device_id ?? "") : flatDevId

        let flatDevName = (try? c.decodeIfPresent(String.self, forKey: .deviceName)) ?? ""
        deviceName = flatDevName.isEmpty ? (nestedDevice?.device_name ?? "") : flatDevName

        let flatVip = (try? c.decodeIfPresent(String.self, forKey: .virtualIp)) ?? ""
        virtualIp = flatVip.isEmpty ? (nestedDevice?.virtual_ip ?? "") : flatVip

        let flatCidr = (try? c.decodeIfPresent(String.self, forKey: .virtualCidr)) ?? ""
        virtualCidr = flatCidr.isEmpty ? (nestedDevice?.virtual_cidr ?? "") : flatCidr

        mesh = try? c.decodeIfPresent(ControlPlaneMeshInfo.self, forKey: .mesh)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        // Write BOTH Swift camelCase keys and Rust `nodedeck-mesh-daemon` canonical snake_case/nested keys
        // so NodeDeck.app and nodedeck-mesh-daemon share account.json seamlessly across upgrades.
        try c.encode(serverUrl, forKey: .serverUrl)
        try c.encode(serverUrl, forKey: .serverUrlSnake)
        try c.encode(username, forKey: .username)
        try c.encode(displayName, forKey: .displayName)
        try c.encode(avatar, forKey: .avatar)
        try c.encode(token, forKey: .token)
        try c.encode(deviceId, forKey: .deviceId)
        try c.encode(deviceName, forKey: .deviceName)
        try c.encode(virtualIp, forKey: .virtualIp)
        try c.encode(virtualCidr, forKey: .virtualCidr)
        try c.encodeIfPresent(mesh, forKey: .mesh)
        if isLoggedIn {
            try c.encode(
                NestedUser(username: username, display_name: displayName, avatar: avatar),
                forKey: .user
            )
            try c.encode(
                NestedDevice(
                    device_id: deviceId,
                    device_name: deviceName,
                    virtual_ip: virtualIp,
                    virtual_cidr: virtualCidr
                ),
                forKey: .device
            )
        }
    }
}

public enum ControlPlaneError: LocalizedError, Equatable, Sendable {
    case invalidURL
    case httpError(statusCode: Int, message: String)
    case serverError(String)

    public var httpStatusCode: Int? {
        switch self {
        case .httpError(let statusCode, _):
            return statusCode
        case .invalidURL, .serverError:
            return nil
        }
    }

    public var isUnauthorized: Bool {
        httpStatusCode == 401
    }

    public var isNotFound: Bool {
        httpStatusCode == 404
    }

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid Control Plane Server URL"
        case .httpError(_, let msg):
            return msg
        case .serverError(let msg):
            return msg
        }
    }
}

public final class ControlPlaneClient: Sendable {
    public static let defaultServerURL = "https://lockedflysher.duckdns.org:8443/nodedeck-api"

    private let session: URLSession

    public init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 15
        self.session = URLSession(configuration: cfg)
    }

    private func localHostCapabilities() -> (role: String, sunshineEnabled: Bool, httpPort: Int, httpsPort: Int, sshUser: String) {
        let running = SunshineHostManager.shared.currentState() == .running
        return (
            role: running ? "both" : "controller",
            sunshineEnabled: running,
            httpPort: 47989,
            httpsPort: 47984,
            sshUser: NSUserName()
        )
    }

    public func register(
        serverUrl: String,
        username: String,
        password: String,
        inviteCode: String,
        deviceId: String,
        deviceName: String
    ) async throws -> ControlPlaneStateResponse {
        let cap = localHostCapabilities()
        let payload: [String: Any] = [
            "username": username,
            "password": password,
            "invite_code": inviteCode,
            "device_id": deviceId,
            "device_name": deviceName,
            "platform": "macos",
            "role": cap.role,
            "ssh_user": cap.sshUser,
            "ssh_port": 22,
            "sunshine_http_port": cap.httpPort,
            "sunshine_https_port": cap.httpsPort,
            "sunshine_enabled": cap.sunshineEnabled,
            "lan_ips": EmbeddedEasyTierManager.discoverLanIPs(),
            "mac_addresses": WakeOnLan.discoverLocalMacAddresses()
        ]
        return try await postJSON(serverUrl: serverUrl, path: "/api/v1/auth/register", payload: payload, token: nil)
    }

    public func login(
        serverUrl: String,
        username: String,
        password: String,
        deviceId: String,
        deviceName: String
    ) async throws -> ControlPlaneStateResponse {
        let cap = localHostCapabilities()
        let payload: [String: Any] = [
            "username": username,
            "password": password,
            "device_id": deviceId,
            "device_name": deviceName,
            "platform": "macos",
            "role": cap.role,
            "ssh_user": cap.sshUser,
            "ssh_port": 22,
            "sunshine_http_port": cap.httpPort,
            "sunshine_https_port": cap.httpsPort,
            "sunshine_enabled": cap.sunshineEnabled,
            "lan_ips": EmbeddedEasyTierManager.discoverLanIPs(),
            "mac_addresses": WakeOnLan.discoverLocalMacAddresses()
        ]
        return try await postJSON(serverUrl: serverUrl, path: "/api/v1/auth/login", payload: payload, token: nil)
    }

    public func heartbeat(
        serverUrl: String,
        token: String,
        deviceName: String,
        meshIpv4: String
    ) async throws -> ControlPlaneStateResponse {
        let cap = localHostCapabilities()
        let payload: [String: Any] = [
            "device_name": deviceName,
            "platform": "macos",
            "role": cap.role,
            "ssh_user": cap.sshUser,
            "ssh_port": 22,
            "sunshine_http_port": cap.httpPort,
            "sunshine_https_port": cap.httpsPort,
            "sunshine_enabled": cap.sunshineEnabled,
            "lan_ips": EmbeddedEasyTierManager.discoverLanIPs(excludingSubnetOf: meshIpv4),
            "mac_addresses": WakeOnLan.discoverLocalMacAddresses()
        ]
        return try await postJSON(serverUrl: serverUrl, path: "/api/v1/devices/heartbeat", payload: payload, token: token)
    }

    public func registerClientCert(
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
            throw ControlPlaneError.httpError(
                statusCode: http.statusCode,
                message: Self.extractErrorMessage(from: data, statusCode: http.statusCode)
            )
        }
    }

    public func activateDevice(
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
            throw ControlPlaneError.httpError(
                statusCode: http.statusCode,
                message: Self.extractErrorMessage(from: data, statusCode: http.statusCode)
            )
        }
        return try JSONDecoder().decode(ControlPlaneActivateResponse.self, from: data)
    }

    public func getCommandStatus(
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
            throw ControlPlaneError.httpError(
                statusCode: http.statusCode,
                message: Self.extractErrorMessage(from: data, statusCode: http.statusCode)
            )
        }
        return try JSONDecoder().decode(ControlPlaneCommandStatus.self, from: data)
    }

    public func ackCommand(
        serverUrl: String,
        token: String,
        commandId: Int,
        status: String,
        result: [String: Any]
    ) async {
        let base = serverUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(base)/api/v1/commands/\(commandId)/ack") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = ["status": status, "result": result]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await session.data(for: req)
    }

    public func revokeDevice(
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
        let payload: [String: Any] = [
            "device_id": deviceId,
            "virtual_ip": virtualIp,
            "device_name": deviceName,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            // Treat HTTP 404 as idempotent success (device already removed on Cloud).
            if http.statusCode == 404 {
                return
            }
            throw ControlPlaneError.httpError(
                statusCode: http.statusCode,
                message: Self.extractErrorMessage(from: data, statusCode: http.statusCode)
            )
        }
    }

    public func logout(serverUrl: String, token: String) async {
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
            throw ControlPlaneError.httpError(
                statusCode: http.statusCode,
                message: Self.extractErrorMessage(from: data, statusCode: http.statusCode)
            )
        }
        return try JSONDecoder().decode(ControlPlaneStateResponse.self, from: data)
    }

    static func extractErrorMessage(from data: Data, statusCode: Int) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = obj["error"] as? String, !err.isEmpty {
            return err
        }
        if let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return text
        }
        return "HTTP \(statusCode)"
    }
}

public enum EmbeddedEasyTierManager {
    public static var appSupportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("NodeDeck", isDirectory: true)
    }

    public static var accountFileURL: URL {
        appSupportDir.appendingPathComponent("account.json")
    }

    public static var syncedAccountDevicesFileURL: URL {
        appSupportDir.appendingPathComponent("synced_account_devices.json")
    }

    public static func loadSyncedAccountDevices(from url: URL? = nil) -> [SyncedDeviceRef] {
        let target = url ?? syncedAccountDevicesFileURL
        guard let data = try? Data(contentsOf: target),
              let refs = try? JSONDecoder().decode([SyncedDeviceRef].self, from: data) else {
            return []
        }
        return refs
    }

    public static func saveSyncedAccountDevices(_ refs: [SyncedDeviceRef], to url: URL? = nil) {
        let target = url ?? syncedAccountDevicesFileURL
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(refs) {
            try? data.write(to: target, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        }
    }

    public static func clearSyncedAccountDevices(at url: URL? = nil) {
        let target = url ?? syncedAccountDevicesFileURL
        try? FileManager.default.removeItem(at: target)
    }

    public static var meshDirURL: URL {
        appSupportDir.appendingPathComponent("mesh", isDirectory: true)
    }

    public static var runtimeTomlURL: URL {
        meshDirURL.appendingPathComponent("runtime.toml")
    }

    public static var deviceIdKey: String { "nodedeck.controlPlane.deviceId" }

    public static func getOrCreateDeviceId() -> String {
        if let existing = UserDefaults.standard.string(forKey: deviceIdKey), !existing.isEmpty {
            return existing
        }
        let created = "macos-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased())"
        UserDefaults.standard.set(created, forKey: deviceIdKey)
        return created
    }

    public static func loadSession() -> AccountSession {
        guard let data = try? Data(contentsOf: accountFileURL),
              let sess = try? JSONDecoder().decode(AccountSession.self, from: data) else {
            return AccountSession()
        }
        return sess
    }

    public static func saveSession(_ session: AccountSession) {
        try? FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(session) {
            try? data.write(to: accountFileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: accountFileURL.path)
        }
    }

    public static func resolveEasyTierBinary() -> String? {
        var candidates: [String] = []
        if let bundlePath = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/easytier-core").path as String? {
            candidates.append(bundlePath)
        }
        candidates.append("/usr/local/bin/easytier-core")
        candidates.append("/opt/homebrew/bin/easytier-core")
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func discoverLanIPs(excludingSubnetOf meshIpv4: String = "") -> [String] {
        let prefix3: String
        let parts = meshIpv4.split(separator: "/").first?.split(separator: ".") ?? []
        if parts.count == 4 {
            prefix3 = "\(parts[0]).\(parts[1]).\(parts[2])."
        } else {
            prefix3 = ""
        }
        var results = Set<String>()
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let name = String(cString: current.pointee.ifa_name)
            if name.hasPrefix("en"),
               let sa = current.pointee.ifa_addr,
               sa.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    if !ip.hasPrefix("127.") && !ip.hasPrefix("169.254.") && (prefix3.isEmpty || !ip.hasPrefix(prefix3)) {
                        results.insert(ip)
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return results.sorted()
    }

    /// Expands seed URI(s) so UDP relay is tried first (avoiding TCP-over-TCP jitter on relay fallback)
    /// while keeping TCP as automatic fallback when UDP is firewalled.
    /// Delegated directly to Rust `nodedeck_core::expand_seed_uris` via UniFFI.
    public static func expandSeedUris(_ raw: String) -> [String] {
        ffiExpandSeedUris(raw: raw)
    }

    public static func writeRuntimeToml(for session: AccountSession) throws -> URL {
        guard let mesh = session.mesh else {
            throw ControlPlaneError.serverError("Missing mesh credentials in account session")
        }
        try FileManager.default.createDirectory(at: meshDirURL, withIntermediateDirectories: true)
        let port = max(1024, min(65535, mesh.listenPort))
        let peerBlocks = expandSeedUris(mesh.seedUri)
            .map { "[[peer]]\nuri = \"\($0)\"" }
            .joined(separator: "\n\n")
        let toml = """
        hostname = "\(session.deviceName.isEmpty ? "mac" : session.deviceName)"
        ipv4 = "\(session.virtualCidr)"
        listeners = ["udp://0.0.0.0:\(port)"]

        [network_identity]
        network_name = "\(mesh.networkName)"
        network_secret = "\(mesh.networkSecret)"

        \(peerBlocks)

        [flags]
        default_protocol = "udp"
        multi_thread = true
        latency_first = true
        disable_tcp_hole_punching = true
        disable_sym_hole_punching = true
        disable_upnp = true
        """
        try toml.write(to: runtimeTomlURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: runtimeTomlURL.path)
        return runtimeTomlURL
    }

    public static func readPublicMoonlightIdentity() -> (uniqueId: String, certPem: String)? {
        let mlDir = appSupportDir.appendingPathComponent("moonlight", isDirectory: true)
        let uidURL = mlDir.appendingPathComponent("uniqueid.txt")
        let certURL = mlDir.appendingPathComponent("client.crt")
        guard let uid = try? String(contentsOf: uidURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              let cert = try? String(contentsOf: certURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              !uid.isEmpty, cert.contains("BEGIN CERTIFICATE") else {
            return nil
        }
        return (uid, cert)
    }

    public static let systemDaemonBinDir = "/Library/Application Support/NodeDeck/bin"

    public static func resolveMeshDaemonBinary() -> String? {
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/nodedeck-mesh-daemon").path,
            "\(systemDaemonBinDir)/nodedeck-mesh-daemon",
            "/Applications/NodeDeck.app/Contents/Helpers/nodedeck-mesh-daemon",
            "/usr/local/bin/nodedeck-mesh-daemon"
        ]
        for p in candidates where FileManager.default.isExecutableFile(atPath: p) {
            return p
        }
        return nil
    }

    /// Returns true when the LaunchDaemon runs out of the decoupled system directory
    /// (`/Library/Application Support/NodeDeck/bin/`) so replacing `/Applications/NodeDeck.app`
    /// never drops the EasyTier mesh tunnel.
    public static func isAutoMeshDaemonDecoupled() -> Bool {
        let plistPath = "/Library/LaunchDaemons/io.nodedeck.mesh.plist"
        guard let txt = try? String(contentsOfFile: plistPath, encoding: .utf8) else {
            return false
        }
        return txt.contains("\(systemDaemonBinDir)/nodedeck-mesh-daemon")
    }

    /// Returns true once the self-healing pure-Rust `nodedeck-mesh-daemon` LaunchDaemon is installed,
    /// points directly at the unified `appSupportDir` (so rooms, guest mode, collab certs, and account
    /// switching share one state directory with NodeDeck.app), and runs a modern room-aware daemon build.
    public static func isAutoMeshDaemonInstalled() -> Bool {
        let plistPath = "/Library/LaunchDaemons/io.nodedeck.mesh.plist"
        guard let txt = try? String(contentsOfFile: plistPath, encoding: .utf8) else {
            return false
        }
        guard txt.contains("nodedeck-mesh-daemon"), txt.contains(appSupportDir.path) else {
            return false
        }
        let verMarker = appSupportDir.appendingPathComponent(".daemon-version")
        return FileManager.default.fileExists(atPath: verMarker.path)
    }

    /// Installs or upgrades the macOS system LaunchDaemon (`io.nodedeck.mesh`) ONCE via macOS Admin prompt.
    /// Copies `nodedeck-mesh-daemon`, `easytier-core`, and `easytier-cli` into `/Library/Application Support/NodeDeck/bin/`
    /// so future `/Applications/NodeDeck.app` replacements NEVER interrupt or tear down the running mesh.
    public static func installAndStartSystemMeshDaemon(tomlURL: URL) async throws {
        let daemonBin = resolveMeshDaemonBinary()
        guard let etBin = resolveEasyTierBinary() else {
            throw ControlPlaneError.serverError("Built-in easytier-core binary not found")
        }
        let etCliBin = resolveEasyTierCliBinary()
        let plistPath = "/Library/LaunchDaemons/io.nodedeck.mesh.plist"
        let stateDirPath = appSupportDir.path
        let escapedStateDir = stateDirPath.replacingOccurrences(of: "'", with: "'\\''")
        let escapedSysBin = systemDaemonBinDir.replacingOccurrences(of: "'", with: "'\\''")
        let xmlStateDir = stateDirPath
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let confDst = appSupportDir.appendingPathComponent("easytier-runtime.toml").path
        let escapedConfDst = confDst.replacingOccurrences(of: "'", with: "'\\''")
        let escapedSrc = tomlURL.path.replacingOccurrences(of: "'", with: "'\\''")
        let escapedEtSrc = etBin.replacingOccurrences(of: "'", with: "'\\''")

        var copyLines = "mkdir -p '\(escapedSysBin)' && cp -f '\(escapedEtSrc)' '\(escapedSysBin)/easytier-core.tmp' && chmod 755 '\(escapedSysBin)/easytier-core.tmp' && mv -f '\(escapedSysBin)/easytier-core.tmp' '\(escapedSysBin)/easytier-core' && "
        if let etCliBin {
            let escapedCliSrc = etCliBin.replacingOccurrences(of: "'", with: "'\\''")
            copyLines += "cp -f '\(escapedCliSrc)' '\(escapedSysBin)/easytier-cli.tmp' && chmod 755 '\(escapedSysBin)/easytier-cli.tmp' && mv -f '\(escapedSysBin)/easytier-cli.tmp' '\(escapedSysBin)/easytier-cli' && "
        }

        let programArgsXml: String
        if let daemonBin {
            let escapedDaemonSrc = daemonBin.replacingOccurrences(of: "'", with: "'\\''")
            copyLines += "cp -f '\(escapedDaemonSrc)' '\(escapedSysBin)/nodedeck-mesh-daemon.tmp' && chmod 755 '\(escapedSysBin)/nodedeck-mesh-daemon.tmp' && mv -f '\(escapedSysBin)/nodedeck-mesh-daemon.tmp' '\(escapedSysBin)/nodedeck-mesh-daemon' && "
            let decoupledDaemon = "\(systemDaemonBinDir)/nodedeck-mesh-daemon"
            let xmlDaemon = decoupledDaemon
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            programArgsXml = """
            <string>\(xmlDaemon)</string>
            <string>--state-dir</string>
            <string>\(xmlStateDir)</string>
            <string>daemon</string>
            """
        } else {
            let decoupledEt = "\(systemDaemonBinDir)/easytier-core"
            let xmlBin = decoupledEt
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            let xmlConf = confDst
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            programArgsXml = """
            <string>\(xmlBin)</string>
            <string>-c</string>
            <string>\(xmlConf)</string>
            """
        }

        let shellCmd = """
        mkdir -p '\(escapedStateDir)' && \
        \(copyLines)([ '\(escapedSrc)' != '\(escapedConfDst)' ] && cp '\(escapedSrc)' '\(escapedConfDst)' || true) && \
        launchctl bootout system '\(plistPath)' 2>/dev/null || true; \
        pkill -x nodedeck-mesh-daemon 2>/dev/null || true; \
        pkill -x easytier-core 2>/dev/null || true; \
        cat > '\(plistPath)' <<'PLIST'
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>Label</key><string>io.nodedeck.mesh</string>
          <key>ProgramArguments</key>
          <array>
            \(programArgsXml)
          </array>
          <key>RunAtLoad</key><true/>
          <key>KeepAlive</key><true/>
        </dict>
        </plist>
        PLIST
        chmod 644 '\(plistPath)' && launchctl bootstrap system '\(plistPath)'
        """
        let appleScript = "do shell script \"\(shellCmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", appleScript]
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "Authorization cancelled"
            throw ControlPlaneError.serverError(errText.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    public static func resolveEasyTierCliBinary() -> String? {
        var candidates: [String] = []
        candidates.append("\(systemDaemonBinDir)/easytier-cli")
        let bundleHelpers = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/easytier-cli").path
        candidates.append(bundleHelpers)
        candidates.append("/Applications/NodeDeck.app/Contents/Helpers/easytier-cli")
        candidates.append("/usr/local/bin/easytier-cli")
        candidates.append("/opt/homebrew/bin/easytier-cli")
        for p in candidates where FileManager.default.isExecutableFile(atPath: p) {
            return p
        }
        return nil
    }

    /// Queries local EasyTier daemon via `easytier-cli -o json peer` + `route` to resolve
    /// the real transport mode (P2P UDP / P2P TCP / UDP Relay / TCP Relay) for every mesh peer.
    public static func fetchLivePeerTransports(rpcPortal: String? = nil) -> [MeshPeerTransport] {
        guard let cli = resolveEasyTierCliBinary() else { return [] }
        let portalArgs: [String] = rpcPortal.map { ["-p", $0] } ?? []
        guard let peerData = runQuickCli(cli, args: portalArgs + ["-o", "json", "peer"]),
              let peerArr = (try? JSONSerialization.jsonObject(with: peerData)) as? [[String: Any]] else {
            return []
        }

        // Build hostname -> tunnel_proto map so relayed peers inherit their next-hop relay's protocol (udp vs tcp).
        var protoByHost: [String: String] = [:]
        var lossByHost: [String: Double] = [:]
        for item in peerArr {
            let h = (item["hostname"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let tp = (item["tunnel_proto"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !h.isEmpty, !tp.isEmpty, tp != "-" {
                protoByHost[h.lowercased()] = tp
            }
            if !h.isEmpty, let lossStr = item["loss_rate"] as? String {
                let cleaned = lossStr.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                if let val = Double(cleaned) {
                    lossByHost[h.lowercased()] = val
                }
            }
        }

        var nextHopByIp: [String: String] = [:]
        var nextHopByHost: [String: String] = [:]
        if let routeData = runQuickCli(cli, args: portalArgs + ["-o", "json", "route"]),
           let routeArr = (try? JSONSerialization.jsonObject(with: routeData)) as? [[String: Any]] {
            for r in routeArr {
                let ip = (r["ipv4"] as? String ?? "").components(separatedBy: "/").first ?? ""
                let h = (r["hostname"] as? String ?? "").lowercased()
                let nh = (r["next_hop_hostname"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !nh.isEmpty && nh != "DIRECT" && nh != "Local" {
                    if !ip.isEmpty { nextHopByIp[ip] = nh }
                    if !h.isEmpty { nextHopByHost[h] = nh }
                }
            }
        }

        var results: [MeshPeerTransport] = []
        for item in peerArr {
            let costRaw = (item["cost"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if costRaw.caseInsensitiveCompare("Local") == .orderedSame { continue }
            let ip = (item["ipv4"] as? String ?? "").components(separatedBy: "/").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let hostname = (item["hostname"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if ip.isEmpty && hostname.isEmpty { continue }

            let isP2P = costRaw.lowercased() == "p2p"
            var hopCount = isP2P ? 1 : 2
            if !isP2P, let open = costRaw.firstIndex(of: "("), let close = costRaw.firstIndex(of: ")"), open < close {
                let inner = String(costRaw[costRaw.index(after: open)..<close])
                if let n = Int(inner) { hopCount = n }
            }

            var proto = (item["tunnel_proto"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if proto == "-" { proto = "" }
            let relayVia = nextHopByIp[ip] ?? nextHopByHost[hostname.lowercased()] ?? ""
            if !isP2P && proto.isEmpty {
                if !relayVia.isEmpty, let hopProto = protoByHost[relayVia.lowercased()] {
                    proto = hopProto
                } else if let seedProto = protoByHost.first(where: { $0.key.contains("seed") || $0.key.contains("public") })?.value {
                    proto = seedProto
                }
            }

            let latMs: Double? = {
                if let s = item["lat_ms"] as? String { return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
                if let n = item["lat_ms"] as? Double { return n }
                return nil
            }()

            var lossPct: Double? = {
                if let s = item["loss_rate"] as? String {
                    let cleaned = s.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                    return Double(cleaned)
                }
                return nil
            }()
            if !isP2P && (lossPct == nil || lossPct == 0) {
                if !relayVia.isEmpty, let hopLoss = lossByHost[relayVia.lowercased()], hopLoss > 0 {
                    lossPct = hopLoss
                }
            }

            results.append(MeshPeerTransport(
                ipv4: ip,
                hostname: hostname,
                isP2P: isP2P,
                hopCount: hopCount,
                tunnelProto: proto,
                relayVia: relayVia,
                latencyMs: latMs,
                lossRatePct: lossPct
            ))
        }
        return results
    }

    public static func matchPeerTransport(
        peers: [MeshPeerTransport],
        address: String,
        alias: String? = nil
    ) -> MeshPeerTransport? {
        let addr = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !addr.isEmpty, let byIp = peers.first(where: { !$0.ipv4.isEmpty && $0.ipv4.lowercased() == addr }) {
            return byIp
        }
        if let alias = alias?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !alias.isEmpty {
            if let byHost = peers.first(where: { $0.hostname.lowercased() == alias }) {
                return byHost
            }
        }
        return nil
    }

    private static func runQuickCli(_ bin: String, args: [String]) -> Data? {
        let res = ProcessRunner.run(executable: bin, arguments: args, timeout: 1.5)
        guard res.status == 0, !res.stdout.isEmpty else { return nil }
        return Data(res.stdout.utf8)
    }
}

public struct MeshPeerTransport: Equatable, Sendable {
    public let ipv4: String
    public let hostname: String
    public let isP2P: Bool
    public let hopCount: Int
    public let tunnelProto: String
    public let relayVia: String
    public let latencyMs: Double?
    public let lossRatePct: Double?

    public init(
        ipv4: String,
        hostname: String,
        isP2P: Bool,
        hopCount: Int,
        tunnelProto: String,
        relayVia: String = "",
        latencyMs: Double? = nil,
        lossRatePct: Double? = nil
    ) {
        self.ipv4 = ipv4
        self.hostname = hostname
        self.isP2P = isP2P
        self.hopCount = hopCount
        self.tunnelProto = tunnelProto
        self.relayVia = relayVia
        self.latencyMs = latencyMs
        self.lossRatePct = lossRatePct
    }

    public var isTcpRelay: Bool {
        let p = tunnelProto.lowercased()
        return !isP2P && p.contains("tcp") && !p.contains("udp")
    }

    public var isUdpRelay: Bool {
        !isP2P && tunnelProto.lowercased().contains("udp")
    }

    public var shortBadge: String {
        let p = tunnelProto.lowercased()
        if isP2P {
            if p.contains("udp") { return "P2P · UDP" }
            if p.contains("tcp") { return "P2P · TCP" }
            if !p.isEmpty { return "P2P · \(p.uppercased())" }
            return "P2P"
        }
        if p.contains("udp") { return "UDP Relay" }
        if p.contains("tcp") { return "TCP Relay" }
        return "Relay(\(hopCount))"
    }

    public var detailedBadge: String {
        var parts = [shortBadge]
        if let lat = latencyMs, lat > 0 {
            parts.append("\(Int(lat.rounded()))ms")
        }
        if let loss = lossRatePct, loss >= 5.0 {
            parts.append("loss \(Int(loss.rounded()))%")
        }
        return parts.joined(separator: " · ")
    }
}
