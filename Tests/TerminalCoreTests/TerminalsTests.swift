import XCTest
@testable import TerminalCore

final class TerminalsTests: XCTestCase {
    func testProfileAllowsOnlyAnOriginAndKeepsCredentialsOutOfURLs() throws {
        let profile = try JSONDecoder().decode(TerminalsProfile.self, from: Data(#"{"origin":"https://example.com/","token":"test.jwt","expires_at":"2099-01-01T00:00:00Z"}"#.utf8)).validated()
        XCTAssertEqual(profile.origin, "https://example.com")
        XCTAssertEqual(try profile.request(path: "/api/v1/terminals").value(forHTTPHeaderField: "X-Domino-SSO-Token"), "test.jwt")
        for origin in ["http://example.com", "https://example.com/api", "https://user:password@example.com", "https://example.com/?token=secret", "https://example.com/#fragment", "file:///tmp/api"] {
            XCTAssertThrowsError(try TerminalsProfile(origin: origin, token: "token").validated())
        }
        XCTAssertNoThrow(try TerminalsProfile(origin: "http://127.0.0.1:38731", token: "").validated())
        XCTAssertThrowsError(try TerminalsProfile(origin: "https://example.com", token: "token\r\nInjected: value").validated())
        XCTAssertThrowsError(try TerminalsProfile(origin: "https://example.com", token: "token", expiresAt: "2000-01-01T00:00:00Z").validated())
        XCTAssertThrowsError(try profile.request(path: "https://other.example/api/v1/terminals"))
    }

    func testWorkspaceCookieIsScopedAndSurvivesTokenRenewal() throws {
        var profile = TerminalsProfile(origin: "https://example.com", token: "old-token")
        let cookie = String(repeating: "a", count: 64)
        try profile.acceptCookie("__Host-terminals-workspace=\(cookie); Secure; HttpOnly; Path=/")
        profile.expiresAt = "2000-01-01T00:00:00Z"
        let renewed = try TerminalsProfile(origin: "https://example.com/", token: "new-token").replacing(profile)
        let request = try renewed.request(path: "/api/v1/terminals/42/connect", webSocket: true)
        XCTAssertEqual(request.url?.absoluteString, "wss://example.com/api/v1/terminals/42/connect")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://example.com")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "__Host-terminals-workspace=\(cookie)")
        XCTAssertNil(try TerminalsProfile(origin: "https://other.example", token: "new-token").replacing(profile).workspaceCookie)
        XCTAssertThrowsError(try profile.acceptCookie("__Host-terminals-workspace=invalid; Path=/"))
    }

    func testWorkspaceRecordsAndOpenRequestsMatchTheProtocol() throws {
        let record = try JSONDecoder().decode(TerminalsRecord.self, from: Data(#"{"id":42,"kind":"tmux","host":"local","session":"opaque-0","label":"Local","session_info":{"id":"opaque-0","name":"work","prefix":"C-a"},"ended":false}"#.utf8))
        XCTAssertEqual(record.target, .tmux(host: "local", session: "opaque-0"))
        XCTAssertEqual(record.displayName, "Local · work")
        let request = try record.target.body(cols: 500, rows: 250)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: request) as? [String: Any])
        XCTAssertEqual(json["session"] as? String, "opaque-0")
        XCTAssertEqual(json["kind"] as? String, "tmux")
        XCTAssertEqual(json["rows"] as? Int, 250)
        XCTAssertThrowsError(try record.target.body(cols: 0, rows: 24))
        XCTAssertThrowsError(try record.target.body(cols: 80, rows: 251))
        let host = try JSONDecoder().decode(TerminalsHost.self, from: Data(#"{"id":"local","label":"Local","online":false,"can_open_shell":true,"sessions":[]}"#.utf8))
        XCTAssertTrue(host.canOpenShell)
        XCTAssertFalse(host.online)
    }
}
