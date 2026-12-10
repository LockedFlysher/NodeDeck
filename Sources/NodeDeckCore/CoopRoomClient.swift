import Foundation

public struct CoopRoomPortRule: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(protocolName):\(port)" }
    public let port: Int
    public let protocolName: String
    public let label: String
    public let connectAddress: String

    enum CodingKeys: String, CodingKey {
        case port
        case protocolName = "protocol"
        case label
        case connectAddress = "connect_address"
    }

    public init(port: Int, protocolName: String, label: String, connectAddress: String = "") {
        self.port = port
        self.protocolName = protocolName
        self.label = label
        self.connectAddress = connectAddress
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        port = try c.decode(Int.self, forKey: .port)
        protocolName = (try? c.decode(String.self, forKey: .protocolName)) ?? "tcp"
        label = (try? c.decode(String.self, forKey: .label)) ?? ""
        connectAddress = (try? c.decode(String.self, forKey: .connectAddress)) ?? ""
    }
}

public struct CoopRoomHostInfo: Codable, Equatable, Sendable {
    public let userId: Int
    public let username: String
    public let deviceId: String
    public let deviceName: String
    public let platform: String
    public let virtualIp: String
    public let online: Bool
    public let active: Bool

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case username
        case deviceId = "device_id"
        case deviceName = "device_name"
        case platform
        case virtualIp = "virtual_ip"
        case online
        case active
    }
}

public struct CoopRoomMemberInfo: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(userId):\(deviceId)" }
    public let userId: Int
    public let username: String
    public let deviceId: String
    public let deviceName: String
    public let platform: String
    public let virtualIp: String
    public let role: String
    public let isOwner: Bool
    public let isSelf: Bool
    public let active: Bool
    public let online: Bool
    public let lastSeen: Int

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case username
        case deviceId = "device_id"
        case deviceName = "device_name"
        case platform
        case virtualIp = "virtual_ip"
        case role
        case isOwner = "is_owner"
        case isSelf = "is_self"
        case active
        case online
        case lastSeen = "last_seen"
    }
}

public struct CoopRoomMeshInfo: Codable, Equatable, Sendable {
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

public struct CoopRoom: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let roomCode: String
    public let name: String
    public let gameName: String
    public let hasPassword: Bool
    public let ownerUserId: Int
    public let ownerUsername: String
    public let isOwner: Bool
    public let isHost: Bool
    public let myRole: String
    public let myVirtualIp: String
    public let myVirtualCidr: String
    public let isActiveOnThisDevice: Bool
    public let aclRevision: Int
    public let maxMembers: Int
    public let host: CoopRoomHostInfo?
    public let exposedPorts: [CoopRoomPortRule]
    public let mesh: CoopRoomMeshInfo
    public let members: [CoopRoomMemberInfo]

    enum CodingKeys: String, CodingKey {
        case id
        case roomCode = "room_code"
        case name
        case gameName = "game_name"
        case hasPassword = "has_password"
        case ownerUserId = "owner_user_id"
        case ownerUsername = "owner_username"
        case isOwner = "is_owner"
        case isHost = "is_host"
        case myRole = "my_role"
        case myVirtualIp = "my_virtual_ip"
        case myVirtualCidr = "my_virtual_cidr"
        case isActiveOnThisDevice = "is_active_on_this_device"
        case aclRevision = "acl_revision"
        case maxMembers = "max_members"
        case host
        case exposedPorts = "exposed_ports"
        case mesh
        case members
    }
}

private struct CoopRoomsListEnvelope: Decodable {
    let ok: Bool?
    let rooms: [CoopRoom]?
}

private struct CoopRoomSingleEnvelope: Decodable {
    let ok: Bool?
    let secretRotated: Bool?
    let room: CoopRoom?

    enum CodingKeys: String, CodingKey {
        case ok
        case secretRotated = "secret_rotated"
        case room
    }
}

private struct CoopErrorEnvelope: Decodable {
    let error: String?
}

public enum CoopRoomError: LocalizedError {
    case notLoggedIn
    case server(String)

