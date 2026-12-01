import XCTest
import TerminalCore
@testable import TerminalApp

final class TerminalsBatchTests: XCTestCase {
    @MainActor
    func testBatchAttemptsAllTargetsKeepsSuccessAndRecoversLostResponses() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("server.py")
        try #"""
import http.server, json, pathlib, sys
root = pathlib.Path(sys.argv[1])
records = [dict(id=i, kind='local', host='test', label='Shell', ended=False) for i in (1,2)]
profiles = [dict(id='p'+str(i), label='SSH '+str(i)) for i in range(14)] + [dict(id='lost',label='Lost response'),dict(id='full',label='Capacity')]
calls = []
cookie = '__Host-terminals-workspace=' + 'a'*64
class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def respond(self, code, body):
        self.send_response(code)
        if self.path == '/api/v1/terminals': self.send_header('Set-Cookie',cookie+'; Secure; HttpOnly; Path=/')
        self.end_headers(); self.wfile.write(json.dumps(body).encode())
    def do_GET(self):
        if self.path == '/api/v1/terminals': self.respond(200,records)
        elif self.headers.get('Cookie') != cookie: self.respond(403,[])
        elif self.path == '/api/v1/hosts': self.respond(200,[dict(id='test',label='Host',online=True,can_open_shell=True,sessions=[])])
        elif self.path == '/api/v1/ssh/profiles': self.respond(200,profiles)
        else: self.respond(404,[])
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        if self.headers.get('Cookie') != cookie: self.respond(403,[]); return
        profile = body.get('profile'); calls.append(profile)
        (root/'calls').write_text(json.dumps(calls))
        if profile == 'full': self.respond(429,{'error':'Workspace capacity'}); return
        record = dict(id=len(records)+1,kind='ssh',profile=profile,label=profile,ended=False)
        records.append(record)
        self.respond(500 if profile == 'lost' else 200,record)
server = http.server.HTTPServer(('127.0.0.1',0),Handler)
(root/'origin').write_text('http://127.0.0.1:'+str(server.server_port))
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
        let client = try TerminalsClient(profile: TerminalsProfile(origin: origin, token: ""))
        let store = TerminalsWorkspace(client: client)
        let refresh = Task { await store.refresh() }
        await Task.yield()
        let result = try await store.openAll(configuration: Configuration())
        _ = await refresh.value
        XCTAssertEqual(result.records.count, 17)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertTrue(result.failures.first?.contains("Capacity") == true)
        XCTAssertFalse(store.connectingAll)
        let calls = try JSONDecoder().decode([String].self, from: Data(contentsOf: directory.appendingPathComponent("calls")))
        XCTAssertEqual(calls.count, 16, "Every target must be attempted, without a hidden client limit")
        XCTAssertEqual(calls.filter { $0 == "lost" }.count, 1, "A lost response must never repeat a POST")
        let repeated = try await store.openAll(configuration: Configuration())
        XCTAssertEqual(repeated.records.map(\.id), result.records.map(\.id))
        let repeatedCalls = try JSONDecoder().decode([String].self, from: Data(contentsOf: directory.appendingPathComponent("calls")))
        XCTAssertEqual(repeatedCalls, calls + ["full"])
    }

    @MainActor
    func testBatchAttachmentReusesTabsAndRecreatedTargetsButKeepsSeparateShells() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspace = Workspace(configurationURL: directory.appendingPathComponent("config.json"))
        defer { workspace.shutdown() }
        let client = try TerminalsClient(profile: TerminalsProfile(origin: "http://127.0.0.1:12345", token: ""))
        func record(_ id: Int, kind: String, field: String) throws -> TerminalsRecord {
            try JSONDecoder().decode(TerminalsRecord.self, from: Data("{\"id\":\(id),\"kind\":\"\(kind)\",\(field),\"label\":\"Test\",\"ended\":false}".utf8))
        }
        let ssh = try record(1, kind: "ssh", field: #""profile":"test""#)
        let shells = try [2,3].map { try record($0, kind: "local", field: #""host":"local""#) }
        let original = workspace.attachTerminals([ssh] + shells, client: client)
        XCTAssertEqual(original.count, 3)
        let selected = workspace.selectedID
        _ = workspace.attachTerminals([ssh] + shells, client: client)
        XCTAssertEqual(workspace.sessions.count, 3)
        XCTAssertEqual(workspace.selectedID, selected)
        let replacement = try record(4, kind: "ssh", field: #""profile":"test""#)
        let updated = workspace.attachTerminals([replacement] + shells, client: client)
        XCTAssertEqual(updated.first?.id, original.first?.id)
        XCTAssertEqual(workspace.sessions.count, 3)
        guard case .terminals(_, let current) = updated.first?.target else { return XCTFail("Missing Workspace session") }
        XCTAssertEqual(current.id, 4)
    }
}
