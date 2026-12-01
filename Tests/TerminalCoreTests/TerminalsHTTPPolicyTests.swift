import XCTest
@testable import TerminalCore

final class TerminalsHTTPPolicyTests: XCTestCase {
    @MainActor
    func testHeadersCookiePersistenceAndRedirectRefusalOverHTTP() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("server.py")
        try #"""
import http.server, pathlib, sys
root = pathlib.Path(sys.argv[1])
class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_GET(self):
        origin = 'http://127.0.0.1:' + str(self.server.server_port)
        if self.path == '/stolen':
            (root/'stolen').write_text('redirect followed')
        if self.headers.get('Origin') != origin or self.headers.get('X-Domino-SSO-Token') != 'test-only-token':
            self.send_response(403); self.end_headers(); return
        if self.path == '/api/v1/terminals':
            self.send_response(200)
            self.send_header('Set-Cookie', '__Host-terminals-workspace=' + 'a'*64 + '; Secure; HttpOnly; Path=/')
            self.end_headers(); self.wfile.write(b'[]'); return
        if self.path == '/api/v1/ssh/profiles':
            if self.headers.get('Cookie') != '__Host-terminals-workspace=' + 'a'*64:
                self.send_response(403); self.end_headers(); return
            self.send_response(200); self.end_headers(); self.wfile.write(b'[]'); return
        self.send_response(302)
        self.send_header('Location', origin + '/stolen')
        self.end_headers()
server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
(root/'origin').write_text('http://127.0.0.1:' + str(server.server_port))
server.serve_forever()
"""#.write(to: script, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, directory.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        let originFile = directory.appendingPathComponent("origin")
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: originFile.path), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let origin = try String(contentsOf: originFile, encoding: .utf8)
        var saved: TerminalsProfile?
        let client = try TerminalsClient(profile: TerminalsProfile(origin: origin, token: "test-only-token"), save: { saved = $0 })
        _ = try await client.terminals()
        XCTAssertEqual(saved?.workspaceCookie, String(repeating: "a", count: 64))
        _ = try await client.sshProfiles()
        do {
            _ = try await client.hosts()
            XCTFail("Redirect was accepted")
        } catch { XCTAssertTrue(error.localizedDescription.contains("302")) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("stolen").path))
    }
}