    public var errorDescription: String? {
        switch self {
        case .notLoggedIn: return "请先登录 NodeDeck 账号 / Please sign in first"
        case .server(let msg): return msg
        }
    }
}

public enum CoopRoomClient {
    public static let roomRpcPortal = "127.0.0.1:15889"

    public static let gamePresets: [(name: String, ports: [CoopRoomPortRule])] = [
        ("Minecraft", [CoopRoomPortRule(port: 25565, protocolName: "tcp", label: "Minecraft")]),
        ("Project Zomboid", [
            CoopRoomPortRule(port: 16261, protocolName: "udp", label: "Zomboid Main"),
            CoopRoomPortRule(port: 16262, protocolName: "udp", label: "Zomboid Direct"),
        ]),
        ("Terraria", [CoopRoomPortRule(port: 7777, protocolName: "tcp", label: "Terraria")]),
        ("Palworld", [CoopRoomPortRule(port: 8211, protocolName: "udp", label: "Palworld")]),
        ("Stardew Valley", [CoopRoomPortRule(port: 24642, protocolName: "udp", label: "Stardew Valley")]),
        ("Factorio", [CoopRoomPortRule(port: 34197, protocolName: "udp", label: "Factorio")]),
        ("Custom", [CoopRoomPortRule(port: 25565, protocolName: "tcp", label: "Game")]),
    ]

    public static func listRooms(serverURL: String, token: String) async throws -> [CoopRoom] {
        let env: CoopRoomsListEnvelope = try await request(
            serverURL: serverURL, token: token, method: "GET", path: "/api/v1/rooms", body: nil
        )
        return env.rooms ?? []
    }

    public static func createRoom(
        serverURL: String,
        token: String,
        name: String,
        gameName: String,
        password: String,
        exposedPorts: [CoopRoomPortRule]
    ) async throws -> CoopRoom {
        let portsPayload: [[String: Any]] = exposedPorts.map {
            ["port": $0.port, "protocol": $0.protocolName, "label": $0.label]
        }
        let payload: [String: Any] = [
            "name": name,
            "game_name": gameName,
            "password": password,
            "exposed_ports": portsPayload,
            "activate": true,
        ]
        let env: CoopRoomSingleEnvelope = try await request(
            serverURL: serverURL, token: token, method: "POST", path: "/api/v1/rooms", body: payload
        )
        guard let room = env.room else { throw CoopRoomError.server("Empty room response") }
        return room
    }

    public static func joinRoom(
        serverURL: String,
        token: String,
        roomCode: String,
        password: String
    ) async throws -> CoopRoom {
        let payload: [String: Any] = [
            "room_code": roomCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            "password": password,
            "activate": true,
        ]
        let env: CoopRoomSingleEnvelope = try await request(
            serverURL: serverURL, token: token, method: "POST", path: "/api/v1/rooms/join", body: payload
        )
        guard let room = env.room else { throw CoopRoomError.server("Empty room response") }
        return room
    }

    public static func activateRoom(serverURL: String, token: String, roomId: String) async throws -> CoopRoom? {
        let env: CoopRoomSingleEnvelope = try await request(
            serverURL: serverURL, token: token, method: "POST", path: "/api/v1/rooms/\(roomId)/activate", body: [:]
        )
        return env.room
    }

    public static func deactivateRoom(serverURL: String, token: String, roomId: String) async throws -> CoopRoom? {
        let env: CoopRoomSingleEnvelope = try await request(
            serverURL: serverURL, token: token, method: "POST", path: "/api/v1/rooms/\(roomId)/deactivate", body: [:]
        )
        return env.room
    }

    public static func updatePorts(
        serverURL: String,
        token: String,
        roomId: String,
        exposedPorts: [CoopRoomPortRule]
    ) async throws -> CoopRoom? {
        let portsPayload: [[String: Any]] = exposedPorts.map {
            ["port": $0.port, "protocol": $0.protocolName, "label": $0.label]
        }
        let env: CoopRoomSingleEnvelope = try await request(
            serverURL: serverURL, token: token, method: "POST", path: "/api/v1/rooms/\(roomId)/ports",
            body: ["exposed_ports": portsPayload]
        )
        return env.room
    }

