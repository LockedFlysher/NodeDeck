import CryptoKit
import Foundation
import Security

struct SunshineServerInfo: Equatable, Sendable {
    let hostname: String
    let appVersion: String
    let gfeVersion: String
    let httpsPort: Int
    let pairStatus: Bool
    let pairVerified: Bool
    let currentGame: Int
    let serverCodecModeSupport: Int

    func clearingBusy() -> SunshineServerInfo {
        SunshineServerInfo(
            hostname: hostname,
            appVersion: appVersion,
            gfeVersion: gfeVersion,
            httpsPort: httpsPort,
            pairStatus: pairStatus,
            pairVerified: pairVerified,
            currentGame: 0,
            serverCodecModeSupport: serverCodecModeSupport
        )
    }
}

struct SunshineApp: Identifiable, Equatable, Hashable, Sendable {
    let id: Int
    let title: String
}

struct SunshineLaunchSession: Sendable {
    let address: String
    let httpPort: Int
    let httpsPort: Int
    let appVersion: String
    let gfeVersion: String
    let serverCodecModeSupport: Int
    let rtspSessionURL: String
    let rikey: Data
    let rikeyId: Int32
    let appId: Int
    let appTitle: String
}

enum SunshineError: LocalizedError {
    case identityCreationFailed
    case networkError(String)
    case invalidResponse(String)
    case pairingFailed(String)
    case launchFailed(String)

