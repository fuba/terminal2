import XCTest
@testable import TerminalCore

final class TerminalsBatchTests: XCTestCase {
    func testPlanReusesLiveShellsAndIncludesOfflineShellsButOnlyOnlineTmux() throws {
        let records = try JSONDecoder().decode([TerminalsRecord].self, from: Data(#"[{"id":1,"kind":"local","host":"online","label":"one","ended":false},{"id":2,"kind":"local","host":"online","label":"two","ended":false},{"id":3,"kind":"ssh","profile":"ssh","label":"old","ended":true}]"#.utf8))
        let hosts = try JSONDecoder().decode([TerminalsHost].self, from: Data(#"[{"id":"online","label":"online","online":true,"can_open_shell":true,"sessions":[{"id":"a","name":"a"}]},{"id":"offline","label":"offline","online":false,"can_open_shell":true,"sessions":[{"id":"b","name":"b"}]}]"#.utf8))
        let profiles = try JSONDecoder().decode([TerminalsSSHProfile].self, from: Data(#"[{"id":"ssh","label":"SSH"},{"id":"ssh","label":"SSH duplicate"}]"#.utf8))
        let targets = TerminalsWorkspacePlan.missingTargets(records: records, hosts: hosts, profiles: profiles).map(\.target)
        XCTAssertEqual(targets, [.tmux(host: "online", session: "a"), .local(host: "offline"), .ssh(profile: "ssh")])
    }
}