    public static func transferHost(
        serverURL: String,
        token: String,
        roomId: String,
        userId: Int,
        deviceId: String
    ) async throws -> CoopRoom? {
        let env: CoopRoomSingleEnvelope = try await request(
            serverURL: serverURL, token: token, method: "POST", path: "/api/v1/rooms/\(roomId)/transfer-host",
            body: ["user_id": userId, "device_id": deviceId]
        )
        return env.room
    }

    public static func kickMember(
        serverURL: String,
        token: String,
        roomId: String,
        userId: Int,
        deviceId: String
    ) async throws -> CoopRoom? {
        let env: CoopRoomSingleEnvelope = try await request(
            serverURL: serverURL, token: token, method: "POST", path: "/api/v1/rooms/\(roomId)/kick",
            body: ["user_id": userId, "device_id": deviceId]
        )
        return env.room
    }

    public static func leaveRoom(serverURL: String, token: String, roomId: String) async throws {
        let _: CoopRoomSingleEnvelope = try await request(
            serverURL: serverURL, token: token, method: "POST", path: "/api/v1/rooms/\(roomId)/leave", body: [:]
        )
    }

    public static func deleteRoom(serverURL: String, token: String, roomId: String) async throws {
        let _: CoopRoomSingleEnvelope = try await request(
            serverURL: serverURL, token: token, method: "DELETE", path: "/api/v1/rooms/\(roomId)", body: nil
        )
    }

    public static func fetchLiveRoomPeerTransports() -> [MeshPeerTransport] {
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/easytier-cli").path,
            "/Applications/NodeDeck.app/Contents/Helpers/easytier-cli",
            "/usr/local/bin/easytier-cli",
            "/opt/homebrew/bin/easytier-cli",
        ]
        guard let cli = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return []
        }
        func run(_ args: [String]) -> Data? {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: cli)
            proc.arguments = args
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            do { try proc.run() } catch { return nil }
            let deadline = Date().addingTimeInterval(1.2)
            while proc.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            if proc.isRunning { proc.terminate(); return nil }
            guard proc.terminationStatus == 0 else { return nil }
            return pipe.fileHandleForReading.readDataToEndOfFile()
        }
        guard let peerData = run(["-p", roomRpcPortal, "-o", "json", "peer"]),
              let peerArr = (try? JSONSerialization.jsonObject(with: peerData)) as? [[String: Any]] else {
            return []
        }
        var results: [MeshPeerTransport] = []
        for item in peerArr {
            let cost = (item["cost"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if cost.caseInsensitiveCompare("Local") == .orderedSame { continue }
            let ip = (item["ipv4"] as? String ?? "").components(separatedBy: "/").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let hostname = (item["hostname"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if ip.isEmpty && hostname.isEmpty { continue }
            let isP2P = cost.lowercased() == "p2p"
            let proto = (item["tunnel_proto"] as? String ?? "").lowercased()
            let latMs: Double? = {
                if let s = item["lat_ms"] as? String { return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
                if let n = item["lat_ms"] as? Double { return n }
                return nil
            }()
            results.append(MeshPeerTransport(
                ipv4: ip,
                hostname: hostname,
                isP2P: isP2P,
                hopCount: isP2P ? 1 : 2,
                tunnelProto: proto == "-" ? "" : proto,
                relayVia: "",
                latencyMs: latMs,
                lossRatePct: nil
            ))
        }
        return results
    }

    private static func request<T: Decodable>(
        serverURL: String,
        token: String,
        method: String,
        path: String,
        body: [String: Any]?
    ) async throws -> T {
        let base = serverURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !base.isEmpty, !token.isEmpty else { throw CoopRoomError.notLoggedIn }
        guard let url = URL(string: base + path) else { throw CoopRoomError.server("Invalid URL") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 15
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let msg = (try? JSONDecoder().decode(CoopErrorEnvelope.self, from: data).error)
                ?? String(data: data, encoding: .utf8)
                ?? "HTTP \(code)"
            throw CoopRoomError.server(msg)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
