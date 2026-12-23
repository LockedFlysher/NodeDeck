import CryptoKit
import Foundation

// MARK: - Lightweight Zero-Dependency PeerFS HTTP Client (Privacy Screen & Clipboard Sync)

public struct PeerPrivacyResult: Decodable, Sendable {
    public let ok: Bool
    public let privacyActive: Bool
    public let message: String

    enum CodingKeys: String, CodingKey {
        case ok
        case privacyActive = "privacy_active"
        case message
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        self.privacyActive = (try? c.decode(Bool.self, forKey: .privacyActive)) ?? false
        self.message = (try? c.decode(String.self, forKey: .message)) ?? ""
    }
}

public struct PeerClipboardSnapshot: Decodable, Sendable {
    public let ok: Bool
    public let changed: Bool
    public let text: String?
    public let hash: String
    public let empty: Bool

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        self.changed = (try? c.decode(Bool.self, forKey: .changed)) ?? false
        self.text = try? c.decodeIfPresent(String.self, forKey: .text)
        self.hash = (try? c.decode(String.self, forKey: .hash)) ?? ""
        self.empty = (try? c.decode(Bool.self, forKey: .empty)) ?? false
    }

    enum CodingKeys: String, CodingKey {
        case ok, changed, text, hash, empty
    }
}

public enum StreamPeerClient {
    public static let maxClipboardBytes = 256 * 1024

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3.5
        cfg.timeoutIntervalForResource = 5.0
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    public static func clipboardHash(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func makeURL(host: String, port: Int, path: String) -> URL? {
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return URL(string: "http://\(formattedHost):\(port)\(path)")
    }

    private static func buildRequest(
        host: String,
        port: Int,
        path: String,
        method: String,
        authToken: String,
        clientToken: String,
        jsonBody: [String: Any]? = nil,
        timeout: TimeInterval = 3.0
    ) throws -> URLRequest {
        guard let url = makeURL(host: host, port: port, path: path) else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue(authToken, forHTTPHeaderField: "X-NodeDeck-Mesh-Auth")
        if !clientToken.isEmpty {
            req.setValue(clientToken, forHTTPHeaderField: "X-NodeDeck-Client-Token")
        }
        if let jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        }
        return req
    }

    public static func setPrivacyScreen(
        host: String,
        port: Int,
        authToken: String,
        clientToken: String,
        enabled: Bool
    ) async throws -> PeerPrivacyResult {
        let req = try buildRequest(
            host: host,
            port: port,
            path: "/peer/v1/privacy",
            method: "POST",
            authToken: authToken,
            clientToken: clientToken,
            jsonBody: ["enabled": enabled],
            timeout: 4.0
        )
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(PeerPrivacyResult.self, from: data)
    }

    public static func getClipboard(
        host: String,
        port: Int,
        authToken: String,
        clientToken: String,
        sinceHash: String?
    ) async throws -> PeerClipboardSnapshot {
        var path = "/peer/v1/clipboard"
        if let since = sinceHash, !since.isEmpty {
            let encoded = since.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? since
            path += "?since=\(encoded)"
        }
        let req = try buildRequest(
            host: host,
            port: port,
            path: path,
            method: "GET",
            authToken: authToken,
            clientToken: clientToken,
            timeout: 1.5
        )
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(PeerClipboardSnapshot.self, from: data)
    }

    public static func setClipboard(
        host: String,
        port: Int,
        authToken: String,
        clientToken: String,
        text: String
    ) async throws -> String {
        struct SetResp: Decodable {
            let hash: String?
        }
        let req = try buildRequest(
            host: host,
            port: port,
            path: "/peer/v1/clipboard",
            method: "POST",
            authToken: authToken,
            clientToken: clientToken,
            jsonBody: ["text": text],
            timeout: 2.0
        )
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let resp = try? JSONDecoder().decode(SetResp.self, from: data)
        return resp?.hash ?? clipboardHash(text)
    }
}
