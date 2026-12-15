import Foundation

public struct TerminalsProfile: Codable, Equatable, Sendable {
    public var origin: String
    public var token: String
    public var expiresAt: String?
    public private(set) var workspaceCookie: String?

    enum CodingKeys: String, CodingKey {
        case origin, token
        case expiresAt = "expires_at"
        case workspaceCookie = "workspace_cookie"
    }

    public init(origin: String, token: String, expiresAt: String? = nil) {
        self.origin = origin; self.token = token; self.expiresAt = expiresAt
    }

    public func validated() throws -> Self {
        guard var url = URLComponents(string: origin), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/",
              url.port == nil || (1...65535).contains(url.port!),
              url.scheme == "https" || (url.scheme == "http" && ["127.0.0.1", "[::1]", "::1", "localhost"].contains(host)) else {
            throw TerminalError.message("Terminals の接続先には HTTPS オリジンを指定してください。HTTP はループバックのみ利用できます。")
        }
        guard token.utf8.count <= 32 * 1024,
              token.utf8.allSatisfy({ (33...126).contains($0) }),
              !token.isEmpty || url.scheme == "http" else {
            throw TerminalError.message("Terminals の認証トークンが不正です。")
        }
        if let expiresAt {
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let fractional = parser.date(from: expiresAt)
            parser.formatOptions = [.withInternetDateTime]
            guard let expiry = fractional ?? parser.date(from: expiresAt), expiry > Date() else {
                throw TerminalError.message("Terminals の認証期限が切れています。再ログインしてください。")
            }
        }
        if let workspaceCookie, !Self.validCookie(workspaceCookie) {
            throw TerminalError.message("Terminals の Workspace Cookie が不正です。")
        }
        url.scheme = url.scheme?.lowercased(); url.host = host.lowercased(); url.path = ""
        var result = self
        result.origin = try url.url.unwrap("Terminals の接続先が不正です。").absoluteString
        return result
    }

    public func replacing(_ previous: Self?) throws -> Self {
        var result = try validated()
        if let previous, try previous.canonicalOrigin() == result.origin {
            result.workspaceCookie = previous.workspaceCookie
        }
        return result
    }

    private func canonicalOrigin() throws -> String {
        // Expired credentials may still own the workspace that a renewed token should retain.
        var previous = self; previous.expiresAt = nil
        return try previous.validated().origin
    }

    public mutating func acceptCookie(_ header: String) throws {
        let pair = header.split(separator: ";", maxSplits: 1).first?.split(separator: "=", maxSplits: 1)
        guard let pair, pair.count == 2, pair[0] == "__Host-terminals-workspace" else { return }
        let value = String(pair[1])
        guard Self.validCookie(value) else { throw TerminalError.message("Terminals の Workspace Cookie が不正です。") }
        workspaceCookie = value
    }

    private static func validCookie(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    public func request(path: String, method: String = "GET", webSocket: Bool = false) throws -> URLRequest {
        let profile = try validated()
        guard path.hasPrefix("/api/v1/") || path.hasPrefix("/api/v2/"), !path.contains("?"), !path.contains("#"), !path.contains(".."), !path.contains("\\") else {
            throw TerminalError.message("Terminals の API パスが不正です。")
        }
        var components = URLComponents(string: profile.origin)!
        components.path = path
        if webSocket { components.scheme = components.scheme == "https" ? "wss" : "ws" }
        var request = URLRequest(url: try components.url.unwrap("Terminals の API URL が不正です。"))
        request.httpMethod = method
        request.timeoutInterval = 20
        request.setValue(profile.origin, forHTTPHeaderField: "Origin")
        if !profile.token.isEmpty { request.setValue(profile.token, forHTTPHeaderField: "X-Domino-SSO-Token") }
        if path.hasPrefix("/api/v1/"), let cookie = profile.workspaceCookie { request.setValue("__Host-terminals-workspace=" + cookie, forHTTPHeaderField: "Cookie") }
        return request
    }
}

private extension Optional {
    func unwrap(_ message: String) throws -> Wrapped {
        guard let value = self else { throw TerminalError.message(message) }
        return value
    }
}

public struct TerminalsMachine: Decodable, Equatable, Sendable {
    public let id: String
    public let label: String
}

public struct TerminalsTmuxSession: Decodable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let prefix: String?
    public let prefix2: String?
}

public struct TerminalsHost: Decodable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let online: Bool
    public let sessions: [TerminalsTmuxSession]
    public let machine: TerminalsMachine?
    public let canOpenShell: Bool

    enum CodingKeys: String, CodingKey { case id, label, online, sessions, machine; case canOpenShell = "can_open_shell" }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        label = try values.decode(String.self, forKey: .label)
        online = try values.decode(Bool.self, forKey: .online)
        sessions = try values.decode([TerminalsTmuxSession].self, forKey: .sessions)
        machine = try values.decodeIfPresent(TerminalsMachine.self, forKey: .machine)
        canOpenShell = try values.decodeIfPresent(Bool.self, forKey: .canOpenShell) ?? false
    }
}

