import XCTest
import TerminalCore
@testable import TerminalApp

final class TerminalsBrowserLoginTests: XCTestCase {
    @MainActor
    func testLoopbackCallbackRejectsWrongStateAndAcceptsTheExpectedIssuer() async throws {
        let browser = try TerminalsBrowserLogin()
        defer { browser.cancel() }
        let redirect = try await browser.start()
        let metadata = try TerminalsOAuthMetadata.decode(Data(#"{"issuer":"https://terminals.example.com","authorization_endpoint":"https://terminals.example.com/oauth/authorize","token_endpoint":"https://terminals.example.com/oauth/token","terminals_api":"https://api.example.com","code_challenge_methods_supported":["S256"]}"#.utf8), expectedIssuer: "https://terminals.example.com")
        let flow = try TerminalsOAuthFlow(metadata: metadata, redirectURI: redirect)
        var opened = false
        let authorization = Task { try await browser.authorize(flow, openBrowser: { _ in opened = true; return true }) }
        while !opened { try await Task.sleep(for: .milliseconds(10)) }
        let invalid = URL(string: redirect + "?state=wrong&iss=https%3A%2F%2Fterminals.example.com&code=code")!
        let (_, rejected) = try await URLSession.shared.data(from: invalid)
        XCTAssertEqual((rejected as? HTTPURLResponse)?.statusCode, 400)
        let valid = URL(string: redirect + "?state=\(flow.state)&iss=https%3A%2F%2Fterminals.example.com&code=code")!
        let (_, accepted) = try await URLSession.shared.data(from: valid)
        XCTAssertEqual((accepted as? HTTPURLResponse)?.statusCode, 200)
        let code = try await authorization.value
        XCTAssertEqual(code, "code")
    }
}
