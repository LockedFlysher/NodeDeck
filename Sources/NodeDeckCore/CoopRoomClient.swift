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
    public let displayName: String
    public let avatar: String
    public let deviceId: String
    public let deviceName: String
    public let platform: String
    public let virtualIp: String
    public let online: Bool
    public let active: Bool

    public var effectiveDisplayName: String {
        displayName.isEmpty ? username : displayName
    }

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case username
        case displayName = "display_name"
        case avatar
        case deviceId = "device_id"
        case deviceName = "device_name"
        case platform
        case virtualIp = "virtual_ip"
        case online
        case active
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        userId = (try? c.decode(Int.self, forKey: .userId)) ?? 0
        username = (try? c.decode(String.self, forKey: .username)) ?? ""
        displayName = (try? c.decode(String.self, forKey: .displayName)) ?? ""
        avatar = (try? c.decode(String.self, forKey: .avatar)) ?? ""
        deviceId = (try? c.decode(String.self, forKey: .deviceId)) ?? ""
        deviceName = (try? c.decode(String.self, forKey: .deviceName)) ?? ""
        platform = (try? c.decode(String.self, forKey: .platform)) ?? ""
        virtualIp = (try? c.decode(String.self, forKey: .virtualIp)) ?? ""
        online = (try? c.decode(Bool.self, forKey: .online)) ?? false
        active = (try? c.decode(Bool.self, forKey: .active)) ?? false
    }
}

public struct CoopRoomMemberInfo: Codable, Equatable, Identifiable, Sendable {
    public var id: String { isGuest ? "guest:\(guestId)" : "\(userId):\(deviceId)" }
    public let userId: Int
    public let guestId: Int
    public let isGuest: Bool
    public let username: String
    public let displayName: String
    public let avatar: String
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

    public var effectiveDisplayName: String {
        displayName.isEmpty ? username : displayName
    }

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case guestId = "guest_id"
        case isGuest = "is_guest"
        case username
        case displayName = "display_name"
        case avatar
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

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        userId = (try? c.decode(Int.self, forKey: .userId)) ?? 0
        guestId = (try? c.decode(Int.self, forKey: .guestId)) ?? 0
        isGuest = (try? c.decode(Bool.self, forKey: .isGuest)) ?? false
        username = (try? c.decode(String.self, forKey: .username)) ?? ""
        displayName = (try? c.decode(String.self, forKey: .displayName)) ?? ""
        avatar = (try? c.decode(String.self, forKey: .avatar)) ?? ""
        deviceId = (try? c.decode(String.self, forKey: .deviceId)) ?? ""
        deviceName = (try? c.decode(String.self, forKey: .deviceName)) ?? ""
        platform = (try? c.decode(String.self, forKey: .platform)) ?? ""
        virtualIp = (try? c.decode(String.self, forKey: .virtualIp)) ?? ""
        role = (try? c.decode(String.self, forKey: .role)) ?? "member"
        isOwner = (try? c.decode(Bool.self, forKey: .isOwner)) ?? false
        isSelf = (try? c.decode(Bool.self, forKey: .isSelf)) ?? false
        active = (try? c.decode(Bool.self, forKey: .active)) ?? false
        online = (try? c.decode(Bool.self, forKey: .online)) ?? false
        lastSeen = (try? c.decode(Int.self, forKey: .lastSeen)) ?? 0
    }
}

public struct CollabPeerCertInfo: Codable, Equatable, Sendable {
    public let displayName: String
    public let deviceName: String
    public let platform: String
    public let clientUuid: String
    public let certPem: String
    public let isGuest: Bool

    enum CodingKeys: String, CodingKey {
        case displayName = "display_name"
        case deviceName = "device_name"
        case platform
        case clientUuid = "client_uuid"
        case certPem = "cert_pem"
        case isGuest = "is_guest"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        displayName = (try? c.decode(String.self, forKey: .displayName)) ?? ""
        deviceName = (try? c.decode(String.self, forKey: .deviceName)) ?? ""
        platform = (try? c.decode(String.self, forKey: .platform)) ?? ""
        clientUuid = (try? c.decode(String.self, forKey: .clientUuid)) ?? ""
        certPem = (try? c.decode(String.self, forKey: .certPem)) ?? ""
        isGuest = (try? c.decode(Bool.self, forKey: .isGuest)) ?? false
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
    public let roomType: String
    public let status: String
    public let roomCode: String
    public let name: String
    public let gameName: String
    public let hasPassword: Bool
    public let ownerUserId: Int
    public let ownerUsername: String
    public let isOwner: Bool
    public let isHost: Bool
    public let isGuestViewer: Bool
    public let myRole: String
    public let myVirtualIp: String
    public let myVirtualCidr: String
    public let isActiveOnThisDevice: Bool
    public let aclRevision: Int
    public let maxMembers: Int
    public let hostSunshineHttpPort: Int
    public let collabPeer: CollabPeerCertInfo?
    public let host: CoopRoomHostInfo?
    public let exposedPorts: [CoopRoomPortRule]
    public let mesh: CoopRoomMeshInfo
    public let members: [CoopRoomMemberInfo]