    var errorDescription: String? {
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

final class SunshineClient: @unchecked Sendable {
    static let shared = SunshineClient()

    private let p12Password = "nodedeck-moonlight"
    private let lock = NSLock()
    private var cachedCertPEM: String?
    private var cachedKeyPath: String?
    private var cachedUniqueId: String?
    private var cachedSession: URLSession?

    private init() {}

    static var appSupportDirectoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("NodeDeck", isDirectory: true)
    }

    static var moonlightDirectoryURL: URL {
        appSupportDirectoryURL.appendingPathComponent("moonlight", isDirectory: true)
    }

    // MARK: - Client Identity (RSA-2048 Cert + Key + PKCS12 + UniqueID)

    func getClientIdentitySummary() throws -> (certPEM: String, uniqueId: String) {
        let id = try ensureIdentity()
        return (id.certPEM, id.uniqueId)
    }

    private func ensureIdentity() throws -> (certPEM: String, keyPath: String, uniqueId: String, session: URLSession) {
        lock.lock()
        if let cert = cachedCertPEM, let keyPath = cachedKeyPath, let uid = cachedUniqueId, let sess = cachedSession {
            lock.unlock()
            return (cert, keyPath, uid, sess)
        }
        lock.unlock()

        let dir = Self.moonlightDirectoryURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let certURL = dir.appendingPathComponent("client.crt")
        let keyURL = dir.appendingPathComponent("client.key")
        let p12URL = dir.appendingPathComponent("client.p12")
        let uidURL = dir.appendingPathComponent("uniqueid.txt")

        let p12Size = (try? FileManager.default.attributesOfItem(atPath: p12URL.path)[.size] as? Int) ?? 0
        if !FileManager.default.fileExists(atPath: certURL.path) ||
            !FileManager.default.fileExists(atPath: keyURL.path) ||
            p12Size == 0 {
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
            let randomHex = Self.toHex(Self.randomBytes(count: 8))
            try randomHex.write(to: uidURL, atomically: true, encoding: .utf8)
            uniqueId = randomHex
        }

        guard let certPEM = try? String(contentsOf: certURL, encoding: .utf8),
              let p12Data = try? Data(contentsOf: p12URL)
        else {
            throw SunshineError.identityCreationFailed
        }

        let identity = try loadPKCS12Identity(data: p12Data, password: p12Password)
        let delegate = SunshineTLSDelegate(identity: identity)
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.tlsMaximumSupportedProtocolVersion = .TLSv12
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 45
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

        lock.lock()
        cachedCertPEM = certPEM
        cachedKeyPath = keyURL.path
        cachedUniqueId = uniqueId
        cachedSession = session
        lock.unlock()

        return (certPEM, keyURL.path, uniqueId, session)
    }

    private func loadPKCS12Identity(data: Data, password: String) throws -> SecIdentity {
        let options: [String: Any] = [kSecImportExportPassphrase as String: password]
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let array = items as? [[String: Any]],
              let first = array.first,
              let identityRef = first[kSecImportItemIdentity as String]
        else {
            throw SunshineError.identityCreationFailed
        }
        return (identityRef as! SecIdentity)
    }

    // MARK: - API Calls

    func fetchServerInfo(
        address: String,
        httpPort: Int = 47989,
        httpsPortOverride: Int? = nil,
        timeout: TimeInterval = 5,
        checkPairStatus: Bool = true
    ) async throws -> SunshineServerInfo {
        let (_, _, uniqueId, session) = try ensureIdentity()
        let query = [
            "uniqueid": uniqueId,
            "uuid": UUID().uuidString.replacingOccurrences(of: "-", with: "")
        ]
        let httpsGuess = httpsPortOverride ?? max(1, httpPort - 5)

        // Probe HTTP /serverinfo first (matches macOS client: fast, zero TLS overhead, proves Sunshine is running).
        // Fall back to HTTPS /serverinfo if HTTP fails.
        var httpRoot: SimpleXMLNode? = nil
        var httpsRoot: SimpleXMLNode? = nil

        if let httpXML = try? await requestXML(
            session: session,
            scheme: "http",
            address: address,
            port: httpPort,
            path: "/serverinfo",
            query: query,
            timeout: timeout
        ), httpXML.contains("<root") {
            httpRoot = SimpleXMLParser.parse(httpXML)
        }

        let resolvedHttpsPort: Int = {
            if let override = httpsPortOverride {
                return override
            }
            if let parsed = Int(httpRoot?.firstText("HttpsPort") ?? ""), parsed > 0 {
                return parsed
            }
            return httpsGuess
        }()

        if checkPairStatus || httpRoot == nil {
            let httpsTimeout = httpRoot != nil ? min(timeout, 2.5) : timeout
            if let httpsXML = try? await requestXML(
                session: session,
                scheme: "https",
                address: address,
                port: resolvedHttpsPort,
                path: "/serverinfo",
                query: query,
                timeout: httpsTimeout
            ), httpsXML.contains("<root") {
                httpsRoot = SimpleXMLParser.parse(httpsXML)
            }
        }

        guard let primary = httpsRoot ?? httpRoot else {
            throw SunshineError.networkError("No valid Sunshine /serverinfo response from \(address):\(httpPort)")
        }
        let meta = httpRoot ?? primary

        let hostname = meta.firstText("hostname") ?? primary.firstText("hostname") ?? address
        let appVersion = meta.firstText("appversion") ?? primary.firstText("appversion") ?? "7.1.431.0"
        let gfeVersion = meta.firstText("GfeVersion") ?? primary.firstText("GfeVersion") ?? "3.23.0.74"
        let httpsPort = httpsPortOverride ?? Int(meta.firstText("HttpsPort") ?? "") ?? Int(primary.firstText("HttpsPort") ?? "") ?? httpsGuess
        let currentGame = Self.effectiveCurrentGame(from: primary)
        let codecSupport = Int(meta.firstText("ServerCodecModeSupport") ?? primary.firstText("ServerCodecModeSupport") ?? "") ?? 0

        // Sunshine ALWAYS returns PairStatus=0 on plain HTTP; only HTTPS mutual TLS reflects real pair state.
        let pairStatus: Bool
        let pairVerified: Bool
        if let hRoot = httpsRoot {
            let statusCode = hRoot.attributes["status_code"]
            if hRoot.firstText("PairStatus") == "1" {
                pairStatus = true
                pairVerified = true
            } else if statusCode == "401" || hRoot.firstText("PairStatus") == "0" {
                pairStatus = false
                pairVerified = true
            } else {
                pairStatus = false
                pairVerified = false
            }
        } else {
            pairStatus = false
            pairVerified = false
        }

        return SunshineServerInfo(
            hostname: hostname,
            appVersion: appVersion,
            gfeVersion: gfeVersion,
            httpsPort: httpsPort,
            pairStatus: pairStatus,
            pairVerified: pairVerified,
            currentGame: currentGame,
            serverCodecModeSupport: codecSupport
        )
    }

    /// Validates Sunshine / GameStream XML `<root status_code="...">` matching official `moonlight-qt`.
    static func parseResponseStatus(_ xml: String) -> (statusCode: Int, statusMessage: String) {
        let root = SimpleXMLParser.parse(xml)
        let code = Int(root.attributes["status_code"] ?? "") ?? -1
        let rawMsg = (root.attributes["status_message"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let errCode = (root.firstText("sunshine_error_code") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hint = (root.firstText("sunshine_error_hint") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var msg = rawMsg
        if !errCode.isEmpty && !msg.contains(errCode) {
            msg = msg.isEmpty ? errCode : "[\(errCode)] \(msg)"
        }
        if !hint.isEmpty && !msg.contains(hint) {
            msg = msg.isEmpty ? hint : "\(msg) (\(hint))"
        }
        return (code, msg)
    }

    private static func effectiveCurrentGame(from root: SimpleXMLNode) -> Int {
        let state = (root.firstText("state") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !state.isEmpty && !state.hasSuffix("_SERVER_BUSY") {
            return 0
        }
        return Int(root.firstText("currentgame") ?? "") ?? 0
    }

    func fetchAppList(address: String, httpsPort: Int = 47984) async throws -> [SunshineApp] {
        let (_, _, uniqueId, session) = try ensureIdentity()
        let xml = try await requestXML(
            session: session,
            scheme: "https",
            address: address,
            port: httpsPort,
            path: "/applist",
            query: ["uniqueid": uniqueId, "uuid": UUID().uuidString.replacingOccurrences(of: "-", with: "")],
            timeout: 8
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

    func launchStream(
        address: String,
        httpPort: Int = 47989,
        preferredAppTitle: String = "Desktop",
        width: Int = 1920,
        height: Int = 1080,
        fps: Int = 60
    ) async throws -> SunshineLaunchSession {
        let (_, _, uniqueId, session) = try ensureIdentity()
        let info = try await fetchServerInfo(address: address, httpPort: httpPort, timeout: 8, checkPairStatus: true)
        if info.pairVerified && !info.pairStatus {
            throw SunshineError.pairingFailed("Host \(address) is not paired with this device.")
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

        func cancelAndWait() async {
            _ = try? await requestXML(
                session: session,
                scheme: "https",
                address: address,
                port: info.httpsPort,
                path: "/cancel",
                query: [
                    "uniqueid": uniqueId,
                    "uuid": UUID().uuidString.replacingOccurrences(of: "-", with: "")
                ],
                timeout: 6
            )
            for _ in 0..<8 {
                try? await Task.sleep(nanoseconds: 300_000_000)
                if let cur = try? await fetchServerInfo(address: address, httpPort: httpPort, timeout: 3, checkPairStatus: false),
                   cur.currentGame == 0 {
                    // Allow Sunshine's ENet control channel & capture pipeline to finish draining
                    // any preempted WAN/relay peer before launching the takeover session.
                    try? await Task.sleep(nanoseconds: 1_800_000_000)
                    return
                }
            }
        }

        if info.currentGame != 0 {
            await cancelAndWait()
        }

        func makeQuery() -> [String: String] {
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
            query: makeQuery(),
            timeout: 20
        )
        var (statusCode, statusMessage) = Self.parseResponseStatus(xml)

        // Official paved path: ONLY retry after /cancel if Sunshine explicitly reports status_code=400
        // ("An app is already running"). Never mask 503 (encoder/display failure), 403, or 401!
        if statusCode == 400 && statusMessage.localizedCaseInsensitiveContains("already running") {
            await cancelAndWait()
            xml = try await requestXML(
                session: session,
                scheme: "https",
                address: address,
                port: info.httpsPort,
                path: "/launch",
                query: makeQuery(),
                timeout: 20
            )
            (statusCode, statusMessage) = Self.parseResponseStatus(xml)
            if statusCode == 400 && statusMessage.localizedCaseInsensitiveContains("already running") {
                xml = try await requestXML(
                    session: session,
                    scheme: "https",
                    address: address,
                    port: info.httpsPort,
                    path: "/resume",
                    query: makeQuery(),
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
        var sessionURL = root.firstText("sessionUrl0")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if sessionURL.isEmpty {
            throw SunshineError.launchFailed("Sunshine returned HTTP 200 without RTSP sessionUrl0.")
        }
        // When streaming through in-process EasyTier no-tun port forward on 127.0.0.1,
        // rewrite RTSP URL host to 127.0.0.1 while keeping Sunshine's exact RTSP port.
        if address == "127.0.0.1", var comps = URLComponents(string: sessionURL) {
            comps.host = "127.0.0.1"
            if let rewritten = comps.string {
                sessionURL = rewritten
            }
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

    func cancelSession(address: String, httpsPort: Int = 47984) async {
        guard let (_, _, uniqueId, session) = try? ensureIdentity() else { return }
        _ = try? await requestXML(
            session: session,
            scheme: "https",
            address: address,
            port: httpsPort,
            path: "/cancel",
            query: ["uniqueid": uniqueId, "uuid": UUID().uuidString.replacingOccurrences(of: "-", with: "")],
            timeout: 5
        )
    }

    // MARK: - 5-Step GameStream / Sunshine 4-Digit PIN Pairing

    static func generateRandomPin() -> String {
        String(format: "%04d", Int.random(in: 1000...9999))
    }

    func pairWithPin(
        address: String,
        httpPort: Int = 47989,
        httpsPortOverride: Int? = nil,
        pin: String
    ) async throws -> (serverName: String, httpsPort: Int) {
        let (certPEM, keyPath, uniqueId, session) = try ensureIdentity()
        let info = try await fetchServerInfo(address: address, httpPort: httpPort, httpsPortOverride: httpsPortOverride, timeout: 8)
        let salt = Self.randomBytes(count: 16)
        var keySeed = Data()
        keySeed.append(salt)
        keySeed.append(Data(pin.utf8))
        let aesKey = Data(SHA256.hash(data: keySeed).prefix(16))
        let clientCertHex = Self.toHex(Data(certPEM.utf8))

        // Step 1: getservercert (host blocks until user submits the 4-digit PIN in Sunshine WebUI)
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
            timeout: 60
        )
        let step1 = SimpleXMLParser.parse(step1XML)
        guard step1.firstText("paired") == "1" else {
            throw SunshineError.pairingFailed("Host declined pairing step 1 (verify PIN in Sunshine WebUI).")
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
            timeout: 15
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
            timeout: 15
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
            timeout: 15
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
            timeout: 15
        )
        let step5 = SimpleXMLParser.parse(step5XML)
        guard step5.firstText("paired") == "1" else {
            throw SunshineError.pairingFailed("HTTPS pairchallenge failed.")
        }

        let cn = Self.extractCertCN(certPEM: serverCertPEM) ?? info.hostname
        return (cn.isEmpty ? info.hostname : cn, info.httpsPort)
    }

    // MARK: - HTTP Helper

    private func requestXML(
        session: URLSession,
        scheme: String,
        address: String,
        port: Int,
        path: String,
        query: [String: String],
        timeout: TimeInterval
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

    // MARK: - Crypto Helpers

    private static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    private static func toHex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func fromHex(_ hex: String) -> Data? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count % 2 == 0 else { return nil }
        var out = Data(capacity: clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        return out
    }

    private static func aes128ECBCrypt(key: Data, input: Data, encrypt: Bool) throws -> Data {
        guard key.count == 16, !input.isEmpty, input.count % 16 == 0 else {
            throw SunshineError.pairingFailed("Invalid AES-128-ECB buffer size.")
        }
        var out = [UInt8](repeating: 0, count: input.count + 16)
        let rc: Int32 = key.withUnsafeBytes { keyPtr in
            input.withUnsafeBytes { inPtr in
                nd_aes128_ecb_crypt(
                    keyPtr.bindMemory(to: UInt8.self).baseAddress,
                    inPtr.bindMemory(to: UInt8.self).baseAddress,
                    input.count,
                    &out,
                    encrypt ? 1 : 0
                )
            }
        }
        guard rc > 0 else {
            throw SunshineError.pairingFailed("AES-128-ECB operation failed (\(rc)).")
        }
        return Data(out.prefix(Int(rc)))
    }

    private static func extractCertSignature(certPEM: String) throws -> Data {
        var buf = [UInt8](repeating: 0, count: 1024)
        let rc = nd_x509_get_signature(certPEM, &buf, buf.count)
        guard rc > 0 else {
            throw SunshineError.pairingFailed("Failed to read client cert signature (\(rc)).")
        }
        return Data(buf.prefix(Int(rc)))
    }

    private static func rsaSHA256Sign(keyPath: String, data: Data) throws -> Data {
        var buf = [UInt8](repeating: 0, count: 1024)
        let rc: Int32 = data.withUnsafeBytes { ptr in
            nd_rsa_sha256_sign_file(keyPath, ptr.bindMemory(to: UInt8.self).baseAddress, data.count, &buf, buf.count)
        }
        guard rc > 0 else {
            throw SunshineError.pairingFailed("RSA-SHA256 signing failed (\(rc)).")
        }
        return Data(buf.prefix(Int(rc)))
    }

    private static func extractCertCN(certPEM: String) -> String? {
        var buf = [CChar](repeating: 0, count: 256)
        let rc = nd_x509_get_subject_cn(certPEM, &buf, buf.count)
        guard rc == 0 else { return nil }
        return String(cString: buf)
    }
}

// MARK: - TLS Delegate

private final class SunshineTLSDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let identity: SecIdentity

    init(identity: SecIdentity) {
        self.identity = identity
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let method = challenge.protectionSpace.authenticationMethod
        if method == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else if method == NSURLAuthenticationMethodClientCertificate {
            completionHandler(.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .forSession))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

// MARK: - Minimal XML Parser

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
