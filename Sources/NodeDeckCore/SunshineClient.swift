import CMoonlightCommon
import CryptoKit
import Foundation
import Security

public struct SunshineHostConfig: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var hostAlias: String
    public var address: String
    public var httpPort: Int
    public var httpsPort: Int
    public var serverName: String
    public var serverCertPEM: String?
    public var isPaired: Bool

    public init(
        id: UUID = UUID(),
        hostAlias: String,
        address: String,
        httpPort: Int = 47989,
        httpsPort: Int = 47984,
        serverName: String = "",
        serverCertPEM: String? = nil,
        isPaired: Bool = false
    ) {
        self.id = id
        self.hostAlias = hostAlias
        self.address = address
        self.httpPort = httpPort
        self.httpsPort = httpsPort
        self.serverName = serverName
        self.serverCertPEM = serverCertPEM
        self.isPaired = isPaired
    }

    public var webUIURLString: String {
        "https://\(address):\(httpPort + 1)"
    }
}

public struct SunshineServerInfo: Equatable, Sendable {
    public let hostname: String
    public let appVersion: String
    public let gfeVersion: String
    public let httpsPort: Int
    public let pairStatus: Bool
    public let currentGame: Int
    public let serverCodecModeSupport: Int
}

public struct SunshineApp: Identifiable, Equatable, Sendable {
    public let id: Int
    public let title: String
}

public struct SunshineLaunchSession: Sendable {
    public let address: String
    public let httpPort: Int
    public let httpsPort: Int
    public let appVersion: String
    public let gfeVersion: String
    public let serverCodecModeSupport: Int
    public let rtspSessionURL: String
    public let rikey: Data
    public let rikeyId: Int32
    public let appId: Int
    public let appTitle: String
}

public enum SunshineError: LocalizedError {
    case identityCreationFailed
    case networkError(String)
    case invalidResponse(String)
    case pairingFailed(String)
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .identityCreationFailed:
            return "Failed to generate local Moonlight client TLS certificate."
        case .networkError(let msg):
            return "Sunshine connection failed: \(msg)"
        case .invalidResponse(let msg):
            return "Invalid Sunshine response: \(msg)"
        case .pairingFailed(let msg):
            return "Sunshine pairing failed: \(msg)"
        case .launchFailed(let msg):
            return "Failed to launch Sunshine stream: \(msg)"
        }
    }
}

public final class SunshineClient: @unchecked Sendable {
    public static let shared = SunshineClient()

    private let p12Password = "nodedeck-moonlight"
    private let lock = NSLock()
    private var cachedCertPEM: String?
    private var cachedCertPath: String?
    private var cachedKeyPath: String?
    private var cachedUniqueId: String?
    private var cachedSession: URLSession?

    private init() {}

