import AppKit
import Network
import TerminalCore

@MainActor
final class TerminalsBrowserLogin {
    private let listener: NWListener
    private var started: CheckedContinuation<String, Error>?
    private var callback: CheckedContinuation<String, Error>?
    private var flow: TerminalsOAuthFlow?
    private var timeout: Task<Void, Never>?
    private var connections: [UUID: NWConnection] = [:]
    private var buffers: [UUID: Data] = [:]

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch state {
                case .ready:
                    guard let port = self.listener.port else { self.cancel(); return }
                    self.started?.resume(returning: "http://127.0.0.1:\(port.rawValue)/oauth/callback")
                    self.started = nil
                case .failed:
                    self.cancel()
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { self?.accept(connection) }
        }
    }

    func start() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            started = continuation
            listener.start(queue: .main)
        }
    }

    func authorize(_ flow: TerminalsOAuthFlow, openBrowser: (URL) -> Bool = { NSWorkspace.shared.open($0) }) async throws -> String {
        self.flow = flow
        return try await withCheckedThrowingContinuation { continuation in
            callback = continuation
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(300)) }
                catch { return }
                self?.cancel()
            }
            if !openBrowser(flow.authorizationURL) { cancel() }
        }
    }

    private func accept(_ connection: NWConnection) {
        guard connections.count < 8 else { connection.cancel(); return }
        let id = UUID()
        connections[id] = connection
        buffers[id] = Data()
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                if case .failed = state { self?.remove(id) }
                if case .cancelled = state { self?.remove(id) }
            }
        }
        connection.start(queue: .main)
        receive(id)
    }

    private func receive(_ id: UUID) {
        guard let connection = connections[id] else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, self.connections[id] != nil else { return }
                if let data { self.buffers[id]?.append(data) }
                guard let bytes = self.buffers[id], bytes.count <= 16 * 1024 else { self.respond(id, success: false); return }
                if bytes.range(of: Data("\r\n\r\n".utf8)) != nil {
                    self.handle(id, data: bytes)
                } else if complete || error != nil { self.remove(id) }
                else { self.receive(id) }
            }
        }
    }

    private func handle(_ id: UUID, data: Data) {
        guard let flow, let text = String(data: data, encoding: .utf8),
              let line = text.components(separatedBy: "\r\n").first else { respond(id, success: false); return }
        let parts = line.split(separator: " ")
        guard parts.count == 3, parts[0] == "GET", parts[1].hasPrefix("/oauth/callback?"),
              let callbackURL = URL(string: String(parts[1]), relativeTo: URL(string: flow.redirectURI))?.absoluteURL else {
            respond(id, success: false); return
        }
        do {
            let code = try flow.code(from: callbackURL)
            respond(id, success: true)
            callback?.resume(returning: code)
            callback = nil
            timeout?.cancel(); listener.cancel()
        } catch TerminalsOAuthError.denied {
            respond(id, success: false)
            callback?.resume(throwing: TerminalsOAuthError.denied)
            callback = nil
            timeout?.cancel(); listener.cancel()
        } catch { respond(id, success: false) }
    }

    private func respond(_ id: UUID, success: Bool) {
        guard let connection = connections[id] else { return }
        let message = success ? "認証を受け取りました。このウインドウを閉じてアプリに戻ってください。" : "認証を確認できませんでした。アプリからやり直してください。"
        let body = Data("<!doctype html><html lang=\"ja\"><meta charset=\"utf-8\"><title>Terminal2</title><p>\(message)</p></html>".utf8)
        let header = "HTTP/1.1 \(success ? "200 OK" : "400 Bad Request")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nContent-Security-Policy: default-src 'none'\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { [weak self] _ in
            MainActor.assumeIsolated { self?.remove(id) }
        })
    }

    private func remove(_ id: UUID) {
        connections.removeValue(forKey: id)?.cancel()
        buffers.removeValue(forKey: id)
    }

    func cancel() {
        timeout?.cancel()
        listener.cancel()
        started?.resume(throwing: CancellationError()); started = nil
        callback?.resume(throwing: CancellationError()); callback = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll(); buffers.removeAll()
    }
    deinit { listener.cancel() }
}
