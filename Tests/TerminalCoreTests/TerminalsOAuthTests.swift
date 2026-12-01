import XCTest
@testable import TerminalCore

final class TerminalsOAuthTests: XCTestCase {
    private let metadata = Data(#"{"issuer":"https://terminals.example.com","authorization_endpoint":"https://terminals.example.com/oauth/authorize","token_endpoint":"https://terminals.example.com/oauth/token","terminals_api":"https://api.example.com","code_challenge_methods_supported":["S256"]}"#.utf8)

    @MainActor
    func testLiveOAuthDiscovery() async throws {
        guard let issuer = ProcessInfo.processInfo.environment["TERMINALS_TEST_ISSUER"] else { throw XCTSkip("Set TERMINALS_TEST_ISSUER to verify a deployed OAuth server") }
        let metadata = try await TerminalsOAuthClient().discover(issuer)
        XCTAssertEqual(metadata.issuer, try TerminalsOAuthMetadata.origin(issuer))
        XCTAssertEqual(metadata.tokenEndpoint.path, "/oauth/token")
    }

    func testPKCEAndAuthorizationParameters() throws {
        let config = try TerminalsOAuthMetadata.decode(metadata, expectedIssuer: "https://terminals.example.com/")
        let flow = try TerminalsOAuthFlow(metadata: config, redirectURI: "http://127.0.0.1:12345/oauth/callback", verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", state: "test-state-12345678")
        let params = Dictionary(uniqueKeysWithValues: URLComponents(url: flow.authorizationURL, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value!) })
        XCTAssertEqual(params["code_challenge"], "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        XCTAssertEqual(params["code_challenge_method"], "S256")
        XCTAssertEqual(params["client_id"], "terminals-native")
        XCTAssertEqual(params["scope"], "terminals")
        XCTAssertNil(params["client_secret"])
        let callback = URL(string: "http://127.0.0.1:12345/oauth/callback?state=test-state-12345678&iss=https%3A%2F%2Fterminals.example.com&code=one-time-code")!
        XCTAssertEqual(try flow.code(from: callback), "one-time-code")
        let request = flow.tokenRequest(code: "a+b&c")
        XCTAssertTrue(String(decoding: request.httpBody!, as: UTF8.self).contains("code=a%2Bb%26c"))
    }

    func testOAuthRejectsIssuerConfusionAndUnsafeCallbacks() throws {
        XCTAssertThrowsError(try TerminalsOAuthMetadata.decode(metadata, expectedIssuer: "https://attacker.example"))
        let config = try TerminalsOAuthMetadata.decode(metadata, expectedIssuer: "https://terminals.example.com")
        let flow = try TerminalsOAuthFlow(metadata: config, redirectURI: "http://127.0.0.1:12345/oauth/callback")
        for query in ["state=wrong&iss=https://terminals.example.com&code=code", "state=\(flow.state)&iss=https://attacker.example&code=code", "state=\(flow.state)&state=\(flow.state)&iss=https://terminals.example.com&code=code"] {
            XCTAssertThrowsError(try flow.code(from: URL(string: flow.redirectURI + "?" + query)!))
        }
        XCTAssertThrowsError(try TerminalsOAuthFlow(metadata: config, redirectURI: "http://example.com/oauth/callback"))
        let tokens = Data(#"{"access_token":"access.jwt","token_type":"Bearer","expires_in":3600,"scope":"terminals"}"#.utf8)
        let profile = try flow.profile(from: tokens)
        XCTAssertEqual(profile.origin, "https://api.example.com")
        XCTAssertEqual(profile.token, "access.jwt")
        XCTAssertNotNil(profile.expiresAt)
    }
}