    public static var storageDirectoryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NodeDeck/moonlight")
    }

    public static var hostsConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NodeDeck/sunshine-hosts.json")
    }

    public static func loadSavedHosts(from url: URL = hostsConfigURL) -> [SunshineHostConfig] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([SunshineHostConfig].self, from: data)
        else {
            return []
        }
        return decoded
    }

    public static func saveHosts(_ hosts: [SunshineHostConfig], to url: URL = hostsConfigURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(hosts)
        try data.write(to: url, options: .atomic)
    }

    // MARK: - Client Identity (Cert + Key + PKCS12 + UniqueID)

    public func ensurePublicIdentity() -> (uniqueId: String, certPem: String)? {
        guard let id = try? ensureIdentity() else { return nil }
        return (id.uniqueId, id.certPEM)
    }

    private func ensureIdentity() throws -> (certPEM: String, uniqueId: String, session: URLSession) {
        lock.lock()
        if let cert = cachedCertPEM, let uid = cachedUniqueId, let sess = cachedSession {
            lock.unlock()
            return (cert, uid, sess)
        }
        lock.unlock()

        let dir = Self.storageDirectoryURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let certURL = dir.appendingPathComponent("client.crt")
        let keyURL = dir.appendingPathComponent("client.key")
        let p12URL = dir.appendingPathComponent("client.p12")
        let uidURL = dir.appendingPathComponent("uniqueid.txt")

        if !FileManager.default.fileExists(atPath: certURL.path) ||
            !FileManager.default.fileExists(atPath: keyURL.path) ||
            !FileManager.default.fileExists(atPath: p12URL.path) {
            let rc = nd_generate_client_identity(certURL.path, keyURL.path, p12URL.path, p12Password)
            guard rc == 0 else {
                throw SunshineError.identityCreationFailed
            }
        }

        let uniqueId: String
        if let existing = try? String(contentsOf: uidURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
            uniqueId = existing
        } else {
            let randomHex = Self.randomBytes(count: 8).map { String(format: "%02x", $0) }.joined()
            try randomHex.write(to: uidURL, atomically: true, encoding: .utf8)
            uniqueId = randomHex
        }

        guard let certPEM = try? String(contentsOf: certURL, encoding: .utf8),
              FileManager.default.fileExists(atPath: keyURL.path)
        else {
            throw SunshineError.identityCreationFailed
        }

        // Plain ephemeral URLSession for HTTP requests; HTTPS mTLS uses /usr/bin/curl directly with
        // client.crt + client.key so macOS login Keychain / SecurityAgent NEVER blocks on ACL prompts.
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config)

        lock.lock()
        cachedCertPEM = certPEM
        cachedCertPath = certURL.path
        cachedKeyPath = keyURL.path
        cachedUniqueId = uniqueId
        cachedSession = session
        lock.unlock()

        return (certPEM, uniqueId, session)
    }

    // MARK: - API Calls

    /// Validates Sunshine / GameStream XML `<root status_code="...">` matching official
    /// `moonlight-qt` `NvHTTP::verifyResponseStatus`. Returns `(statusCode, statusMessage)`.
    /// Surfaces Sunshine's exact error message + optional `<sunshine_error_hint>` without masking.
    public static func parseResponseStatus(_ xml: String) -> (statusCode: Int, statusMessage: String) {
        let root = SimpleXMLParser.parse(xml)
        let code = Int(root.attributes["status_code"] ?? "") ?? -1
        let rawMsg = (root.attributes["status_message"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hint = (root.firstText("sunshine_error_hint") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let errCode = (root.firstText("sunshine_error_code") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var msg = rawMsg
        if !errCode.isEmpty && !msg.contains(errCode) {
            msg = msg.isEmpty ? errCode : "[\(errCode)] \(msg)"
        }
        if !hint.isEmpty && !msg.contains(hint) {
            msg = msg.isEmpty ? hint : "\(msg) (\(hint))"
        }
        return (code, msg)
    }

    /// Official `moonlight-qt` `NvHTTP::getCurrentGame` semantics:
    /// only treat `currentgame` as active when `<state>` ends with `_SERVER_BUSY` (or `<state>` is absent).
    private static func effectiveCurrentGame(from root: SimpleXMLNode) -> Int {
        let state = (root.firstText("state") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !state.isEmpty && !state.hasSuffix("_SERVER_BUSY") {
            return 0
        }
        return Int(root.firstText("currentgame") ?? "") ?? 0
    }

    public func fetchServerInfo(address: String, httpPort: Int = 47989) async throws -> SunshineServerInfo {
        let (_, uniqueId, session) = try ensureIdentity()
        let query = ["uniqueid": uniqueId, "uuid": UUID().uuidString.replacingOccurrences(of: "-", with: "")]
        let httpsGuess = max(1, httpPort - 5)

        // Official moonlight-qt paved path: query HTTPS mTLS /serverinfo first (1 round-trip gets true
        // PairStatus, state, currentgame, HttpsPort, ServerCodecModeSupport). Fall back to HTTP only on
        // 401/unpaired or transport failure (e.g. non-standard HttpsPort offset).
        var httpsRoot: SimpleXMLNode?
        var httpRoot: SimpleXMLNode?

        if let httpsXML = try? await requestXML(
            session: session,
            scheme: "https",
            address: address,
            port: httpsGuess,
            path: "/serverinfo",
            query: query,
            timeout: 5
        ), httpsXML.contains("<root") {
            let parsed = SimpleXMLParser.parse(httpsXML)
            let code = Int(parsed.attributes["status_code"] ?? "") ?? 200
            if code == 200 {
                httpsRoot = parsed
            }
        }

        if httpsRoot == nil {
            let httpXML = try await requestXML(
                session: session,
                scheme: "http",
                address: address,
                port: httpPort,
                path: "/serverinfo",
                query: query
            )
            let parsedHttp = SimpleXMLParser.parse(httpXML)
            httpRoot = parsedHttp

            let discoveredHttpsPort = Int(parsedHttp.firstText("HttpsPort") ?? "") ?? httpsGuess
            // Only retry HTTPS if HTTP revealed a different HttpsPort than our initial guess.
            if discoveredHttpsPort > 0 && discoveredHttpsPort != httpsGuess,
               let retryXML = try? await requestXML(
                   session: session,
                   scheme: "https",
                   address: address,
                   port: discoveredHttpsPort,
                   path: "/serverinfo",
                   query: query,
                   timeout: 4
               ),
               retryXML.contains("<root") {
                let parsedRetry = SimpleXMLParser.parse(retryXML)
                if (Int(parsedRetry.attributes["status_code"] ?? "") ?? 200) == 200 {
                    httpsRoot = parsedRetry
                }
            }
        }

        guard let primary = httpsRoot ?? httpRoot else {
            throw SunshineError.networkError("No valid Sunshine /serverinfo response from \(address):\(httpPort)")
        }
        let fallback = httpRoot ?? primary
        let httpsPort = Int(primary.firstText("HttpsPort") ?? fallback.firstText("HttpsPort") ?? "") ?? httpsGuess
        let pairStatus = httpsRoot?.firstText("PairStatus") == "1"

        let hostname = primary.firstText("hostname") ?? fallback.firstText("hostname") ?? address
        let appVersion = primary.firstText("appversion") ?? fallback.firstText("appversion") ?? "7.1.431.0"
        let gfeVersion = primary.firstText("GfeVersion") ?? fallback.firstText("GfeVersion") ?? "3.23.0.74"
        let currentGame = Self.effectiveCurrentGame(from: primary)
        let codecSupport = Int(primary.firstText("ServerCodecModeSupport") ?? fallback.firstText("ServerCodecModeSupport") ?? "") ?? 0

        return SunshineServerInfo(
            hostname: hostname,
            appVersion: appVersion,
            gfeVersion: gfeVersion,
            httpsPort: httpsPort,
            pairStatus: pairStatus,
            currentGame: currentGame,
            serverCodecModeSupport: codecSupport
        )
    }

    public func fetchAppList(address: String, httpsPort: Int = 47984) async throws -> [SunshineApp] {
        let (_, uniqueId, session) = try ensureIdentity()
        let xml = try await requestXML(
            session: session,
            scheme: "https",
            address: address,
            port: httpsPort,
            path: "/applist",
            query: ["uniqueid": uniqueId, "uuid": UUID().uuidString.replacingOccurrences(of: "-", with: "")]
        )
        let (code, msg) = Self.parseResponseStatus(xml)
        if code != 200 {
            throw SunshineError.launchFailed(msg.isEmpty ? "Sunshine /applist failed (status_code=\(code))." : msg)
        }
        let root = SimpleXMLParser.parse(xml)
        return root.children(named: "App").compactMap { node in
            guard let idStr = node.firstText("ID"), let id = Int(idStr),
                  let title = node.firstText("AppTitle")
            else { return nil }
            return SunshineApp(id: id, title: title)
        }
    }

    /// Cancels an active session once and waits up to ~3s for Sunshine to transition to FREE.
    private func cancelAndWaitUntilFree(
        session: URLSession,
        uniqueId: String,
        address: String,
        httpPort: Int,
        httpsPort: Int
    ) async {
        _ = try? await requestXML(
            session: session,
            scheme: "https",
            address: address,
            port: httpsPort,
            path: "/cancel",
            query: [
                "uniqueid": uniqueId,
                "uuid": UUID().uuidString.replacingOccurrences(of: "-", with: "")
            ],
            timeout: 6
        )
        for _ in 0..<8 {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if let cur = try? await fetchServerInfo(address: address, httpPort: httpPort), cur.currentGame == 0 {
                return
            }
        }
    }

    public func launchStream(
        address: String,
        httpPort: Int = 47989,
        preferredAppTitle: String = "Desktop",
        width: Int = 1920,
        height: Int = 1080,
        fps: Int = 60
    ) async throws -> SunshineLaunchSession {
        let (_, uniqueId, session) = try ensureIdentity()
        let info = try await fetchServerInfo(address: address, httpPort: httpPort)
        guard info.pairStatus else {
            throw SunshineError.pairingFailed("Host \(address) is not paired with this client (HTTPS PairStatus=0).")
        }
        let apps = try await fetchAppList(address: address, httpsPort: info.httpsPort)

        let targetApp = apps.first(where: { $0.title.caseInsensitiveCompare(preferredAppTitle) == .orderedSame })
            ?? apps.first(where: { $0.title.localizedCaseInsensitiveContains("desktop") })
            ?? apps.first
        guard let app = targetApp else {
            throw SunshineError.launchFailed("No applications found on Sunshine host.")
        }

        let rikey = Self.randomBytes(count: 16)
        let rikeyId = Int32.random(in: 1...Int32.max)

        // If host is genuinely BUSY with an existing session, cleanly cancel once so the requested
        // resolution/FPS takes effect on /launch.
        if info.currentGame != 0 {
            await cancelAndWaitUntilFree(
                session: session,
                uniqueId: uniqueId,
                address: address,
                httpPort: httpPort,
                httpsPort: info.httpsPort
            )
        }

        func makeLaunchQuery() -> [String: String] {
            [
                "uniqueid": uniqueId,
                "uuid": UUID().uuidString.replacingOccurrences(of: "-", with: ""),
                "appid": String(app.id),
                "mode": "\(width)x\(height)x\(fps)",
                "additionalStates": "1",
                "sops": "0",
                "rikey": Self.toHex(rikey),
                "rikeyid": String(rikeyId),
                "localAudioPlayMode": "0",
                "surroundAudioInfo": "196610",
                "remoteControllersBitmap": "0",
                "gcmap": "0",
                "gcpersist": "0",
                "corever": "1"
            ]
        }

        var xml = try await requestXML(
            session: session,
            scheme: "https",
            address: address,
            port: info.httpsPort,
            path: "/launch",
            query: makeLaunchQuery(),
            timeout: 20
        )
        var (statusCode, statusMessage) = Self.parseResponseStatus(xml)

        // Official paved path: ONLY retry after /cancel if Sunshine explicitly reports status_code=400
        // ("An app is already running"). Never mask 503 (encoder/display failure), 403 (encryption), or 401!
        if statusCode == 400 && statusMessage.localizedCaseInsensitiveContains("already running") {
            await cancelAndWaitUntilFree(
                session: session,
                uniqueId: uniqueId,
                address: address,
                httpPort: httpPort,
                httpsPort: info.httpsPort
            )
            xml = try await requestXML(
                session: session,
                scheme: "https",
                address: address,
                port: info.httpsPort,
                path: "/launch",
                query: makeLaunchQuery(),
                timeout: 20
            )
            (statusCode, statusMessage) = Self.parseResponseStatus(xml)

            // If another client owns the running session and cannot be cancelled, fall back to /resume once.
            if statusCode == 400 && statusMessage.localizedCaseInsensitiveContains("already running") {
                xml = try await requestXML(
                    session: session,
                    scheme: "https",
                    address: address,
                    port: info.httpsPort,
                    path: "/resume",
                    query: makeLaunchQuery(),
                    timeout: 20
                )
                (statusCode, statusMessage) = Self.parseResponseStatus(xml)
            }
        }

        guard statusCode == 200 else {
            let detail = statusMessage.isEmpty
                ? "Sunshine declined stream launch (status_code=\(statusCode))."
                : "Sunshine error (\(statusCode)): \(statusMessage)"
            throw SunshineError.launchFailed(detail)
        }

        let root = SimpleXMLParser.parse(xml)
        guard let sessionURL = root.firstText("sessionUrl0")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sessionURL.isEmpty else {
            throw SunshineError.launchFailed("Sunshine returned HTTP 200 without RTSP sessionUrl0.")
        }

        return SunshineLaunchSession(
            address: address,
            httpPort: httpPort,
            httpsPort: info.httpsPort,
            appVersion: info.appVersion,
            gfeVersion: info.gfeVersion,
            serverCodecModeSupport: info.serverCodecModeSupport,
            rtspSessionURL: sessionURL,
            rikey: rikey,
            rikeyId: rikeyId,
            appId: app.id,
            appTitle: app.title
        )
    }

    /// Derives the exact 4-digit ephemeral Sunshine pairing PIN shared solely between the Host
    /// and Collaborator from the room's 192-bit secret, room ID, and collaborator virtual IP.
    /// Byte-for-byte identical to Rust `nodedeck_core::derive_collab_pin`.
    public static func deriveCollabPin(roomId: String, networkSecret: String, peerVirtualIp: String) -> String {
        let cleanIp = peerVirtualIp
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/")
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let seed = "nd-collab-pin:\(roomId.trimmingCharacters(in: .whitespacesAndNewlines)):\(networkSecret.trimmingCharacters(in: .whitespacesAndNewlines)):\(cleanIp)"
        let digest = Array(SHA256.hash(data: Data(seed.utf8)))
        let val = (UInt32(digest[0]) << 24) | (UInt32(digest[1]) << 16) | (UInt32(digest[2]) << 8) | UInt32(digest[3])
        return String(format: "%04u", val % 10_000)
    }

    /// Standard Moonlight 5-step cryptographic PIN pairing (works with Sunshine's live `POST /api/pin`
    /// with ZERO Sunshine restart!).
    public func pairWithPin(
        address: String,
        httpPort: Int = 47989,
        pin: String
    ) async throws -> (serverName: String, httpsPort: Int) {
        let (certPEM, uniqueId, session) = try ensureIdentity()
        let keyPath = lock.withLock {
            cachedKeyPath ?? Self.storageDirectoryURL.appendingPathComponent("client.key").path
        }
        let info = try await fetchServerInfo(address: address, httpPort: httpPort)
        let salt = Self.randomBytes(count: 16)
        var keySeed = Data()
        keySeed.append(salt)
        keySeed.append(Data(pin.utf8))
        let aesKey = Data(SHA256.hash(data: keySeed).prefix(16))
        let clientCertHex = Self.toHex(Data(certPEM.utf8))

        // Step 1: getservercert (Host approves live via `POST /api/pin`)
        let step1XML = try await requestXML(
            session: session,
            scheme: "http",
            address: address,
            port: httpPort,
            path: "/pair",
            query: [
                "uniqueid": uniqueId,
                "uuid": UUID().uuidString.replacingOccurrences(of: "-", with: ""),
                "devicename": "roth",
                "updateState": "1",
                "phrase": "getservercert",
                "salt": Self.toHex(salt),
                "clientcert": clientCertHex
            ],
            timeout: 20
        )
        let step1 = SimpleXMLParser.parse(step1XML)
        guard step1.firstText("paired") == "1" else {
            throw SunshineError.pairingFailed("Host declined pairing step 1 (PIN mismatch or not armed).")
        }
        guard let serverCertHex = step1.firstText("plaincert"),
              let serverCertData = Self.fromHex(serverCertHex),
              let serverCertPEM = String(data: serverCertData, encoding: .utf8)
        else {
            throw SunshineError.pairingFailed("Missing server certificate in pairing response.")
        }

        // Step 2: clientchallenge
        let clientChallenge = Self.randomBytes(count: 16)
        let encClientChallenge = try Self.aes128ECBCrypt(key: aesKey, input: clientChallenge, encrypt: true)
        let step2XML = try await requestXML(
            session: session,
            scheme: "http",
            address: address,
            port: httpPort,
            path: "/pair",
            query: [
                "uniqueid": uniqueId,
                "uuid": UUID().uuidString.replacingOccurrences(of: "-", with: ""),
                "devicename": "roth",
                "updateState": "1",
                "clientchallenge": Self.toHex(encClientChallenge)
            ],
            timeout: 12
        )
        let step2 = SimpleXMLParser.parse(step2XML)
        guard step2.firstText("paired") == "1",
              let encRespHex = step2.firstText("challengeresponse"),
              let encResp = Self.fromHex(encRespHex)
        else {
            throw SunshineError.pairingFailed("Pairing step 2 failed (wrong PIN or protocol mismatch).")
        }
        let decResp = try Self.aes128ECBCrypt(key: aesKey, input: encResp, encrypt: false)
        guard decResp.count >= 48 else {
            throw SunshineError.pairingFailed("Unexpected challenge response length.")
        }
        let serverChallenge = decResp.subdata(in: 32..<48)

        // Step 3: serverchallengeresp
        let clientCertSig = try Self.extractCertSignature(certPEM: certPEM)
        let clientSecret = Self.randomBytes(count: 16)
        var hashInput = Data()
        hashInput.append(serverChallenge)
        hashInput.append(clientCertSig)
        hashInput.append(clientSecret)
        let clientHash = Data(SHA256.hash(data: hashInput))
        let encClientHash = try Self.aes128ECBCrypt(key: aesKey, input: clientHash, encrypt: true)
        let step3XML = try await requestXML(
            session: session,
            scheme: "http",
            address: address,
            port: httpPort,
            path: "/pair",
            query: [
                "uniqueid": uniqueId,
                "uuid": UUID().uuidString.replacingOccurrences(of: "-", with: ""),
                "devicename": "roth",
                "updateState": "1",
                "serverchallengeresp": Self.toHex(encClientHash)
            ],
            timeout: 12
        )
        let step3 = SimpleXMLParser.parse(step3XML)
        guard step3.firstText("paired") == "1" else {
            throw SunshineError.pairingFailed("Pairing step 3 failed.")
        }

        // Step 4: clientpairingsecret
        let rsaSig = try Self.rsaSHA256Sign(keyPath: keyPath, data: clientSecret)
        var secretAndSig = Data()
        secretAndSig.append(clientSecret)
        secretAndSig.append(rsaSig)
        let step4XML = try await requestXML(
            session: session,
            scheme: "http",
            address: address,
            port: httpPort,
            path: "/pair",
            query: [
                "uniqueid": uniqueId,
                "uuid": UUID().uuidString.replacingOccurrences(of: "-", with: ""),
                "devicename": "roth",
                "updateState": "1",
                "clientpairingsecret": Self.toHex(secretAndSig)
            ],
            timeout: 12
        )
        let step4 = SimpleXMLParser.parse(step4XML)
        guard step4.firstText("paired") == "1" else {
            throw SunshineError.pairingFailed("Pairing step 4 failed.")
        }

        // Step 5: HTTPS mutual-TLS pairchallenge
        let step5XML = try await requestXML(
            session: session,
            scheme: "https",
            address: address,
            port: info.httpsPort,
            path: "/pair",
            query: [
                "uniqueid": uniqueId,
                "uuid": UUID().uuidString.replacingOccurrences(of: "-", with: ""),
                "devicename": "roth",
                "updateState": "1",
                "phrase": "pairchallenge"
            ],
            timeout: 12
        )
        let step5 = SimpleXMLParser.parse(step5XML)
        guard step5.firstText("paired") == "1" else {
            throw SunshineError.pairingFailed("HTTPS pairchallenge failed.")
        }

        let cn = Self.extractCertCN(certPEM: serverCertPEM) ?? info.hostname
        return (cn.isEmpty ? info.hostname : cn, info.httpsPort)
    }

    private static func fromHex(_ hex: String) -> Data? {
        let chars = Array(hex.trimmingCharacters(in: .whitespacesAndNewlines))
        guard chars.count % 2 == 0 else { return nil }
        var data = Data(capacity: chars.count / 2)
        var idx = 0
        while idx < chars.count {
            guard let byte = UInt8(String(chars[idx...(idx + 1)]), radix: 16) else { return nil }
            data.append(byte)
            idx += 2
        }
        return data
    }

    private static func aes128ECBCrypt(key: Data, input: Data, encrypt: Bool) throws -> Data {
        guard key.count == 16, !input.isEmpty, input.count % 16 == 0 else {
            throw SunshineError.pairingFailed("Invalid AES-128-ECB input length.")
        }
        var out = Data(count: input.count)
        let written: Int32 = key.withUnsafeBytes { keyRaw in
            input.withUnsafeBytes { inRaw in
                out.withUnsafeMutableBytes { outRaw in
                    nd_aes128_ecb_crypt(
                        keyRaw.bindMemory(to: UInt8.self).baseAddress,
                        inRaw.bindMemory(to: UInt8.self).baseAddress,
                        input.count,
                        outRaw.bindMemory(to: UInt8.self).baseAddress,
                        encrypt ? 1 : 0
                    )
                }
            }
        }
        guard written == Int32(input.count) else {
            throw SunshineError.pairingFailed("AES-128-ECB operation failed (rc=\(written)).")
        }
        return out
    }

    private static func extractCertSignature(certPEM: String) throws -> Data {
        var buf = Data(count: 1024)
        let maxLen = buf.count
        let n: Int32 = certPEM.withCString { cstr in
            buf.withUnsafeMutableBytes { raw in
                nd_x509_get_signature(cstr, raw.bindMemory(to: UInt8.self).baseAddress, maxLen)
            }
        }
        guard n > 0 else {
            throw SunshineError.pairingFailed("Failed to extract client X.509 signature (rc=\(n)).")
        }
        return buf.prefix(Int(n))
    }

    private static func rsaSHA256Sign(keyPath: String, data: Data) throws -> Data {
        var buf = Data(count: 1024)
        let maxLen = buf.count
        let n: Int32 = keyPath.withCString { kp in
            data.withUnsafeBytes { rawIn in
                buf.withUnsafeMutableBytes { rawOut in
                    nd_rsa_sha256_sign_file(
                        kp,
                        rawIn.bindMemory(to: UInt8.self).baseAddress,
                        data.count,
                        rawOut.bindMemory(to: UInt8.self).baseAddress,
                        maxLen
                    )
                }
            }
        }
        guard n > 0 else {
            throw SunshineError.pairingFailed("Failed to sign pairing secret (rc=\(n)).")
        }
        return buf.prefix(Int(n))
    }

    private static func extractCertCN(certPEM: String) -> String? {
        var buf = [CChar](repeating: 0, count: 256)
        let maxLen = buf.count
        let rc: Int32 = certPEM.withCString { cstr in
            nd_x509_get_subject_cn(cstr, &buf, maxLen)
        }
        guard rc == 0 else { return nil }
        let s = String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    public func pairViaSudoerSSH(
        hostAlias: String,
        address: String,
        httpPort: Int = 47989,
        password: String
    ) async throws -> SunshineHostConfig {
        let (certPEM, uniqueId, _) = try ensureIdentity()
        let certB64 = Data(certPEM.utf8).base64EncodedString()
        let passB64 = Data(password.utf8).base64EncodedString()
        let clientName = "NodeDeck-\(Host.current().localizedName ?? "Mac")"

        // Remote script:
        // 1) Verifies sudoer credentials with `sudo -S -v` (if password supplied)
        // 2) Injects NodeDeck's client.crt directly into ~/.config/sunshine/sunshine_state.json (zero PIN needed!)
        // 3) Reloads/restarts Sunshine so the new client cert is immediately trusted
        // 4) Prints detected HTTP port
        let remotePy = """
        import base64, json, os, re, subprocess, sys, time, uuid

        pwd = base64.b64decode("\(passB64)").decode("utf-8", errors="ignore")
        cert_pem = base64.b64decode("\(certB64)").decode("utf-8")
        client_name = \(jsonStringLiteral(clientName))
        client_uid = \(jsonStringLiteral(uniqueId))

        if pwd:
            p = subprocess.run(["sudo", "-S", "-k", "-v"], input=(pwd + "\\n").encode(), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            if p.returncode != 0:
                print("ERR:SUDO_AUTH_FAILED", file=sys.stderr)
                sys.exit(11)

        candidates = [
            (os.path.expanduser("~/.config/nodedeck"), "host.conf", "host_state.json"),
            (os.path.expanduser("~/.config/nodedeck/host"), "host.conf", "sunshine_state.json"),
            (os.path.expanduser("~/.config/sunshine"), "sunshine.conf", "sunshine_state.json"),
        ]
        conf_dir, conf_name, default_state = candidates[0]
        for c_dir, c_name, d_state in candidates:
            if os.path.exists(os.path.join(c_dir, c_name)):
                conf_dir, conf_name, default_state = c_dir, c_name, d_state
                break
        else:
            if not os.path.exists("/opt/nodedeck/host/bin/nodedeck-host"):
                conf_dir, conf_name, default_state = candidates[2]
        os.makedirs(conf_dir, exist_ok=True)
        conf_path = os.path.join(conf_dir, conf_name)
        state_path = os.path.join(conf_dir, default_state)

        detected_port = \(httpPort)
        if os.path.exists(conf_path):
            txt = open(conf_path, "r", encoding="utf-8", errors="ignore").read()
            m = re.search(r"^\\s*port\\s*=\\s*(\\d+)", txt, re.M)
            if m:
                detected_port = int(m.group(1))
            ms = re.search(r"^\\s*file_state\\s*=\\s*(.+)$", txt, re.M)
            if ms:
                raw_st = ms.group(1).strip().replace("$HOME", os.path.expanduser("~"))
                if not re.match(r"^/bin/(ba|z|da)?sh/", raw_st):
                    state_path = raw_st if os.path.isabs(raw_st) else os.path.join(conf_dir, raw_st)
        os.makedirs(os.path.dirname(state_path), exist_ok=True)

        state = {}
        if os.path.exists(state_path):
            try:
                state = json.load(open(state_path, "r", encoding="utf-8"))
            except Exception:
                state = {}

        root = state.setdefault("root", {})
        if not root.get("uniqueid"):
            root["uniqueid"] = str(uuid.uuid4()).upper()
        devices = root.setdefault("named_devices", [])
        devices = [d for d in devices if d.get("cert") != cert_pem and d.get("name") != client_name]
        devices.append({
            "name": client_name,
            "uuid": str(uuid.uuid5(uuid.NAMESPACE_DNS, "nodedeck-" + client_uid)).upper(),
            "cert": cert_pem
        })
        root["named_devices"] = devices

        with open(state_path, "w", encoding="utf-8") as f:
            json.dump(state, f, indent=2)

        # Reload NodeDeck integrated host (or legacy sunshine) so it picks up the newly trusted client certificate
        restarted = False
        for svc in ["nodedeck-host", "foundation-sunshine", "sunshine"]:
            if subprocess.run(["systemctl", "--user", "is-active", "--quiet", svc]).returncode == 0:
                subprocess.run(["systemctl", "--user", "restart", svc], check=False)
                restarted = True
                break
        if not restarted:
            pg = subprocess.run(["pgrep", "-fa", "nodedeck-host|sunshine"], stdout=subprocess.PIPE, text=True)
            cmdline = None
            for line in pg.stdout.splitlines():
                parts = line.split(None, 1)
                if len(parts) == 2 and ("nodedeck-host" in parts[1] or "sunshine" in parts[1]) and "python" not in parts[1]:
                    cmdline = parts[1]
                    break
            if cmdline:
                subprocess.run(["pkill", "-f", "nodedeck-host|sunshine"], check=False)
                time.sleep(0.8)
                subprocess.Popen(cmdline, shell=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
                restarted = True

        print(f"OK:{detected_port}:{int(restarted)}")
        """

        let result = await Task.detached(priority: .userInitiated) {
            ProcessRunner.run(
                executable: "/usr/bin/ssh",
                arguments: [
                    "-o", "BatchMode=yes",
                    "-o", "ConnectTimeout=6",
                    "-o", "ControlMaster=no",
                    hostAlias,
                    "python3", "-"
                ],
                input: remotePy,
                timeout: 18
            )
        }.value

        if result.status != 0 {
            if result.stderr.contains("ERR:SUDO_AUTH_FAILED") {
                throw SunshineError.pairingFailed("远端主机 sudoer 密码校验失败，请检查账号和密码。")
            }
            let msg = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw SunshineError.pairingFailed(msg.isEmpty ? "SSH 自动注入配对证书失败 (exit \(result.status))" : msg)
        }

        var resolvedPort = httpPort
        if let okLine = result.stdout.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix("OK:") }) {
            let parts = okLine.split(separator: ":")
            if parts.count >= 2, let p = Int(parts[1]) {
                resolvedPort = p
            }
        }

        // Wait briefly for Sunshine to finish restarting and verify mutual TLS /serverinfo
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        let info = try await fetchServerInfo(address: address, httpPort: resolvedPort)

        return SunshineHostConfig(
            hostAlias: hostAlias,
            address: address,
            httpPort: resolvedPort,
            httpsPort: info.httpsPort,
            serverName: info.hostname,
            serverCertPEM: nil,
            isPaired: true
        )
    }

    private func jsonStringLiteral(_ value: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [value]),
           let str = String(data: data, encoding: .utf8),
           str.count >= 2 {
            return String(str.dropFirst().dropLast())
        }
        return "\"NodeDeck\""
    }

    public func cancelSession(address: String, httpsPort: Int = 47984) async {
        guard let (_, uniqueId, session) = try? ensureIdentity() else { return }
        _ = try? await requestXML(
            session: session,
            scheme: "https",
            address: address,
            port: httpsPort,
            path: "/cancel",
            query: ["uniqueid": uniqueId, "uuid": UUID().uuidString.replacingOccurrences(of: "-", with: "")]
        )
    }

    // MARK: - HTTP Helper

    private func requestXML(
        session: URLSession,
        scheme: String,
        address: String,
        port: Int,
        path: String,
        query: [String: String],
        timeout: TimeInterval = 12
    ) async throws -> String {
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = address
        comps.port = port
        comps.path = path
        comps.queryItems = query.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = comps.url else {
            throw SunshineError.networkError("Invalid URL for \(address):\(port)\(path)")
        }

        if scheme.lowercased() == "https" {
            let (certPath, keyPath): (String, String) = lock.withLock {
                (
                    cachedCertPath ?? Self.storageDirectoryURL.appendingPathComponent("client.crt").path,
                    cachedKeyPath ?? Self.storageDirectoryURL.appendingPathComponent("client.key").path
                )
            }
            return try await curlHTTPS(url: url.absoluteString, certPath: certPath, keyPath: keyPath, timeout: timeout)
        }

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "GET"

        do {
            let (data, response) = try await session.data(for: req)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw SunshineError.networkError("HTTP \(http.statusCode)")
            }
            guard let text = String(data: data, encoding: .utf8) else {
                throw SunshineError.invalidResponse("Non-UTF8 response")
            }
            return text
        } catch let err as SunshineError {
            throw err
        } catch {
            throw SunshineError.networkError(error.localizedDescription)
        }
    }

    private func curlHTTPS(url: String, certPath: String, keyPath: String, timeout: TimeInterval) async throws -> String {
        let maxSec = max(2, Int(ceil(timeout)))
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
                proc.arguments = [
                    "-sS",
                    "-k",
                    "--noproxy", "*",
                    "--tlsv1.2",
                    "--connect-timeout", String(min(maxSec, 6)),
                    "--max-time", String(maxSec),
                    "--cert", certPath,
                    "--key", keyPath,
                    "-w", "\n__ND_HTTP_CODE__:%{http_code}",
                    url
                ]
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                do {
                    try proc.run()
                } catch {
                    continuation.resume(throwing: SunshineError.networkError("Failed to launch curl: \(error.localizedDescription)"))
                    return
                }
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()

                if proc.terminationStatus != 0 {
                    let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "curl exit \(proc.terminationStatus)"
                    continuation.resume(throwing: SunshineError.networkError(errStr))
                    return
                }
                guard let full = String(data: outData, encoding: .utf8) else {
                    continuation.resume(throwing: SunshineError.invalidResponse("Non-UTF8 HTTPS response"))
                    return
                }
                if let marker = full.range(of: "\n__ND_HTTP_CODE__:", options: .backwards) {
                    let body = String(full[..<marker.lowerBound])
                    let codeStr = String(full[marker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let code = Int(codeStr), !(200...299).contains(code) {
                        continuation.resume(throwing: SunshineError.networkError("HTTP \(code)"))
                        return
                    }
                    continuation.resume(returning: body)
                } else {
                    continuation.resume(returning: full)
                }
            }
        }
    }

    // MARK: - Crypto Wrappers (OpenSSL via CMoonlightCommon)

    private static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    private static func toHex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Minimal XML Parser for Sunshine / GameStream responses

private final class SimpleXMLNode {
    let name: String
    let attributes: [String: String]
    var text: String = ""
    var children: [SimpleXMLNode] = []

    init(name: String, attributes: [String: String]) {
        self.name = name
        self.attributes = attributes
    }

    func firstText(_ tagName: String) -> String? {
        if let child = children.first(where: { $0.name == tagName }) {
            let trimmed = child.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    func children(named tagName: String) -> [SimpleXMLNode] {
        children.filter { $0.name == tagName }
    }
}

private final class SimpleXMLParser: NSObject, XMLParserDelegate {
    private var stack: [SimpleXMLNode] = []
    private var root: SimpleXMLNode?

    static func parse(_ xmlString: String) -> SimpleXMLNode {
        let parserObj = SimpleXMLParser()
        let xmlParser = XMLParser(data: Data(xmlString.utf8))
        xmlParser.delegate = parserObj
        xmlParser.parse()
        return parserObj.root ?? SimpleXMLNode(name: "root", attributes: [:])
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let node = SimpleXMLNode(name: elementName, attributes: attributeDict)
        if let parent = stack.last {
            parent.children.append(node)
        } else {
            root = node
        }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.text.append(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        _ = stack.popLast()
    }
}