    public var isCollab: Bool {
        roomType.caseInsensitiveCompare("collab") == .orderedSame
    }

    enum CodingKeys: String, CodingKey {
        case id
        case roomType = "room_type"
        case status
        case roomCode = "room_code"
        case name
        case gameName = "game_name"
        case hasPassword = "has_password"
        case ownerUserId = "owner_user_id"
        case ownerUsername = "owner_username"
        case isOwner = "is_owner"
        case isHost = "is_host"
        case isGuestViewer = "is_guest_viewer"
        case myRole = "my_role"
        case myVirtualIp = "my_virtual_ip"
        case myVirtualCidr = "my_virtual_cidr"
        case isActiveOnThisDevice = "is_active_on_this_device"
        case aclRevision = "acl_revision"
        case maxMembers = "max_members"
        case hostSunshineHttpPort = "host_sunshine_http_port"
        case collabPeer = "collab_peer"
        case host
        case exposedPorts = "exposed_ports"
        case mesh
        case members
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        roomType = (try? c.decode(String.self, forKey: .roomType)) ?? "game"
        status = (try? c.decode(String.self, forKey: .status)) ?? "active"
        roomCode = try c.decode(String.self, forKey: .roomCode)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        gameName = (try? c.decode(String.self, forKey: .gameName)) ?? ""
        hasPassword = (try? c.decode(Bool.self, forKey: .hasPassword)) ?? false
        ownerUserId = (try? c.decode(Int.self, forKey: .ownerUserId)) ?? 0
        ownerUsername = (try? c.decode(String.self, forKey: .ownerUsername)) ?? ""
        isOwner = (try? c.decode(Bool.self, forKey: .isOwner)) ?? false
        isHost = (try? c.decode(Bool.self, forKey: .isHost)) ?? false
        isGuestViewer = (try? c.decode(Bool.self, forKey: .isGuestViewer)) ?? false
        myRole = (try? c.decode(String.self, forKey: .myRole)) ?? "member"
        myVirtualIp = (try? c.decode(String.self, forKey: .myVirtualIp)) ?? ""
        myVirtualCidr = (try? c.decode(String.self, forKey: .myVirtualCidr)) ?? ""
        isActiveOnThisDevice = (try? c.decode(Bool.self, forKey: .isActiveOnThisDevice)) ?? false
        aclRevision = (try? c.decode(Int.self, forKey: .aclRevision)) ?? 1
        maxMembers = (try? c.decode(Int.self, forKey: .maxMembers)) ?? 16
        hostSunshineHttpPort = (try? c.decode(Int.self, forKey: .hostSunshineHttpPort)) ?? 47989
        collabPeer = try? c.decodeIfPresent(CollabPeerCertInfo.self, forKey: .collabPeer)
        host = try? c.decodeIfPresent(CoopRoomHostInfo.self, forKey: .host)
        exposedPorts = (try? c.decode([CoopRoomPortRule].self, forKey: .exposedPorts)) ?? []
        mesh = try c.decode(CoopRoomMeshInfo.self, forKey: .mesh)
        members = (try? c.decode([CoopRoomMemberInfo].self, forKey: .members)) ?? []
    }
}

public struct GuestRoomSession: Codable, Equatable, Sendable {
    public let serverUrl: String
    public let guestToken: String
    public let deviceName: String
    public var room: CoopRoom

    public init(serverUrl: String, guestToken: String, deviceName: String, room: CoopRoom) {
        self.serverUrl = serverUrl
        self.guestToken = guestToken
        self.deviceName = deviceName
        self.room = room
    }

    enum CodingKeys: String, CodingKey {
        case serverUrl = "server_url"
        case guestToken = "guest_token"
        case deviceName = "device_name"
        case room
    }
}

public struct GuestJoinResponse: Decodable, Sendable {
    public let ok: Bool?
    public let guestToken: String?
    public let room: CoopRoom?

