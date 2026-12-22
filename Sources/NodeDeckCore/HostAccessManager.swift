import CryptoKit
import Foundation
import os

public struct AuthorizedPeerClient: Codable, Equatable, Identifiable, Sendable {
    public var id: String { clientToken }
    public let clientId: String
    public let deviceName: String
    public let clientToken: String
    public let certPem: String
    public let authorizedAt: TimeInterval

    public init(
        clientId: String,
        deviceName: String,
        clientToken: String,
        certPem: String,
        authorizedAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.clientId = clientId
        self.deviceName = deviceName
        self.clientToken = clientToken
        self.certPem = certPem
        self.authorizedAt = authorizedAt
    }
}

public enum HostAccessVerifyResult: Equatable, Sendable {
    case ok
    case wrongPassword
    case rateLimited
}

/// Strictly local per-host Remote Access Password & Authorized Client Token store.
/// NEVER uploaded to the Control Plane: friends sharing the same mesh account for LAN gaming
/// cannot remote-control, browse files, or read the clipboard of this host without entering
/// this local access password first.
public final class HostAccessManager: @unchecked Sendable {
    public static let shared = HostAccessManager()

    private struct DiskPayload: Codable {
        var password: String
        var authorizedClients: [AuthorizedPeerClient]
        var requirePasswordForSameAccount: Bool?
    }

    private struct State {
        var password: String
        var authorizedClients: [AuthorizedPeerClient]
        var requirePasswordForSameAccount: Bool = false
        var ephemeralClients: [String: AuthorizedPeerClient] = [:]
        var failedAttemptsByIP: [String: [TimeInterval]] = [:]
    }

    private let fileURL: URL
    private let lock: OSAllocatedUnfairLock<State>

    private static func backupURL(for url: URL) -> URL {
        URL(fileURLWithPath: url.path + ".bak")
    }