public struct TerminalsSSHProfile: Decodable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let machine: TerminalsMachine?
}

public enum TerminalsTarget: Equatable, Sendable {
    case local(host: String)
    case ssh(profile: String)
    case tmux(host: String, session: String)

    public func body(cols: Int, rows: Int) throws -> Data {
        guard (1...500).contains(cols), (1...250).contains(rows) else { throw TerminalError.message("Terminals の端末サイズが範囲外です。") }
        var json: [String: Any] = ["cols": cols, "rows": rows]
        switch self {
        case .local(let host): json["kind"] = "local"; json["host"] = host
        case .ssh(let profile): json["kind"] = "ssh"; json["profile"] = profile
        case .tmux(let host, let session): json["kind"] = "tmux"; json["host"] = host; json["session"] = session
        }
        return try JSONSerialization.data(withJSONObject: json)
    }
}

public struct TerminalsRecord: Decodable, Equatable, Identifiable, Sendable {
    public let id: UInt64
    public let target: TerminalsTarget
    public let label: String
    public let sessionInfo: TerminalsTmuxSession?
    public let ended: Bool
    public var displayName: String {
        if let sessionInfo { return label + " · " + sessionInfo.name }
        if case .local = target { return label + " · #" + String(id) }
        return label
    }

    enum CodingKeys: String, CodingKey { case id, kind, host, profile, session, label, ended; case sessionInfo = "session_info" }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UInt64.self, forKey: .id)
        guard id > 0 else { throw TerminalError.message("Terminals の端末 ID が不正です。") }
        label = try values.decode(String.self, forKey: .label)
        ended = try values.decode(Bool.self, forKey: .ended)
        sessionInfo = try values.decodeIfPresent(TerminalsTmuxSession.self, forKey: .sessionInfo)
        switch try values.decode(String.self, forKey: .kind) {
        case "local": target = .local(host: try values.decode(String.self, forKey: .host))
        case "ssh": target = .ssh(profile: try values.decode(String.self, forKey: .profile))
        case "tmux": target = .tmux(host: try values.decode(String.self, forKey: .host), session: try values.decode(String.self, forKey: .session))
        default: throw TerminalError.message("未対応の Terminals 端末です。")
        }
    }
}

// Reject redirects before Foundation can forward custom authorization headers or cookies.
final class TerminalsRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
public final class TerminalsClient {
    public private(set) var profile: TerminalsProfile
    private let session: URLSession
    private let save: (TerminalsProfile) throws -> Void

    public init(profile: TerminalsProfile, save: @escaping (TerminalsProfile) throws -> Void = { _ in }) throws {
        self.profile = try profile.validated()
        self.save = save
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration, delegate: TerminalsRedirectPolicy(), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }

    public func terminals() async throws -> [TerminalsRecord] { try await get("/api/v1/terminals") }
    public func hosts() async throws -> [TerminalsHost] { try await get("/api/v1/hosts") }
    public func sshProfiles() async throws -> [TerminalsSSHProfile] { try await get("/api/v1/ssh/profiles") }
    private func get<T: Decodable>(_ path: String) async throws -> T {
        try JSONDecoder().decode(T.self, from: await perform(profile.request(path: path)))
    }
    public func open(_ target: TerminalsTarget, cols: Int, rows: Int) async throws -> TerminalsRecord {
        var request = try profile.request(path: "/api/v1/terminals", method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try target.body(cols: cols, rows: rows)
        return try JSONDecoder().decode(TerminalsRecord.self, from: await perform(request))
    }
    public func delete(_ id: UInt64) async throws {
        _ = try await perform(profile.request(path: "/api/v1/terminals/\(id)", method: "DELETE"))
    }
    private func perform(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw TerminalError.message("Terminals から応答がありません。") }
        guard (200...299).contains(response.statusCode) else {
            let message: String
            switch response.statusCode {
            case 401: message = "認証できません。再ログインしてください。"
            case 403: message = "アクセス権または Workspace Cookie を確認してください。"
            case 404: message = "接続先が見つかりません。一覧を更新してください。"
            case 429: message = "サーバーの端末数が上限に達しています。"
            case 300...399: message = "接続先がリダイレクトされました。API オリジンを確認してください。"
            default: message = "サーバーへのリクエストに失敗しました。"
            }
            throw TerminalError.message("Terminals HTTP \(response.statusCode): " + message)
        }
        if request.url?.path.hasPrefix("/api/v1/") == true, let cookie = response.value(forHTTPHeaderField: "Set-Cookie") {
            var updated = profile
            try updated.acceptCookie(cookie)
            if updated != profile { try save(updated); profile = updated }
        }
        guard data.count <= 8 * 1024 * 1024 else { throw TerminalError.message("Terminals の応答が大きすぎます。") }
        return data
    }
    public func persistentSessions() async throws -> [PersistentTerminal] {
        let records: [PersistentTerminal] = try await get("/api/v2/terminals")
        let active = records.filter { !["closing", "exited"].contains($0.status) }
        let layout: PersistentLayout? = try? await get("/api/v2/layout")
        return layout?.ordered(active) ?? active
    }

