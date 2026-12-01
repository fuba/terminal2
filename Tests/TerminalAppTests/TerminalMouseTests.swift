import XCTest
import AppKit
import SwiftTerm
import TerminalCore
@testable import TerminalApp

final class TerminalMouseTests: XCTestCase {
    @MainActor
    private func event(_ type: NSEvent.EventType, at point: NSPoint, window: NSWindow, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: 0,
                          windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    }

    @MainActor
    func testTUIReportsClicksButKeepsDragSelectionLocal() async throws {
        for remote in [false, true] {
            let capture = MouseCapture()
            let view = NativeTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400), options: TerminalOptions(cols: 80, rows: 24), serverHandlesQueries: remote)
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { window.close() }
            view.terminalDelegate = capture
            view.feed(text: "clickable terminal text\u{1b}[?1000h\u{1b}[?1006h")
            try await Task.sleep(for: .milliseconds(30))
            let start = NSPoint(x: 4, y: view.bounds.maxY - 5)
            view.mouseDown(with: event(.leftMouseDown, at: start, window: window))
            view.mouseUp(with: event(.leftMouseUp, at: start, window: window))
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertTrue(String(decoding: capture.bytes, as: UTF8.self).contains("\u{1b}[<0;1;1M"), "remote=\(remote) \(capture.bytes)")
            XCTAssertTrue(String(decoding: capture.bytes, as: UTF8.self).contains("\u{1b}[<0;1;1m"))
            capture.bytes = Data()
            let end = NSPoint(x: 100, y: start.y)
            view.mouseDown(with: event(.leftMouseDown, at: start, window: window))
            view.mouseDragged(with: event(.leftMouseDragged, at: end, window: window))
            view.mouseUp(with: event(.leftMouseUp, at: end, window: window))
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertTrue(capture.bytes.isEmpty, "Dragging must select locally")
            XCTAssertTrue(view.selectionActive)
            XCTAssertFalse((view.getSelection() ?? "").isEmpty)
            view.mouseDown(with: event(.leftMouseDown, at: start, window: window, flags: .shift))
            view.mouseUp(with: event(.leftMouseUp, at: start, window: window, flags: .shift))
            XCTAssertTrue(capture.bytes.isEmpty, "Shift-click must remain local")
            if remote {
                view.feed(text: "\u{1b}[6n\u{1b}[c")
                try await Task.sleep(for: .milliseconds(30))
                XCTAssertTrue(capture.bytes.isEmpty, "Protocol queries must still be handled by the server")
            }
        }
    }

    @MainActor
    func testClickReachesARealPTYInSGRFormat() async throws {
        var configuration = Configuration(); configuration.useMetal = false
        let command = #"python3 -c 'import os,tty; tty.setraw(0); os.write(1,b"\x1b[?1000h\x1b[?1006h__READY__"); data=b""; exec("while not data.endswith(b\"m\"):\n data+=os.read(0,1)"); os.write(1,b"__MOUSE__"+data.hex().encode())'"#
        let session = TerminalSession(target: .command("Mouse PTY", command), configuration: configuration)
        let view = session.terminal
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { session.close(); window.close() }
        session.start(configuration: configuration)
        func output() -> String { String(decoding: view.getBufferAsData(), as: UTF8.self) }
        let ready = Date().addingTimeInterval(8)
        while !output().contains("__READY__"), Date() < ready { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(output().contains("__READY__"), output())
        let point = NSPoint(x: 4, y: view.bounds.maxY - 5)
        view.mouseDown(with: event(.leftMouseDown, at: point, window: window))
        view.mouseUp(with: event(.leftMouseUp, at: point, window: window))
        let finished = Date().addingTimeInterval(8)
        while session.running, Date() < finished { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(session.running)
        XCTAssertTrue(output().contains("__MOUSE__1b5b3c303b313b314d1b5b3c303b313b316d"), output())
    }

    @MainActor
    func testRemoteWheelIsForwardedAsPointerInput() async throws {
        let capture = MouseCapture()
        let view = NativeTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400), options: TerminalOptions(cols: 80, rows: 24), serverHandlesQueries: true)
        view.terminalDelegate = capture
        view.feed(text: "\u{1b}[?1000h\u{1b}[?1006h")
        let cgEvent = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0))
        view.forwardScrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: cgEvent)))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(String(decoding: capture.bytes, as: UTF8.self).contains("\u{1b}[<64;"), "\(capture.bytes)")
    }
}

@MainActor
private final class MouseCapture: TerminalViewDelegate {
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
