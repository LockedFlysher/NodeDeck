import Foundation

// MARK: - Cross-User Secure Co-op Rooms (iOS / iPadOS)

struct IOSCoopPortRule: Codable, Equatable, Identifiable {
    var id: String { "\(protocolName):\(port)" }
    let port: Int
    let protocolName: String
    let label: String
    let connectAddress: String

    enum CodingKeys: String, CodingKey {
        case port
        case protocolName = "protocol"
        case label
        case connectAddress = "connect_address"
    }

    init(port: Int, protocolName: String, label: String, connectAddress: String = "") {
        self.port = port
        self.protocolName = protocolName
        self.label = label
        self.connectAddress = connectAddress
    }
}

struct IOSCoopHostInfo: Codable, Equatable {
    let userId: Int
    let username: String
    let displayName: String
    let avatar: String
    let deviceId: String
    let deviceName: String
    let platform: String
    let virtualIp: String
    let online: Bool
    let active: Bool

    var effectiveDisplayName: String { displayName.isEmpty ? username : displayName }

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

    init(from decoder: Decoder) throws {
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

struct IOSCoopMemberInfo: Codable, Equatable, Identifiable {
    var id: String { isGuest ? "guest:\(guestId)" : "\(userId):\(deviceId)" }
    let userId: Int
    let guestId: Int
    let isGuest: Bool
    let username: String
    let displayName: String
    let avatar: String
    let deviceId: String
    let deviceName: String
    let platform: String
    let virtualIp: String
    let role: String
    let isOwner: Bool
    let isSelf: Bool
    let active: Bool
    let online: Bool

    var effectiveDisplayName: String { displayName.isEmpty ? username : displayName }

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
    }

    init(from decoder: Decoder) throws {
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
    }
}

struct IOSCoopRoom: Codable, Equatable, Identifiable {
    let id: String
    let roomType: String
    let status: String
    let roomCode: String
    let name: String
    let gameName: String
    let hasPassword: Bool
    let ownerUsername: String
    let isOwner: Bool
    let isHost: Bool
    let isGuestViewer: Bool
    let myRole: String
    let myVirtualIp: String
    let isActiveOnThisDevice: Bool
    let aclRevision: Int
    let maxMembers: Int
    let hostSunshineHttpPort: Int
    let host: IOSCoopHostInfo?
    let exposedPorts: [IOSCoopPortRule]
    let members: [IOSCoopMemberInfo]

    var isCollab: Bool { roomType.lowercased() == "collab" }

    enum CodingKeys: String, CodingKey {
        case id
        case roomType = "room_type"
        case status
        case roomCode = "room_code"
        case name
        case gameName = "game_name"
        case hasPassword = "has_password"
        case ownerUsername = "owner_username"
        case isOwner = "is_owner"
        case isHost = "is_host"
        case isGuestViewer = "is_guest_viewer"
        case myRole = "my_role"
        case myVirtualIp = "my_virtual_ip"
        case isActiveOnThisDevice = "is_active_on_this_device"
        case aclRevision = "acl_revision"
        case maxMembers = "max_members"
        case hostSunshineHttpPort = "host_sunshine_http_port"
        case host
        case exposedPorts = "exposed_ports"
        case members
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        roomType = (try? c.decode(String.self, forKey: .roomType)) ?? "game"
        status = (try? c.decode(String.self, forKey: .status)) ?? "active"
        roomCode = try c.decode(String.self, forKey: .roomCode)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        gameName = (try? c.decode(String.self, forKey: .gameName)) ?? ""
        hasPassword = (try? c.decode(Bool.self, forKey: .hasPassword)) ?? false
        ownerUsername = (try? c.decode(String.self, forKey: .ownerUsername)) ?? ""
        isOwner = (try? c.decode(Bool.self, forKey: .isOwner)) ?? false
        isHost = (try? c.decode(Bool.self, forKey: .isHost)) ?? false
        isGuestViewer = (try? c.decode(Bool.self, forKey: .isGuestViewer)) ?? false
        myRole = (try? c.decode(String.self, forKey: .myRole)) ?? "member"
        myVirtualIp = (try? c.decode(String.self, forKey: .myVirtualIp)) ?? ""
        isActiveOnThisDevice = (try? c.decode(Bool.self, forKey: .isActiveOnThisDevice)) ?? false
        aclRevision = (try? c.decode(Int.self, forKey: .aclRevision)) ?? 1
        maxMembers = (try? c.decode(Int.self, forKey: .maxMembers)) ?? 16
        hostSunshineHttpPort = (try? c.decode(Int.self, forKey: .hostSunshineHttpPort)) ?? 47989
        host = try? c.decodeIfPresent(IOSCoopHostInfo.self, forKey: .host)
        exposedPorts = (try? c.decode([IOSCoopPortRule].self, forKey: .exposedPorts)) ?? []
        members = (try? c.decode([IOSCoopMemberInfo].self, forKey: .members)) ?? []
    }
}

struct IOSCoopRoomsListResp: Decodable {
    let rooms: [IOSCoopRoom]?
}
struct IOSCoopRoomSingleResp: Decodable {
    let room: IOSCoopRoom?
    let guestToken: String?
    let error: String?
    enum CodingKeys: String, CodingKey {
        case room
        case guestToken = "guest_token"
        case error
    }
}
struct IOSCollabInspectResp: Decodable {
    let inviteCode: String
    let inviterUsername: String
    let hostDeviceName: String
    let hostPlatform: String
    let status: String
    enum CodingKeys: String, CodingKey {
        case inviteCode = "invite_code"
        case inviterUsername = "inviter_username"
        case hostDeviceName = "host_device_name"
        case hostPlatform = "host_platform"
        case status
    }
}

func parseIOSInvite(_ raw: String) -> (kind: String, code: String, server: String)? {
    let defaultSrv = "https://lockedflysher.duckdns.org:8443/nodedeck-api"
    guard let parsed = ffiParseNodedeckInviteLink(raw: raw, defaultServerUrl: defaultSrv) else {
        return nil
    }
    return (parsed.kind, parsed.code, parsed.serverUrl)
}