    enum CodingKeys: String, CodingKey {
        case ok
        case guestToken = "guest_token"
        case room
    }
}

public struct CollabCreateResponse: Decodable, Sendable {
    public let ok: Bool?
    public let inviteCode: String
    public let shareUrl: String
    public let shareText: String
    public let room: CoopRoom?

    enum CodingKeys: String, CodingKey {
        case ok
        case inviteCode = "invite_code"
        case shareUrl = "share_url"
        case shareText = "share_text"
        case room
    }
}

public struct CollabInspectResponse: Decodable, Sendable {
    public let ok: Bool?
    public let roomType: String
    public let inviteCode: String
    public let inviterUsername: String
    public let roomName: String
    public let hostDeviceName: String
    public let hostPlatform: String
    public let hasPassword: Bool
    public let status: String
    public let shareUrl: String
    public let shareText: String

    enum CodingKeys: String, CodingKey {
        case ok
        case roomType = "room_type"
        case inviteCode = "invite_code"
        case inviterUsername = "inviter_username"
        case roomName = "room_name"
        case hostDeviceName = "host_device_name"
        case hostPlatform = "host_platform"
        case hasPassword = "has_password"
        case status
        case shareUrl = "share_url"
        case shareText = "share_text"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try? c.decode(Bool.self, forKey: .ok)
        roomType = (try? c.decode(String.self, forKey: .roomType)) ?? "collab"
        inviteCode = (try? c.decode(String.self, forKey: .inviteCode)) ?? ""
        inviterUsername = (try? c.decode(String.self, forKey: .inviterUsername)) ?? ""
        roomName = (try? c.decode(String.self, forKey: .roomName)) ?? ""
        hostDeviceName = (try? c.decode(String.self, forKey: .hostDeviceName)) ?? ""
        hostPlatform = (try? c.decode(String.self, forKey: .hostPlatform)) ?? ""
        hasPassword = (try? c.decode(Bool.self, forKey: .hasPassword)) ?? false
        status = (try? c.decode(String.self, forKey: .status)) ?? ""
        shareUrl = (try? c.decode(String.self, forKey: .shareUrl)) ?? ""
        shareText = (try? c.decode(String.self, forKey: .shareText)) ?? ""
    }
}

public struct ParsedNodeDeckInvite: Equatable, Sendable {
    public let kind: String // "collab" | "room"
    public let code: String
    public let inviter: String
    public let serverUrl: String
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
        deviceId: String,
        guestId: Int = 0
    ) async throws -> CoopRoom? {
        var payload: [String: Any] = ["user_id": userId, "device_id": deviceId]
        if guestId > 0 { payload["guest_id"] = guestId }
        let env: CoopRoomSingleEnvelope = try await request(
            serverURL: serverURL, token: token, method: "POST", path: "/api/v1/rooms/\(roomId)/kick",
            body: payload
        )
        return env.room
    }

    // MARK: - v3.0.0 Invite Link Parser, Accountless Guest Join & Cross-User Collab

    public static let defaultControlPlaneURL = "https://lockedflysher.duckdns.org:8443/nodedeck-api"

