import XCTest
import AppKit
import SwiftTerm
import TerminalCore
@testable import TerminalApp

final class TerminalsIntegrationTests: XCTestCase {
    @MainActor
    func testPersistentObserverSwitchesControlOnInputAndReleasesIt() async throws {
        guard let origin = ProcessInfo.processInfo.environment["TERMINALS_TEST_V2"] else {
            throw XCTSkip("Set TERMINALS_TEST_V2 to an isolated hub with a disposable running shell")
        }
        let client = try TerminalsClient(profile: TerminalsProfile(origin: origin, token: ""))
        let records = try await client.persistentSessions()
        let item = try XCTUnwrap(records.first)
        let writer = try client.connect(item, observing: false)
        writer.start()
        defer { writer.disconnect() }
        try await waitUntil { writer.ready }
        var config = Configuration(); config.useMetal = false
        let session = TerminalSession(target: .persistent(origin: origin, record: item), configuration: config, terminalsClient: client)
        defer { session.close() }
        session.start(configuration: config)
        try await waitUntil { session.running }
        XCTAssertTrue(writer.ready)
        let marker = UUID().uuidString.prefix(8)
        session.terminal.send(txt: "printf 'SIDEBAR_%s")
        session.terminal.send(txt: "\\n' '\(marker)'\r")
        try await waitUntil { !writer.ready && session.terminal.visibleRowsText(0..<session.rows).joined().contains("SIDEBAR_\(marker)") }
        session.releaseControl()
        try await waitUntil { session.running && session.status == "閲覧中" }
        let next = try client.connect(item, observing: false)
        defer { next.disconnect() }
        next.start()
        try await waitUntil { next.ready }
        XCTAssertTrue(session.running)
    }

    @MainActor
    func testRealBatchRestoresEveryShellAndConnectsBackgroundTabsWithoutDuplicates() async throws {
        guard let origin = ProcessInfo.processInfo.environment["TERMINALS_TEST_ORIGIN"] else { throw XCTSkip("Set TERMINALS_TEST_ORIGIN to an isolated Terminals local-auth hub") }
        let client = try TerminalsClient(profile: TerminalsProfile(origin: origin, token: ""))
        _ = try await client.terminals()
        let hosts = try await client.hosts()
        let host = try XCTUnwrap(hosts.first { $0.canOpenShell })
        let first = try await client.open(.local(host: host.id), cols: 80, rows: 24)
        let second = try await client.open(.local(host: host.id), cols: 80, rows: 24)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspace = Workspace(configurationURL: directory.appendingPathComponent("config.json"))
        defer { workspace.shutdown() }
        let store = TerminalsWorkspace(client: client)
        let batch = try await store.openAll(configuration: workspace.configuration)
        do {
            XCTAssertTrue(batch.failures.isEmpty, batch.failures.joined(separator: "\n"))
            XCTAssertTrue(batch.records.contains { $0.id == first.id })
            XCTAssertTrue(batch.records.contains { $0.id == second.id })
            XCTAssertTrue(batch.records.contains { if case .tmux = $0.target { return true }; return false })
            let attached = workspace.attachTerminals(batch.records, client: client)
            attached.forEach { $0.reconnectTerminals(client: client) }
            try await waitUntil { attached.allSatisfy { $0.running } }
            for session in attached { session.terminal.send(txt: "printf 'BATCH_%s\\n' 'READY'\r") }
            try await waitUntil { attached.allSatisfy { $0.terminal.visibleRowsText(0..<$0.rows).joined().contains("BATCH_READY") } }
            let repeated = try await store.openAll(configuration: workspace.configuration)
            XCTAssertEqual(Set(repeated.records.map(\.id)), Set(batch.records.map(\.id)))
            let again = workspace.attachTerminals(repeated.records, client: client)
            XCTAssertEqual(again.map(\.id), attached.map(\.id))
            XCTAssertTrue(again.allSatisfy { $0.running })
            XCTAssertEqual(workspace.sessions.count, batch.records.count)
        } catch {
            for record in batch.records { try? await client.delete(record.id) }
            throw error
        }
        workspace.shutdown()
        for record in batch.records { try await client.delete(record.id) }
    }

