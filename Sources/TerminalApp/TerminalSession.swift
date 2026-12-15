import AppKit
import SwiftTerm
import TerminalCore
import Combine

enum LaunchTarget: Identifiable, Equatable {
    case shell(String)
    case command(String, String)
    case ssh(SSHProfile)
    case persistent(origin: String, record: PersistentTerminal)
    case terminals(origin: String, record: TerminalsRecord)
    var id: String {
        switch self {
        case .shell(let path): return "shell:" + path
        case .command(let name, _): return "bookmark:" + name
        case .ssh(let profile): return profile.id
        case .persistent(let origin, let record): return "persistent:" + origin + ":" + record.id
        case .terminals(let origin, let record): return "terminals:" + origin + ":" + String(record.id)
        }
    }
    var name: String {
        switch self {
        case .shell(let path): return URL(fileURLWithPath: path).lastPathComponent
        case .command(let name, _): return name
        case .ssh(let profile): return profile.name
        case .persistent(_, let record): return record.displayName
        case .terminals(_, let record): return record.displayName
        }
    }
    var symbol: String {
        switch self {
        case .ssh: return "network"
        case .persistent: return "display"
        case .terminals: return "rectangle.connected.to.line.below"
        default: return "terminal"
        }
    }
    var persistent: PersistentTerminal? { if case .persistent(_, let item) = self { return item }; return nil }
    var isTerminals: Bool { if case .terminals = self { return true }; return persistent != nil }
}

/// LocalProcess delivers all callbacks on the main queue; window-size reads may occur off-queue.
private final class ProcessBridge: LocalProcessDelegate {
    weak var session: TerminalSession?
    private let lock = NSLock()
    private var size = winsize(ws_row: 32, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0)
    func updateSize(cols: Int, rows: Int, pixels: CGSize) {
        lock.lock(); defer { lock.unlock() }
        size = winsize(ws_row: UInt16(clamping: rows), ws_col: UInt16(clamping: cols), ws_xpixel: UInt16(clamping: Int(pixels.width)), ws_ypixel: UInt16(clamping: Int(pixels.height)))
    }
    func getWindowSize() -> winsize { lock.lock(); defer { lock.unlock() }; return size }
    func dataReceived(slice: ArraySlice<UInt8>) {
        MainActor.assumeIsolated { session?.receive(Data(slice)) }
    }
    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        MainActor.assumeIsolated { session?.didExit(exitCode) }
    }
    func processFailedToStart(_ source: LocalProcess, error: LocalProcessError) {
        MainActor.assumeIsolated { session?.failed(error.localizedDescription) }
    }
}

@MainActor
final class TerminalSession: NSObject, ObservableObject, Identifiable, TerminalViewDelegate {
    let id = UUID()
    @Published private(set) var target: LaunchTarget
    let terminal: NativeTerminalView
    @Published var title: String
    @Published var directory: String
    @Published var running = false
    @Published var recording = false
    @Published var status = ""
    @Published var error: String?
    private(set) var columns: Int
    private(set) var rows: Int
    @Published private(set) var gridLabel = ""
    @Published var metalActive = false
    private(set) var process: LocalProcess!
    private let bridge = ProcessBridge()
    private var logger: SessionLog?
    private var sshConnection: SSHConnection?
    private var socketDirectory: URL?
    private var started = false
    private var closed = false
    private var pasting = false
    private var terminalsClient: TerminalsClient?
    weak var workspace: Workspace?
    private var pendingInput = Data()
    private var terminalsStream: TerminalsStream?
    private var displaySize = (cols: 80, rows: 24)
    private var synchronizingScreen = false
    private(set) var connectingTerminals = false

    init(target: LaunchTarget, configuration: Configuration, directory: String? = nil, terminalsClient: TerminalsClient? = nil) {
        self.target = target
        self.terminalsClient = terminalsClient
        title = target.name
        self.directory = directory ?? FileManager.default.homeDirectoryForCurrentUser.path
        columns = configuration.columns; rows = configuration.rows
        gridLabel = "\(configuration.columns) × \(configuration.rows)"
        let options = TerminalOptions(cols: configuration.columns, rows: configuration.rows, cursorStyle: .blinkBar, scrollback: configuration.scrollback)
        terminal = NativeTerminalView(frame: NSRect(x: 0, y: 0, width: 1000, height: 600), options: options, serverHandlesQueries: target.isTerminals)
        super.init()
        terminal.terminalDelegate = self
        terminal.session = self
        bridge.session = self
        bridge.updateSize(cols: columns, rows: rows, pixels: terminal.bounds.size)
        process = LocalProcess(delegate: bridge, dispatchQueue: .main)
        apply(configuration)
        if target.isTerminals { self.directory = "Terminals" }
    }

