import XCTest
import TerminalCore
@testable import TerminalApp

final class PersistentSidebarTests: XCTestCase {
    @MainActor
    func testSharedSplitOrderTitleRemovalAndSelection() throws {
        let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)
        let decoder = JSONDecoder()
        let layout = try decoder.decode(PersistentLayout.self, from: Data(#"""
        {"tabs":[{"title":"Pair","pane":{"kind":"split","first":{"kind":"terminal","id":"\#(b)"},"second":{"kind":"terminal","id":"\#(a)"}}}]}
        """#.utf8))
        func record(_ id: String, _ title: String) throws -> PersistentTerminal {
            try decoder.decode(PersistentTerminal.self, from: Data(#"{"id":"\#(id)","label":"Lab","machine":"lab","status":"running","title":"\#(title)"}"#.utf8))
        }
        XCTAssertThrowsError(try record("../bad", "bad"))
        let client = try TerminalsClient(profile: TerminalsProfile(origin: "http://127.0.0.1:12345", token: ""))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace(configurationURL: folder.appendingPathComponent("config.json"))
        defer { workspace.shutdown() }
        workspace.open(.command("Local", "true"))
        let local = workspace.selectedID
        workspace.reconcilePersistent(try layout.ordered([record(a,"A"), record(b,"B")]), client: client)
        XCTAssertEqual(workspace.sessions.map(\.title), ["B","A","Local"])
        XCTAssertEqual(workspace.selectedID, local)
        let active = workspace.sessions[1]
        workspace.select(active.id)
        workspace.reconcilePersistent(try [record(a,"Changed")], client: client)
        XCTAssertTrue(workspace.selected === active)
        XCTAssertEqual(workspace.sessions.map(\.title), ["Changed","Local"])
        let shell = try decoder.decode(TerminalsRecord.self, from: Data(#"{"id":1,"kind":"local","host":"lab","label":"Lab","ended":false}"#.utf8))
        workspace.attachTerminals([shell], client: client)
        XCTAssertTrue(workspace.selected === active, "Legacy refresh must not steal the selected persistent session")
        workspace.reconcilePersistent([], client: client)
        XCTAssertEqual(workspace.selectedID, local)
    }
}