    @MainActor
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(predicate())
        if !predicate() { throw TerminalError.message("Terminals integration timed out") }
    }

    @MainActor
    func testRealWorkspacePTYReconnectResizeTakeoverAndDelete() async throws {
        guard let origin = ProcessInfo.processInfo.environment["TERMINALS_TEST_ORIGIN"] else {
            throw XCTSkip("Set TERMINALS_TEST_ORIGIN to an isolated Terminals local-auth hub")
        }
        let client = try TerminalsClient(profile: TerminalsProfile(origin: origin, token: ""))
        _ = try await client.terminals()
        let hosts = try await client.hosts()
        let host = try XCTUnwrap(hosts.first { $0.canOpenShell })
        _ = try await client.sshProfiles()
        let record = try await client.open(.local(host: host.id), cols: 80, rows: 24)
        var configuration = Configuration(); configuration.useMetal = false
        let session = TerminalSession(target: .terminals(origin: origin, record: record), configuration: configuration, terminalsClient: client)
        let restored = TerminalSession(target: session.target, configuration: configuration, terminalsClient: client)
        defer { session.close(); restored.close() }
        do {
            session.start(configuration: configuration)
            try await waitUntil { session.running }
            session.terminal.resize(cols: 510, rows: 260)
            XCTAssertEqual(session.columns, 500)
            XCTAssertEqual(session.rows, 250)
            session.terminal.resize(cols: 93, rows: 27)
            let marker = "T2_REMOTE_日本語_OK"
            session.terminal.send(txt: "stty size; printf 'T2_REMOTE_%s_OK\\n' '日本語'\r")
            try await waitUntil { session.terminal.visibleRowsText(0..<session.rows).joined().contains(marker) }
            XCTAssertTrue(session.terminal.visibleRowsText(0..<session.rows).joined().contains("27 93"))
            let window = NSWindow(contentRect: session.terminal.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = session.terminal
            defer { window.close() }
            session.terminal.send(txt: #"python3 -c 'import os,tty; tty.setraw(0); os.write(1,b"\x1b[?1000h\x1b[?1006h"); data=b""; exec("while not data.endswith(b\"m\"):\n data+=os.read(0,1)"); os.write(1,b"\x1b[?1000l\x1b[?1006lREMOTE_MOUSE_"+data.hex().encode())'"# + "\r")
            try await waitUntil { session.terminal.currentMouseMode != .off }
            let point = NSPoint(x: 4, y: session.terminal.bounds.maxY - 5)
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                if type == .leftMouseDown { session.terminal.mouseDown(with: event) }
                else { session.terminal.mouseUp(with: event) }
            }
            try await waitUntil { session.terminal.visibleRowsText(0..<session.rows).joined().contains("REMOTE_MOUSE_1b5b3c303b313b314d1b5b3c303b313b316d") }
            session.close()
            let detached = try await client.terminals()
            XCTAssertFalse(try XCTUnwrap(detached.first { $0.id == record.id }).ended)
            restored.start(configuration: configuration)
            try await waitUntil { restored.running && restored.terminal.visibleRowsText(0..<restored.rows).joined().contains(marker) }
            let replacement = try client.connect(record.id)
            defer { replacement.disconnect() }
            replacement.start()
            try await waitUntil { replacement.ready && !restored.running }
            XCTAssertEqual(restored.status, "別のクライアントに操作が移りました")
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertFalse(restored.running)
            try await client.delete(record.id)
            let remaining = try await client.terminals()
            XCTAssertFalse(remaining.contains { $0.id == record.id })
        } catch {
            try? await client.delete(record.id)
            throw error
        }
    }

    @MainActor
    func testRealTmuxTerminalCanBeReopenedWithoutCreatingAnotherRecord() async throws {
        guard let origin = ProcessInfo.processInfo.environment["TERMINALS_TEST_ORIGIN"] else { throw XCTSkip("Set TERMINALS_TEST_ORIGIN to an isolated Terminals local-auth hub") }
        let client = try TerminalsClient(profile: TerminalsProfile(origin: origin, token: ""))
        _ = try await client.terminals()
        let hosts = try await client.hosts()
        let host = try XCTUnwrap(hosts.first { $0.online && !$0.sessions.isEmpty })
        let tmux = try XCTUnwrap(host.sessions.first)
        let target = TerminalsTarget.tmux(host: host.id, session: tmux.id)
        let record = try await client.open(target, cols: 80, rows: 24)
        do {
            let stream = try client.connect(record.id)
            var output = Data()
            stream.onEvent = { if case .bytes(let bytes) = $0 { output.append(bytes) } }
            stream.start()
            defer { stream.disconnect() }
            try await waitUntil { stream.ready }
            stream.send(Data("printf 'T2_TMUX_%s\\n' 'OK'\r".utf8))
            try await waitUntil { String(decoding: output, as: UTF8.self).contains("T2_TMUX_OK") }
            stream.disconnect()
            let existing = try await client.open(target, cols: 80, rows: 24)
            XCTAssertEqual(existing.id, record.id)
            try await client.delete(record.id)
            let nextHosts = try await client.hosts()
            XCTAssertTrue(nextHosts.contains { $0.sessions.contains { $0.id == tmux.id } })
        } catch {
            try? await client.delete(record.id)
            throw error
        }
    }

    @MainActor
    func testRemoteParserSuppressesQueriesButStillForwardsUserInput() async throws {
        let delegate = InputCapture()
        let view = NativeTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400), options: TerminalOptions(cols: 80, rows: 24), serverHandlesQueries: true)
        view.terminalDelegate = delegate
        view.feed(text: "\u{1b}[6n\u{1b}[c\u{1b}]10;?\u{07}")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(delegate.bytes.isEmpty)
        view.send(txt: "日本語\r")
        try await waitUntil { !delegate.bytes.isEmpty }
        XCTAssertEqual(delegate.bytes, Data("日本語\r".utf8))
    }
}

@MainActor
private final class InputCapture: TerminalViewDelegate {
    var bytes = Data()
    func send(source: TerminalView, data: ArraySlice<UInt8>) { bytes.append(contentsOf: data) }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