    func apply(_ configuration: Configuration) {
        terminal.font = NSFont(name: configuration.fontFamily, size: configuration.fontSize) ?? .monospacedSystemFont(ofSize: configuration.fontSize, weight: .regular)
        terminal.nativeForegroundColor = NSColor(hex: configuration.foreground)
        terminal.nativeBackgroundColor = NSColor(hex: configuration.background)
        terminal.backgroundOpacity = configuration.opacity
        terminal.caretColor = NSColor(hex: configuration.foreground)
        terminal.selectedTextBackgroundColor = .init(srgbRed: 0.32, green: 0.38, blue: 0.49, alpha: 0.65)
        terminal.optionAsMetaKey = configuration.optionAsMeta
        let palette = configuration.ansiColors.isEmpty ? TerminalTheme.dark.ansi : configuration.ansiColors
        terminal.installColors(palette.map { hex in
            let value = UInt32(hex.dropFirst(), radix: 16) ?? 0
            return SwiftTerm.Color(red8: UInt16(value >> 16 & 255), green8: UInt16(value >> 8 & 255), blue8: UInt16(value & 255))
        })
        terminal.changeScrollback(configuration.scrollback)
        terminal.minimumContrastRatio = 1.2
        if terminal.window != nil {
            do { try terminal.setUseMetal(configuration.useMetal); metalActive = configuration.useMetal }
            catch { metalActive = false; Diagnostics.log("Metal unavailable: \(error)") }
        }
    }