    /// Parses `nodedeck://collab?...`, `nodedeck://room?...`,
    /// `[nodedeck][用户名][邀请你来协作][C-XXXX] https://.../collab/C-XXXX`,
    /// `https://.../collab/C-XXXX`, or a raw code (`C-XXXX` / `K7M9P2`).
    public static func parseInviteLink(_ raw: String) -> ParsedNodeDeckInvite? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Custom URL scheme: nodedeck://collab?... or nodedeck://room?...
        if trimmed.lowercased().hasPrefix("nodedeck://"), let comps = URLComponents(string: trimmed) {
            let host = (comps.host ?? "").lowercased()
            let kind = (host == "collab") ? "collab" : "room"
            var code = ""
            var inviter = ""
            var server = ""
            for item in comps.queryItems ?? [] {
                switch item.name {
                case "code": code = (item.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                case "inviter": inviter = (item.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                case "server": server = (item.value ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
                default: break
                }
            }
            if !code.isEmpty {
                return ParsedNodeDeckInvite(
                    kind: kind,
                    code: code,
                    inviter: inviter,
                    serverUrl: server.isEmpty ? defaultControlPlaneURL : server
                )
            }
        }

        // 2. Bracket share format: [nodedeck][用户名][邀请你来协作][CODE] optional_url
        var bracketInviter = ""
        var bracketCode = ""
        var bracketKind = "room"
        if let regex = try? NSRegularExpression(pattern: "\\[([^\\]]+)\\]") {
            let ns = trimmed as NSString
            let matches = regex.matches(in: trimmed, range: NSRange(location: 0, length: ns.length))
            let parts = matches.map { ns.substring(with: $0.range(at: 1)) }
            if parts.count >= 4, parts[0].caseInsensitiveCompare("nodedeck") == .orderedSame {
                bracketInviter = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                let action = parts[2]
                bracketCode = parts[3].trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if action.contains("协作") || action.lowercased().contains("collab") || bracketCode.hasPrefix("C-") {
                    bracketKind = "collab"
                }
            }
        }

        // 3. Embedded HTTP/HTTPS URL: https://host/prefix/(collab|room)/CODE
        var urlServer = ""
        var urlCode = ""
        var urlKind = ""
        for tok in trimmed.components(separatedBy: .whitespacesAndNewlines) {
            let clean = tok.trimmingCharacters(in: CharacterSet(charactersIn: "()[]<>\"'"))
            guard clean.hasPrefix("http://") || clean.hasPrefix("https://") else { continue }
            if let r = clean.range(of: "/collab/") {
                urlServer = String(clean[..<r.lowerBound])
                urlCode = String(clean[r.upperBound...]).components(separatedBy: CharacterSet(charactersIn: "?#/")).first?.uppercased() ?? ""
                urlKind = "collab"
                break
            } else if let r = clean.range(of: "/room/") {
                urlServer = String(clean[..<r.lowerBound])
                urlCode = String(clean[r.upperBound...]).components(separatedBy: CharacterSet(charactersIn: "?#/")).first?.uppercased() ?? ""
                urlKind = "room"
                break
            }
        }

        // 3b. Extract from natural-language labels ("协作口令：C-XXXX" / "房间码：K7M9P2")
        var labeledCode = ""
        if bracketCode.isEmpty && urlCode.isEmpty {
            for marker in ["协作口令：", "协作口令:", "房间码：", "房间码:", "Code:", "code:"] {
                if let r = trimmed.range(of: marker) {
                    let after = trimmed[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                    let allowedChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
                    var chars = ""
                    for sc in after.unicodeScalars {
                        if allowedChars.contains(sc) { chars.unicodeScalars.append(sc) } else { break }
                    }
                    if chars.count >= 4 && chars.count <= 24 {
                        labeledCode = chars.uppercased()
                        break
                    }
                }
            }
        }

        let finalCode = !bracketCode.isEmpty ? bracketCode : (!urlCode.isEmpty ? urlCode : (!labeledCode.isEmpty ? labeledCode : trimmed.uppercased()))
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        guard finalCode.count >= 4, finalCode.count <= 24, finalCode.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return nil
        }
        let finalKind = !urlKind.isEmpty ? urlKind : (!bracketCode.isEmpty ? bracketKind : (finalCode.hasPrefix("C-") ? "collab" : "room"))
        return ParsedNodeDeckInvite(
            kind: finalKind,
            code: finalCode,
            inviter: bracketInviter,
            serverUrl: urlServer.isEmpty ? defaultControlPlaneURL : urlServer
        )
    }

    private static var guestRoomFileURL: URL {
        let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("NodeDeck", isDirectory: true)
        try? FileManager.default.createDirectory(at: appSup, withIntermediateDirectories: true)
        return appSup.appendingPathComponent("guest_room.json")
    }

    public static func loadGuestRoomSession() -> GuestRoomSession? {
        guard let data = try? Data(contentsOf: guestRoomFileURL) else { return nil }
        return try? JSONDecoder().decode(GuestRoomSession.self, from: data)
    }

    public static func saveGuestRoomSession(_ session: GuestRoomSession) {
        if let data = try? JSONEncoder().encode(session) {
            try? data.write(to: guestRoomFileURL, options: .atomic)
        }
    }

    public static func clearGuestRoomSession() {
        try? FileManager.default.removeItem(at: guestRoomFileURL)
    }

    public static func guestJoinRoom(
        serverURL: String,
        roomCode: String,
        password: String,
        guestName: String,
        deviceId: String,
        deviceName: String,
        platform: String = "macos"
    ) async throws -> GuestJoinResponse {
        let payload: [String: Any] = [
            "room_code": roomCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            "password": password,
            "guest_name": guestName,
            "device_id": deviceId,
            "device_name": deviceName,
            "platform": platform,
        ]
        return try await requestFlexible(
            serverURL: serverURL,
            bearerToken: nil,
            guestToken: nil,
            method: "POST",
            path: "/api/v1/rooms/guest-join",
            body: payload
        )
    }

    public static func guestGetRoom(serverURL: String, guestToken: String) async throws -> CoopRoom? {
        let env: CoopRoomSingleEnvelope = try await requestFlexible(
            serverURL: serverURL,
            bearerToken: nil,
            guestToken: guestToken,
            method: "GET",
            path: "/api/v1/guest/room",
            body: nil
        )
        return env.room
    }

    public static func guestLeaveRoom(serverURL: String, guestToken: String) async throws {
        let _: CoopRoomSingleEnvelope = try await requestFlexible(
            serverURL: serverURL,
            bearerToken: nil,
            guestToken: guestToken,
            method: "POST",
            path: "/api/v1/guest/room/leave",
            body: [:]
        )
    }

    public static func createCollab(
        serverURL: String,
        token: String,
        note: String,
        sunshineHttpPort: Int = 47989
    ) async throws -> CollabCreateResponse {
        let payload: [String: Any] = [
            "note": note,
            "sunshine_http_port": sunshineHttpPort,
        ]
        return try await request(
            serverURL: serverURL,
            token: token,
            method: "POST",
            path: "/api/v1/collab/create",
            body: payload
        )
    }

    public static func inspectCollab(serverURL: String, inviteCode: String) async throws -> CollabInspectResponse {
        let code = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return try await requestFlexible(
            serverURL: serverURL,
            bearerToken: nil,
            guestToken: nil,
            method: "GET",
            path: "/api/v1/collab/inspect/\(code)",
            body: nil
        )
    }

    public static func acceptCollab(
        serverURL: String,
        bearerToken: String?,
        inviteCode: String,
        guestName: String,
        deviceId: String,
        deviceName: String,
        platform: String,
        uniqueId: String,
        certPem: String
    ) async throws -> GuestJoinResponse {
        let payload: [String: Any] = [
            "invite_code": inviteCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            "guest_name": guestName,
            "device_id": deviceId,
            "device_name": deviceName,
            "platform": platform,
            "unique_id": uniqueId,
            "cert_pem": certPem,
        ]
        return try await requestFlexible(
            serverURL: serverURL,
            bearerToken: bearerToken,
            guestToken: nil,
            method: "POST",
            path: "/api/v1/collab/accept",
            body: payload
        )
    }

    public static func endCollab(
        serverURL: String,
        bearerToken: String?,
        guestToken: String?,
        roomId: String
    ) async throws {
        let _: CoopRoomSingleEnvelope = try await requestFlexible(
            serverURL: serverURL,
            bearerToken: bearerToken,
            guestToken: guestToken,
            method: "POST",
            path: "/api/v1/collab/\(roomId)/end",
            body: [:]
        )
    }

    private static func requestFlexible<T: Decodable>(
        serverURL: String,
        bearerToken: String?,
        guestToken: String?,
        method: String,
        path: String,
        body: [String: Any]?
    ) async throws -> T {
        let base = serverURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !base.isEmpty, let url = URL(string: base + path) else {
            throw CoopRoomError.server("Invalid URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 15
        if let bt = bearerToken, !bt.isEmpty {
            req.setValue("Bearer \(bt)", forHTTPHeaderField: "Authorization")
        }
        if let gt = guestToken, !gt.isEmpty {
            req.setValue(gt, forHTTPHeaderField: "X-NodeDeck-Guest-Token")
        }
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
            throw CoopRoomError.server("HTTP \(code): \(msg)")
        }
        return try JSONDecoder().decode(T.self, from: data)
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

    public struct ProfileUpdateResponse: Decodable, Sendable {
        public let ok: Bool?
        public let displayName: String?
        public let avatar: String?

        enum CodingKeys: String, CodingKey {
            case ok
            case displayName = "display_name"
            case avatar
        }
    }

    public static func updateAccountProfile(
        serverURL: String,
        token: String,
        displayName: String,
        avatar: String
    ) async throws -> ProfileUpdateResponse {
        try await request(
            serverURL: serverURL,
            token: token,
            method: "POST",
            path: "/api/v1/account/profile",
            body: ["display_name": displayName, "avatar": avatar]
        )
    }

    public static func updateGuestProfile(
        serverURL: String,
        guestToken: String,
        displayName: String,
        avatar: String
    ) async throws -> ProfileUpdateResponse {
        try await requestFlexible(
            serverURL: serverURL,
            bearerToken: nil,
            guestToken: guestToken,
            method: "POST",
            path: "/api/v1/guest/profile",
            body: ["display_name": displayName, "avatar": avatar]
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