    public func connect(_ record: PersistentTerminal, observing: Bool) throws -> TerminalsStream {
        var request = try profile.request(path: "/api/v2/terminals/\(record.id)/connect", webSocket: true)
        if observing { request.url = request.url?.appending(queryItems: [URLQueryItem(name: "observe", value: "true")]) }
        return TerminalsStream(socket: session.webSocketTask(with: request), observing: observing)
    }

    public func connect(_ id: UInt64) throws -> TerminalsStream {
        let request = try profile.request(path: "/api/v1/terminals/\(id)/connect", webSocket: true)
        return TerminalsStream(socket: session.webSocketTask(with: request))
    }
}

@MainActor
public final class TerminalsStream {
    public enum Event {
        case screen(cols: Int, rows: Int)
        case bytes(Data)
        case ready
        case closed(code: Int)
        case failed(String)
    }
    public var onEvent: ((Event) -> Void)?
    public private(set) var ready = false
    private let socket: URLSessionWebSocketTask
    private var receiveTask: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?
    private var queue: [URLSessionWebSocketTask.Message] = []
    private var queuedBytes = 0
    private var closed = false

    public let observing: Bool
    init(socket: URLSessionWebSocketTask, observing: Bool = false) { self.observing = observing; self.socket = socket; socket.maximumMessageSize = 64 * 1024 }

    public func start() {
        guard receiveTask == nil, !closed else { return }
        socket.resume()
        receiveTask = Task { [weak self, socket] in
            do {
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    guard let self, !self.closed else { return }
                    try self.receive(message)
                }
            } catch {
                guard let self, !self.closed else { return }
                let code = socket.closeCode.rawValue
                self.finish(code == 0 ? .failed("Terminals との接続が切れました。再接続してください。") : .closed(code: code))
            }
        }
    }

    private func receive(_ message: URLSessionWebSocketTask.Message) throws {
        switch message {
        case .data(let bytes): onEvent?(.bytes(bytes))
        case .string(let text):
            struct Control: Decodable { let type: String; let cols: Int?; let rows: Int? }
            let control = try JSONDecoder().decode(Control.self, from: Data(text.utf8))
            switch control.type {
            case "ready": ready = true; onEvent?(.ready)
            case "screen":
                guard let cols = control.cols, let rows = control.rows, (1...500).contains(cols), (1...250).contains(rows) else {
                    throw TerminalError.message("Terminals の画面サイズが不正です。")
                }
                onEvent?(.screen(cols: cols, rows: rows))
            default: throw TerminalError.message("Terminals の制御メッセージが不正です。")
            }
        @unknown default: throw TerminalError.message("Terminals のメッセージが不正です。")
        }
    }

    public func send(_ bytes: Data) {
        guard ready, !closed, !observing else { return }
        for offset in stride(from: 0, to: bytes.count, by: 64 * 1024) {
            enqueue(.data(bytes.subdata(in: offset..<min(bytes.count, offset + 64 * 1024))))
        }
    }
    public func resize(cols: Int, rows: Int) {
        guard ready, !closed, !observing else { return }
        let cols = min(500, max(1, cols)), rows = min(250, max(1, rows))
        enqueue(.string("{\"type\":\"resize\",\"cols\":\(cols),\"rows\":\(rows)}"))
    }
    private func enqueue(_ message: URLSessionWebSocketTask.Message) {
        guard !closed else { return }
        let count: Int
        switch message { case .data(let data): count = data.count; case .string(let text): count = text.utf8.count; @unknown default: return }
        guard queuedBytes + count <= 1024 * 1024 else { finish(.failed("Terminals への送信が追いつきません。再接続してください。")); return }
        queue.append(message); queuedBytes += count
        guard sendTask == nil else { return }
        sendTask = Task { [weak self] in
            while let self, !self.closed, !self.queue.isEmpty {
                let next = self.queue.removeFirst()
                switch next { case .data(let data): self.queuedBytes -= data.count; case .string(let text): self.queuedBytes -= text.utf8.count; @unknown default: break }
                do { try await self.socket.send(next) }
                catch { self.finish(.failed("Terminals へ送信できませんでした。再接続してください。")); return }
            }
            self?.sendTask = nil
        }
    }
    private func finish(_ event: Event) { disconnect(); onEvent?(event) }
    public func disconnect() {
        guard !closed else { return }
        closed = true; ready = false
        receiveTask?.cancel(); sendTask?.cancel()
        socket.cancel(with: .normalClosure, reason: nil)
        queue.removeAll(); queuedBytes = 0
    }
    deinit { socket.cancel(with: .normalClosure, reason: nil) }
}