    func start(configuration: Configuration) {
        guard !closed else { return }
        guard !started else { apply(configuration); return }
        started = true
        apply(configuration)
        if target.isTerminals {
            displaySize = (columns, rows)
            startTerminals()
            return
        }
        let executable: String, arguments: [String]
        do {
            switch target {
            case .shell(let path): executable = path; arguments = ["-l"]
            case .command(_, let command):
                guard !command.contains("\0") else { throw TerminalError.message("コマンドに NUL 文字は使用できません。") }
                executable = configuration.shell; arguments = ["-lc", command]
            case .ssh(let profile):
                try profile.validate()
                // OpenSSH's Unix-domain socket path must remain below 104 bytes on macOS.
                let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("t2-" + String(id.uuidString.prefix(8)))
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                socketDirectory = folder
                let connection = SSHConnection(profile: profile, socket: folder.appendingPathComponent("s").path)
                sshConnection = connection
                executable = "/usr/bin/ssh"; arguments = connection.interactiveArguments
            case .terminals, .persistent: return
            }
            var environment = ProcessInfo.processInfo.environment
            environment["TERM"] = "xterm-256color"
            environment["COLORTERM"] = "truecolor"
            environment["TERM_PROGRAM"] = "Terminal2"
            environment["TERM_PROGRAM_VERSION"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
            if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
            let result = process.startProcessChecked(executable: executable, args: arguments, environment: environment.map { "\($0.key)=\($0.value)" }, currentDirectory: directory)
            switch result {
            case .success: running = true; status = ""
            case .failure(let error): failed(String(describing: error))
            }
            Diagnostics.log("Session \(id) started target=\(target.name) pid=\(process.shellPid)")
        } catch { failed(error.localizedDescription) }
    }

    func receive(_ bytes: Data) {
        guard !closed else { return }
        let start = CFAbsoluteTimeGetCurrent()
        if let logger {
            do { try logger.append(bytes) }
            catch { self.logger = nil; recording = false; self.error = error.localizedDescription }
        }
        terminal.feed(byteArray: Array(bytes)[...])
        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000
        let threshold = Double(ProcessInfo.processInfo.environment["TERMINAL_SLOW_FRAME_MS"] ?? "16") ?? 16
        if elapsed > threshold { Diagnostics.log("parse=\(elapsed)ms bytes=\(bytes.count)", file: "perf.log") }
    }

    func didExit(_ code: Int32?) {
        running = false
        status = code.map { "終了コード \($0)" } ?? "終了しました"
        terminal.programStatusProcessExited()
        logger = nil; recording = false
        Diagnostics.log("Session \(id) exited status=\(code.map(String.init) ?? "signal")")
        cleanupSocket()
    }
    func failed(_ message: String) {
        running = false; error = message; status = "起動できませんでした"
        terminal.feed(text: "\r\n\(message)\r\n")
        Diagnostics.log("Session \(id) failed: \(message)")
        cleanupSocket()
    }
    func close() {
        guard !closed else { return }
        closed = true
        pendingInput.removeAll()
        process.terminate()
        terminalsStream?.disconnect()
        terminalsStream = nil
        logger = nil; recording = false
        cleanupSocket()
    }

    func reconnectTerminals(client: TerminalsClient) {
        guard target.isTerminals, !closed, !running, !connectingTerminals else { return }
        if !started { displaySize = (columns, rows) }
        started = true
        terminalsClient = client
        terminalsStream?.disconnect()
        error = nil
        startTerminals()
    }

    func replaceTerminalsRecord(_ record: TerminalsRecord, origin: String) {
        guard case .terminals(let oldOrigin, let previous) = target,
              origin == oldOrigin, previous.target == record.target, previous != record else { return }
        if previous.id != record.id {
            terminalsStream?.disconnect(); terminalsStream = nil
            running = false; connectingTerminals = false
        }
        target = .terminals(origin: origin, record: record)
        title = record.displayName
    }

    func updatePersistent(_ item: PersistentTerminal) {
        guard case .persistent(let origin, let old) = target, old.id == item.id, old != item else { return }
        target = .persistent(origin: origin, record: item)
        if old.displayName != item.displayName { title = item.displayName }
    }

    var isObserving: Bool { terminalsStream?.observing == true }

    func releaseControl() {
        guard target.persistent != nil, terminalsStream?.observing == false, !closed else { return }
        pendingInput.removeAll()
        startTerminals()
    }

    private func startTerminals(writable: Bool = false) {
        guard let client = terminalsClient, !closed else { return }
        terminalsStream?.disconnect()
        running = false; connectingTerminals = true; status = "Terminals に接続中…"
        do {
            let stream: TerminalsStream
            switch target {
            case .terminals(let origin, let record) where origin == client.profile.origin:
                stream = try client.connect(record.id)
            case .persistent(let origin, let record) where origin == client.profile.origin:
                stream = try client.connect(record, observing: !writable)
            default: throw TerminalError.message("Terminals の接続先が一致しません。")
            }
            terminalsStream = stream
            stream.onEvent = { [weak self, weak stream] event in
                guard let self, !self.closed, self.terminalsStream === stream else { return }
                switch event {
                case .screen(let cols, let rows):
                    self.synchronizingScreen = true
                    self.terminal.resetToInitialState()
                    self.terminal.clearScrollback()
                    self.terminal.resize(cols: cols, rows: rows)
                    self.synchronizingScreen = false
                case .bytes(let bytes): self.receive(bytes)
                case .ready:
                    self.running = true; self.connectingTerminals = false; self.status = ""
                    if stream?.observing == true { self.status = "閲覧中" }
                    stream?.resize(cols: self.displaySize.cols, rows: self.displaySize.rows)
                    if !self.pendingInput.isEmpty {
                        stream?.send(self.pendingInput)
                        self.pendingInput.removeAll()
                    }
                case .closed(let code):
                    self.running = false; self.connectingTerminals = false
                    self.pendingInput.removeAll()
                    if writable { self.startTerminals(); return }
                    switch code {
                    case 4001: self.status = "別のクライアントに操作が移りました"
                    case 1000: self.status = "サーバーの端末は終了しました"
                    default: self.status = "接続が終了しました（\(code)）"
                    }
                case .failed(let message):
                    self.pendingInput.removeAll()
                    self.running = false; self.connectingTerminals = false; self.status = message
                    if writable { self.startTerminals() }
                }
            }
            stream.start()
        } catch { pendingInput.removeAll(); connectingTerminals = false; status = error.localizedDescription }
    }
    private func cleanupSocket() {
        if let folder = socketDirectory { try? FileManager.default.removeItem(at: folder); socketDirectory = nil }
    }
    func toggleLog() {
        if recording { logger = nil; recording = false; return }
        do { logger = try SessionLog(id: id); recording = true }
        catch { self.error = error.localizedDescription }
    }

    @discardableResult
    func performTerminalAction(_ action: ShortcutAction) -> Bool {
        if let sequence = action.terminalSequence {
            guard !terminal.hasMarkedText() else { return false }
            terminal.send(txt: sequence)
            return true
        }
        switch action {
        case .copyOrInterrupt:
            guard !terminal.hasMarkedText() else { return false }
            if terminal.selectionActive { terminal.copy(terminal) }
            else { terminal.send([0x03]) }
        case .historyUp: terminal.pageUp()
        case .historyDown: terminal.pageDown()
        case .historyTop: terminal.scroll(toPosition: 0)
        case .historyBottom: terminal.scroll(toPosition: 1)
        case .clearHistory: terminal.clearScrollback()
        default: return false
        }
        return true
    }

    func pasteClipboard() {
        guard running, !pasting else { return }
        let board = NSPasteboard.general
        if let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty {
            pasteFiles(files); return
        }
        if board.string(forType: .string) == nil, let image = NSImage(pasteboard: board),
           let tiff = image.tiffRepresentation, let representation = NSBitmapImageRep(data: tiff),
           let png = representation.representation(using: .png, properties: [:]) {
            guard !target.isTerminals else { error = "Terminals の API は画像の転送に対応していません。"; return }
            do {
                let folder = AppPaths.support.appendingPathComponent("Pasted Images")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let path = folder.appendingPathComponent("paste-\(UUID().uuidString).png")
                try png.write(to: path, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
                pasteFiles([path], removeAfterUpload: true)
            } catch { self.error = error.localizedDescription }
            return
        }
        if let text = board.string(forType: .string) { terminal.pasteText(text) }
    }

    func pasteFiles(_ files: [URL], removeAfterUpload: Bool = false) {
        guard !pasting, running else { return }
        guard !target.isTerminals else {
            error = "Terminals の API はファイル転送に対応していません。"
            return
        }
        guard let connection = sshConnection else {
            terminal.pasteText(files.map { Shell.quote($0.path) }.joined(separator: " "))
            return
        }
        pasting = true; status = "アップロード中…"
        Task { [weak self] in
            do {
                let paths = try await connection.upload(files)
                guard let self else { return }
                if !self.closed, self.running { self.terminal.pasteText(paths.map(Shell.quote).joined(separator: " ")) }
                if removeAfterUpload { for file in files { try? FileManager.default.removeItem(at: file) } }
                self.status = ""; self.pasting = false
            } catch {
                self?.pasting = false; self?.status = ""; self?.error = error.localizedDescription
            }
        }
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        if target.isTerminals && (!(1...500).contains(newCols) || !(1...250).contains(newRows)) {
            source.resize(cols: min(500, max(1, newCols)), rows: min(250, max(1, newRows)))
            return
        }
        columns = newCols; rows = newRows
        // AppKit can resize the view inside a SwiftUI layout pass.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.columns == newCols, self.rows == newRows else { return }
            let label = "\(newCols) × \(newRows)"
            if self.gridLabel != label { self.gridLabel = label }
        }
        if target.isTerminals {
            if !synchronizingScreen {
                displaySize = (newCols, newRows)
                terminalsStream?.resize(cols: newCols, rows: newRows)
            }
            return
        }
        bridge.updateSize(cols: newCols, rows: newRows, pixels: terminal.convertToBacking(terminal.bounds).size)
        var size = bridge.getWindowSize()
        _ = process?.updateWindowSize(&size)
    }
    func setTerminalTitle(source: TerminalView, title: String) { self.title = title.isEmpty ? target.name : String(title.prefix(512)) }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        if let directory, let url = URL(string: directory), url.isFileURL { self.directory = url.path }
    }
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard !closed else { return }
        if target.persistent != nil, terminalsStream?.observing == true || connectingTerminals {
            guard !data.isEmpty, pendingInput.count + data.count <= 1024 * 1024 else {
                error = "送信する入力が大きすぎます。"; return
            }
            pendingInput.append(contentsOf: data)
            if terminalsStream?.observing == true { startTerminals(writable: true) }
        } else if target.isTerminals { terminalsStream?.send(Data(data)) }
        else { process.send(data: data) }
    }
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func clipboardCopy(source: TerminalView, content: Data) {
        guard content.count <= 4 * 1024 * 1024, let text = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
    }
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link), ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return }
        NSWorkspace.shared.open(url)
    }
}

