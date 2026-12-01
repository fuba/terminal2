import CryptoKit
import Foundation
import Security

public struct TerminalsOAuthMetadata: Decodable, Sendable {
    public let issuer: String
    public let authorizationEndpoint: URL
    public let tokenEndpoint: URL
    public let terminalsAPI: String
    public let challengeMethods: [String]

    enum CodingKeys: String, CodingKey {
        case issuer
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case terminalsAPI = "terminals_api"
        case challengeMethods = "code_challenge_methods_supported"
    }

    public static func origin(_ input: String) throws -> String {
        let profile = try TerminalsProfile(origin: input, token: "validation").validated()
        guard profile.origin.hasPrefix("https://") else { throw TerminalError.message("OAuth の接続先には HTTPS オリジンを指定してください。") }
        return profile.origin
    }

    public static func decode(_ data: Data, expectedIssuer: String) throws -> Self {
        guard data.count <= 64 * 1024 else { throw TerminalError.message("OAuth メタデータが大きすぎます。") }
        let value = try JSONDecoder().decode(Self.self, from: data)
        let expected = try origin(expectedIssuer)
        guard value.issuer == expected, value.challengeMethods.contains("S256") else {
            throw TerminalError.message("OAuth の issuer または PKCE 方式が一致しません。")
        }
        for endpoint in [value.authorizationEndpoint, value.tokenEndpoint] {
            let parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
            guard endpoint.scheme == "https", parts?.user == nil, parts?.password == nil,
                  parts?.query == nil, parts?.fragment == nil,
                  endpoint.host == URL(string: expected)?.host, endpoint.port == URL(string: expected)?.port else {
                throw TerminalError.message("OAuth の認証エンドポイントが発行元と一致しません。")
            }
        }
        guard try origin(value.terminalsAPI) == value.terminalsAPI else { throw TerminalError.message("Terminals API のオリジンが不正です。") }
        return value
    }
}

public enum TerminalsOAuthError: LocalizedError {
    case invalidCallback
    case denied
    public var errorDescription: String? {
        switch self {
        case .invalidCallback: return "OAuth のコールバックを検証できませんでした。"
        case .denied: return "Terminals へのアクセスがキャンセルされました。"
        }
    }
}

public struct TerminalsOAuthFlow: Sendable {
    public let metadata: TerminalsOAuthMetadata
    public let redirectURI: String
    public let verifier: String
    public let state: String

    public init(metadata: TerminalsOAuthMetadata, redirectURI: String, verifier: String? = nil, state: String? = nil) throws {
        let url = URLComponents(string: redirectURI)
        guard url?.scheme == "http", ["127.0.0.1", "[::1]", "::1"].contains(url?.host ?? ""),
              let port = url?.port, (1...65535).contains(port), url?.path == "/oauth/callback",
              url?.query == nil, url?.fragment == nil, url?.user == nil, url?.password == nil else { throw TerminalsOAuthError.invalidCallback }
        self.metadata = metadata
        self.redirectURI = redirectURI
        self.verifier = try verifier ?? Self.random()
        self.state = try state ?? Self.random()
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        guard (43...128).contains(self.verifier.utf8.count), self.verifier.unicodeScalars.allSatisfy(allowed.contains),
              (16...256).contains(self.state.utf8.count), self.state.unicodeScalars.allSatisfy(allowed.contains) else { throw TerminalsOAuthError.invalidCallback }
    }

    private static func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw TerminalError.message("OAuth の乱数を生成できませんでした。")
        }
        return base64URL(Data(bytes))
    }
    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    public var authorizationURL: URL {
        var url = URLComponents(url: metadata.authorizationEndpoint, resolvingAgainstBaseURL: false)!
        url.queryItems = ["response_type": "code", "client_id": "terminals-native", "scope": "terminals",
                          "redirect_uri": redirectURI, "state": state,
                          "code_challenge": Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))), "code_challenge_method": "S256"]
            .sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        return url.url!
    }
    public func code(from callback: URL) throws -> String {
        guard let url = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              callback.scheme == URL(string: redirectURI)?.scheme, callback.host == URL(string: redirectURI)?.host,
              callback.port == URL(string: redirectURI)?.port, url.path == "/oauth/callback", url.fragment == nil,
              url.user == nil, url.password == nil else { throw TerminalsOAuthError.invalidCallback }
        var values: [String: String] = [:]
        for item in url.queryItems ?? [] {
            guard values[item.name] == nil, let value = item.value else { throw TerminalsOAuthError.invalidCallback }
            values[item.name] = value
        }
        guard values["state"] == state, values["iss"] == metadata.issuer else { throw TerminalsOAuthError.invalidCallback }
        if values["error"] == "access_denied" { throw TerminalsOAuthError.denied }
        guard values["error"] == nil, let code = values["code"], !code.isEmpty, code.utf8.count <= 4096 else { throw TerminalsOAuthError.invalidCallback }
        return code
    }
    public func tokenRequest(code: String) -> URLRequest {
        let values = ["grant_type": "authorization_code", "client_id": "terminals-native", "code": code, "redirect_uri": redirectURI, "code_verifier": verifier]
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let body = values.sorted { $0.key < $1.key }.map { $0.key + "=" + $0.value.addingPercentEncoding(withAllowedCharacters: unreserved)! }.joined(separator: "&")
        var request = URLRequest(url: metadata.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)
        return request
    }
    public func profile(from data: Data) throws -> TerminalsProfile {
        struct Token: Decodable { let access_token: String; let token_type: String; let expires_in: Int; let scope: String }
        guard data.count <= 64 * 1024 else { throw TerminalError.message("OAuth の応答が大きすぎます。") }
        let token = try JSONDecoder().decode(Token.self, from: data)
        guard token.token_type.lowercased() == "bearer", token.scope.split(separator: " ").contains("terminals"),
              (1...366 * 24 * 3600).contains(token.expires_in) else { throw TerminalError.message("OAuth のトークン応答が不正です。") }
        let expiresAt = ISO8601DateFormatter().string(from: Date().addingTimeInterval(Double(token.expires_in)))
        return try TerminalsProfile(origin: metadata.terminalsAPI, token: token.access_token, expiresAt: expiresAt).validated()
    }
}

@MainActor
public final class TerminalsOAuthClient {
    private let session: URLSession
    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil; configuration.httpShouldSetCookies = false; configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        session = URLSession(configuration: configuration, delegate: TerminalsRedirectPolicy(), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }
    public func discover(_ issuer: String) async throws -> TerminalsOAuthMetadata {
        let origin = try TerminalsOAuthMetadata.origin(issuer)
        let data = try await perform(URLRequest(url: URL(string: origin + "/.well-known/oauth-authorization-server")!))
        return try TerminalsOAuthMetadata.decode(data, expectedIssuer: origin)
    }
    public func exchange(_ flow: TerminalsOAuthFlow, code: String) async throws -> TerminalsProfile {
        try flow.profile(from: await perform(flow.tokenRequest(code: code)))
    }
    private func perform(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse, (200...299).contains(response.statusCode) else {
            throw TerminalError.message("OAuth サーバーに接続できませんでした。認証をやり直してください。")
        }
        return data
    }
}