    private static func decodePayloadTolerant(from data: Data) -> DiskPayload? {
        if let decoded = try? JSONDecoder().decode(DiskPayload.self, from: data),
           !decoded.password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return DiskPayload(
                password: decoded.password.trimmingCharacters(in: .whitespacesAndNewlines),
                authorizedClients: decoded.authorizedClients,
                requirePasswordForSameAccount: decoded.requirePasswordForSameAccount ?? false
            )
        }
        // Tolerant JSON fallback so schema updates never regenerate or wipe the user's password
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawPwd = obj["password"] as? String else {
            return nil
        }
        let pwd = rawPwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pwd.isEmpty else { return nil }
        let requireSameAcct = (obj["requirePasswordForSameAccount"] as? Bool)
            ?? (obj["require_password_for_same_account"] as? Bool)
            ?? false
        let rawList = (obj["authorizedClients"] as? [[String: Any]])
            ?? (obj["authorized_clients"] as? [[String: Any]])
            ?? []
        let clients: [AuthorizedPeerClient] = rawList.compactMap { item in
            let tok = (item["clientToken"] as? String) ?? (item["client_token"] as? String) ?? ""
            guard !tok.isEmpty else { return nil }
            let cid = (item["clientId"] as? String) ?? (item["client_id"] as? String) ?? ""
            let dname = (item["deviceName"] as? String) ?? (item["device_name"] as? String) ?? "NodeDeck Client"
            let pem = (item["certPem"] as? String) ?? (item["cert_pem"] as? String) ?? ""
            let ts = (item["authorizedAt"] as? Double) ?? (item["authorized_at"] as? Double) ?? Date().timeIntervalSince1970
            return AuthorizedPeerClient(
                clientId: cid,
                deviceName: dname,
                clientToken: tok,
                certPem: pem,
                authorizedAt: ts
            )
        }
        return DiskPayload(
            password: pwd,
            authorizedClients: clients,
            requirePasswordForSameAccount: requireSameAcct
        )
    }

    public init(fileURL: URL? = nil) {
        let resolvedURL = fileURL ?? Self.defaultFileURL()
        self.fileURL = resolvedURL
        let bakURL = Self.backupURL(for: resolvedURL)

        if let data = try? Data(contentsOf: resolvedURL),
           let decoded = Self.decodePayloadTolerant(from: data) {
            self.lock = OSAllocatedUnfairLock(initialState: State(
                password: decoded.password,
                authorizedClients: decoded.authorizedClients,
                requirePasswordForSameAccount: decoded.requirePasswordForSameAccount ?? false
            ))
            if !FileManager.default.fileExists(atPath: bakURL.path) {
                Self.persistSingle(decoded, to: bakURL)
            }
        } else if let data = try? Data(contentsOf: bakURL),
                  let decoded = Self.decodePayloadTolerant(from: data) {
            self.lock = OSAllocatedUnfairLock(initialState: State(
                password: decoded.password,
                authorizedClients: decoded.authorizedClients,
                requirePasswordForSameAccount: decoded.requirePasswordForSameAccount ?? false
            ))
            Self.persistSingle(decoded, to: resolvedURL)
        } else {
            let generated = Self.generateAccessCode()
            let initial = State(password: generated, authorizedClients: [], requirePasswordForSameAccount: false)
            self.lock = OSAllocatedUnfairLock(initialState: initial)
            Self.persist(DiskPayload(password: generated, authorizedClients: [], requirePasswordForSameAccount: false), to: resolvedURL)
        }
    }

    public static func defaultFileURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("NodeDeck", isDirectory: true)
            .appendingPathComponent("host_access.json")
    }

    /// Generates an 8-character human-readable access code (e.g. `7K4M-9P2X`) using SecRandomCopyBytes.
    public static func generateAccessCode() -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var bytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let chars = bytes.map { alphabet[Int($0) % alphabet.count] }
        return "\(String(chars[0..<4]))-\(String(chars[4..<8]))"
    }

    private static func generateClientToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func persistSingle(_ payload: DiskPayload, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(payload) {
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    private static func persist(_ payload: DiskPayload, to url: URL) {
        persistSingle(payload, to: url)
        persistSingle(payload, to: backupURL(for: url))
    }

    public var currentPassword: String {
        lock.withLock { $0.password }
    }

    public var authorizedClients: [AuthorizedPeerClient] {
        lock.withLock { $0.authorizedClients }
    }

    /// When `false` (default), same-account devices authenticating with a valid `X-NodeDeck-Mesh-Auth`
    /// over the private mesh (`10.99.x.x` / loopback) can connect directly without a secondary password.
    /// When `true`, even same-account devices must enter this host's local access password first.
    public var requirePasswordForSameAccount: Bool {
        get { lock.withLock { $0.requirePasswordForSameAccount } }
        set { setRequirePasswordForSameAccount(newValue) }
    }

    public func setRequirePasswordForSameAccount(_ required: Bool) {
        let payload: DiskPayload = lock.withLock { st in
            st.requirePasswordForSameAccount = required
            return DiskPayload(
                password: st.password,
                authorizedClients: st.authorizedClients,
                requirePasswordForSameAccount: st.requirePasswordForSameAccount
            )
        }
        Self.persist(payload, to: fileURL)
    }

    public func setPassword(_ newPassword: String, revokeExisting: Bool = true) -> Bool {
        let trimmed = newPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4, trimmed.count <= 64 else { return false }
        let payload: DiskPayload = lock.withLock { st in
            st.password = trimmed
            if revokeExisting {
                st.authorizedClients.removeAll()
                st.ephemeralClients.removeAll()
            }
            return DiskPayload(
                password: st.password,
                authorizedClients: st.authorizedClients,
                requirePasswordForSameAccount: st.requirePasswordForSameAccount
            )
        }
        Self.persist(payload, to: fileURL)
        return true
    }

    @discardableResult
    public func regeneratePassword(revokeExisting: Bool = true) -> String {
        let next = Self.generateAccessCode()
        _ = setPassword(next, revokeExisting: revokeExisting)
        return next
    }

    public func revokeAllClients() {
        let payload: DiskPayload = lock.withLock { st in
            st.authorizedClients.removeAll()
            st.ephemeralClients.removeAll()
            return DiskPayload(
                password: st.password,
                authorizedClients: [],
                requirePasswordForSameAccount: st.requirePasswordForSameAccount
            )
        }
        Self.persist(payload, to: fileURL)
    }

    /// Constant-time password verification with per-IP brute-force rate limiting (5 fails / 60s).
    public func verifyPassword(_ candidate: String, peerIP: String) -> HostAccessVerifyResult {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = Date().timeIntervalSince1970
        return lock.withLock { st in
            var recent = (st.failedAttemptsByIP[peerIP] ?? []).filter { now - $0 < 60.0 }
            if recent.count >= 5 {
                st.failedAttemptsByIP[peerIP] = recent
                return .rateLimited
            }
            if PeerFileAgentProtocol.constantTimeEquals(trimmed, st.password) {
                st.failedAttemptsByIP[peerIP] = []
                return .ok
            }
            recent.append(now)
            st.failedAttemptsByIP[peerIP] = recent
            return .wrongPassword
        }
    }

    /// Issues a client token after password verification (or same-account auto-trust).
    /// When `remember == false`, token is held strictly in memory for the current session only.
    public func issueClientToken(
        clientId: String,
        deviceName: String,
        certPem: String,
        remember: Bool
    ) -> String {
        let token = Self.generateClientToken()
        let entry = AuthorizedPeerClient(
            clientId: clientId.trimmingCharacters(in: .whitespacesAndNewlines),
            deviceName: deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "NodeDeck Client" : deviceName.trimmingCharacters(in: .whitespacesAndNewlines),
            clientToken: token,
            certPem: certPem.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let diskPayload: DiskPayload? = lock.withLock { st in
            if remember {
                if !entry.clientId.isEmpty {
                    st.authorizedClients.removeAll { $0.clientId == entry.clientId }
                }
                st.authorizedClients.append(entry)
                return DiskPayload(
                    password: st.password,
                    authorizedClients: st.authorizedClients,
                    requirePasswordForSameAccount: st.requirePasswordForSameAccount
                )
            } else {
                st.ephemeralClients[token] = entry
                return nil
            }
        }
        if let diskPayload {
            Self.persist(diskPayload, to: fileURL)
        }
        return token
    }

    public func isAuthorized(clientToken: String) -> Bool {
        let trimmed = clientToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return lock.withLock { st in
            if st.ephemeralClients.keys.contains(where: { PeerFileAgentProtocol.constantTimeEquals($0, trimmed) }) {
                return true
            }
            return st.authorizedClients.contains { PeerFileAgentProtocol.constantTimeEquals($0.clientToken, trimmed) }
        }
    }

    /// Promotes an active ephemeral one-time token into a persisted remembered client authorization.
    @discardableResult
    public func promoteToRemembered(clientToken: String) -> Bool {
        let trimmed = clientToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let payload: DiskPayload? = lock.withLock { st in
            if st.authorizedClients.contains(where: { PeerFileAgentProtocol.constantTimeEquals($0.clientToken, trimmed) }) {
                return DiskPayload(
                    password: st.password,
                    authorizedClients: st.authorizedClients,
                    requirePasswordForSameAccount: st.requirePasswordForSameAccount
                )
            }
            guard let key = st.ephemeralClients.keys.first(where: { PeerFileAgentProtocol.constantTimeEquals($0, trimmed) }),
                  let entry = st.ephemeralClients.removeValue(forKey: key) else {
                return nil
            }
            if !entry.clientId.isEmpty {
                st.authorizedClients.removeAll { $0.clientId == entry.clientId }
            }
            st.authorizedClients.append(entry)
            return DiskPayload(
                password: st.password,
                authorizedClients: st.authorizedClients,
                requirePasswordForSameAccount: st.requirePasswordForSameAccount
            )
        }
        if let payload {
            Self.persist(payload, to: fileURL)
            return true
        }
        return false
    }

    /// Revokes a specific client token (persisted or ephemeral) and returns its associated Sunshine cert PEM (if any).
    @discardableResult
    public func revokeClientToken(_ clientToken: String) -> String? {
        let trimmed = clientToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let (certPem, diskPayload): (String?, DiskPayload?) = lock.withLock { st in
            if let key = st.ephemeralClients.keys.first(where: { PeerFileAgentProtocol.constantTimeEquals($0, trimmed) }),
               let removed = st.ephemeralClients.removeValue(forKey: key) {
                return (removed.certPem.isEmpty ? nil : removed.certPem, nil)
            }
            if let idx = st.authorizedClients.firstIndex(where: { PeerFileAgentProtocol.constantTimeEquals($0.clientToken, trimmed) }) {
                let removed = st.authorizedClients.remove(at: idx)
                return (
                    removed.certPem.isEmpty ? nil : removed.certPem,
                    DiskPayload(
                        password: st.password,
                        authorizedClients: st.authorizedClients,
                        requirePasswordForSameAccount: st.requirePasswordForSameAccount
                    )
                )
            }
            return (nil, nil)
        }
        if let diskPayload {
            Self.persist(diskPayload, to: fileURL)
        }
        return certPem
    }
}

/// Client-side store of remembered remote host authorization tokens (stored strictly on the client).
public final class RememberedHostAuthStore: @unchecked Sendable {
    public static let shared = RememberedHostAuthStore()

    private let fileURL: URL
    private let lock: OSAllocatedUnfairLock<[String: String]>

    public init(fileURL: URL? = nil) {
        let url = fileURL ?? Self.defaultFileURL()
        self.fileURL = url
        let initial: [String: String]
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            initial = decoded
        } else {
            initial = [:]
        }
        self.lock = OSAllocatedUnfairLock(initialState: initial)
    }

    public static func defaultFileURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("NodeDeck", isDirectory: true)
            .appendingPathComponent("remembered_host_tokens.json")
    }

    private func normalizedKeys(_ keys: [String]) -> [String] {
        keys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    public func token(forKeys keys: [String]) -> String? {
        let norm = normalizedKeys(keys)
        guard !norm.isEmpty else { return nil }
        return lock.withLock { map in
            for k in norm {
                if let tok = map[k], !tok.isEmpty {
                    return tok
                }
            }
            return nil
        }
    }

    public func save(token: String, forKeys keys: [String]) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let norm = normalizedKeys(keys)
        guard !trimmed.isEmpty, !norm.isEmpty else { return }
        let snapshot: [String: String] = lock.withLock { map in
            for k in norm {
                map[k] = trimmed
            }
            return map
        }
        persist(snapshot)
    }

    public func remove(forKeys keys: [String]) {
        let norm = normalizedKeys(keys)
        guard !norm.isEmpty else { return }
        let snapshot: [String: String] = lock.withLock { map in
            for k in norm {
                map.removeValue(forKey: k)
            }
            return map
        }
        persist(snapshot)
    }

    public func clearAll() {
        let empty: [String: String] = lock.withLock { map in
            map.removeAll()
            return [:]
        }
        persist(empty)
    }

    private func persist(_ map: [String: String]) {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }
}