@MainActor
final class NativeTerminalView: TerminalView {
    weak var session: TerminalSession?
    nonisolated let serverHandlesQueries: Bool
    private var pendingMousePress: NSEvent?
    private var forwardingPointerInput = false
    init(frame: NSRect, options: TerminalOptions, serverHandlesQueries: Bool = false) {
        self.serverHandlesQueries = serverHandlesQueries
        super.init(frame: frame, options: options)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    nonisolated override func send(source: Terminal, data: ArraySlice<UInt8>) {
        // SwiftTerm shares this callback between parser replies and native pointer input.
        let userPointerInput = Thread.isMainThread && MainActor.assumeIsolated { forwardingPointerInput }
        if !serverHandlesQueries || userPointerInput { super.send(source: source, data: data) }
    }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
    override func accessibilityLabel() -> String? { "ターミナル" }
    override func accessibilityValue() -> Any? {
        let rows = terminalInputStateSnapshot()?.dimensions.rows ?? 24
        return visibleRowsText(0..<rows).joined(separator: "\n")
    }
    override func accessibilitySelectedText() -> String? { getSelection() }
    override func paste(_ sender: Any) { session?.pasteClipboard() }
    override func rightMouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.shift) { session?.pasteClipboard() }
        else { session?.workspace?.toggleSessionSidebar() }
    }
    override func rightMouseUp(with event: NSEvent) {}
    override func rightMouseDragged(with event: NSEvent) {}
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pendingMousePress = nil
        if allowMouseReporting, currentMouseMode != .off, event.clickCount == 1,
           event.modifierFlags.intersection([.shift, .command]).isEmpty {
            // Wait for the gesture to distinguish a TUI click from local text selection.
            pendingMousePress = event
        } else {
            withLocalSelection { super.mouseDown(with: event) }
        }
    }
    override func mouseDragged(with event: NSEvent) {
        if let press = pendingMousePress {
            guard moved(from: press, to: event) else { return }
            pendingMousePress = nil
            withLocalSelection { super.mouseDown(with: press) }
        }
        withLocalSelection { super.mouseDragged(with: event) }
    }
    override func mouseUp(with event: NSEvent) {
        if let press = pendingMousePress {
            pendingMousePress = nil
            if moved(from: press, to: event) {
                withLocalSelection { super.mouseDown(with: press); super.mouseUp(with: event) }
            } else {
                withPointerInput { super.mouseDown(with: press); super.mouseUp(with: event) }
            }
        } else {
            withLocalSelection { super.mouseUp(with: event) }
        }
    }
    private func moved(from press: NSEvent, to release: NSEvent) -> Bool {
        hypot(press.locationInWindow.x - release.locationInWindow.x, press.locationInWindow.y - release.locationInWindow.y) >= 3
    }
    private func withLocalSelection(_ action: () -> Void) {
        let previous = allowMouseReporting
        allowMouseReporting = false
        defer { allowMouseReporting = previous }
        action()
    }
    private func withPointerInput(_ action: () -> Void) {
        let previous = forwardingPointerInput
        forwardingPointerInput = true
        defer { forwardingPointerInput = previous }
        action()
    }
    func forwardScrollWheel(with event: NSEvent) {
        withPointerInput { super.scrollWheel(with: event) }
    }
    func forwardMouseMoved(with event: NSEvent) {
        if session?.isObserving == true { super.mouseMoved(with: event) }
        else { withPointerInput { super.mouseMoved(with: event) } }
    }
    override func otherMouseDown(with event: NSEvent) { withPointerInput { super.otherMouseDown(with: event) } }
    override func otherMouseDragged(with event: NSEvent) { withPointerInput { super.otherMouseDragged(with: event) } }
    override func otherMouseUp(with event: NSEvent) { withPointerInput { super.otherMouseUp(with: event) } }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let files = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] else { return false }
        session?.pasteFiles(files); return true
    }
}

extension NSColor {
    var isLight: Bool {
        guard let color = usingColorSpace(.sRGB) else { return false }
        return color.redComponent * 0.2126 + color.greenComponent * 0.7152 + color.blueComponent * 0.0722 > 0.5
    }
    convenience init(hex: String) {
        let value = UInt32(hex.dropFirst(), radix: 16) ?? 0xE2E4E9
        self.init(srgbRed: CGFloat((value >> 16) & 255) / 255, green: CGFloat((value >> 8) & 255) / 255, blue: CGFloat(value & 255) / 255, alpha: 1)
    }
    var hex: String {
        let color = usingColorSpace(.sRGB) ?? self
        return String(format: "#%02X%02X%02X", Int((color.redComponent * 255).rounded()), Int((color.greenComponent * 255).rounded()), Int((color.blueComponent * 255).rounded()))
    }
}
