import AppKit
import Combine
import Security
import TerminalCore

// Tokens and workspace cookies share a Keychain item, separate from runtime configuration.
enum TerminalsKeychain {
    private static let service = "dev.fuba.Terminal2.terminals"
    private static func query(_ origin: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: origin]
    }
    static func load(_ origin: String) throws -> TerminalsProfile? {
        var query = query(origin)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw failure(status) }
        // Decode expired profiles too, so renewal can preserve their Workspace Cookie.
        return try JSONDecoder().decode(TerminalsProfile.self, from: data)
    }
    static func save(_ profile: TerminalsProfile) throws {
        let query = query(profile.origin)
        let attributes = [kSecValueData as String: try JSONEncoder().encode(profile)]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query.merging(attributes) { _, new in new }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw failure(added) }
        } else if status != errSecSuccess { throw failure(status) }
    }
    private static func failure(_ status: OSStatus) -> TerminalError {
        .message("Terminals の認証情報を Keychain で読み書きできませんでした（\(status)）。")
    }
}

@MainActor
final class TerminalsWorkspace: ObservableObject {
    @Published private(set) var records: [TerminalsRecord] = []
    @Published private(set) var hosts: [TerminalsHost] = []
    @Published private(set) var sshProfiles: [TerminalsSSHProfile] = []
    @Published private(set) var refreshing = false
    @Published private(set) var opening = false
    @Published private(set) var signingIn = false
    @Published var error: String?
    private(set) var client: TerminalsClient?
    private var generation = UUID()
    private var browserLogin: TerminalsBrowserLogin?
    private var loginGeneration = UUID()

    func restore(origin: String?) {
        guard let origin else { return }
        do {
            guard let profile = try TerminalsKeychain.load(origin) else {
                throw TerminalError.message("Terminals にログインしてください。")
            }
            try configure(profile)
            Task { await refresh() }
        } catch { self.error = error.localizedDescription }
    }

    func signIn(issuer: String) async -> String? {
        guard !signingIn else { return nil }
        let current = UUID()
        loginGeneration = current
        signingIn = true; error = nil
        defer {
            if loginGeneration == current {
                browserLogin?.cancel(); browserLogin = nil; signingIn = false
            }
        }
        do {
            let oauth = TerminalsOAuthClient()
            let metadata = try await oauth.discover(issuer)
            guard loginGeneration == current else { return nil }
            let browser = try TerminalsBrowserLogin()
            browserLogin = browser
            let redirectURI = try await browser.start()
            let flow = try TerminalsOAuthFlow(metadata: metadata, redirectURI: redirectURI)
            let code = try await browser.authorize(flow)
            let issued = try await oauth.exchange(flow, code: code)
            guard loginGeneration == current else { return nil }
            let previous = try TerminalsKeychain.load(issued.origin)
            let profile = try issued.replacing(previous)
            try TerminalsKeychain.save(profile)
            try configure(profile)
            Task { await refresh() }
            return profile.origin
        } catch is CancellationError {
            return nil
        } catch {
            if loginGeneration == current { self.error = error.localizedDescription }
            return nil
        }
    }

    func cancelSignIn() {
        loginGeneration = UUID()
        browserLogin?.cancel(); browserLogin = nil
        signingIn = false
    }

    private func configure(_ profile: TerminalsProfile) throws {
        let next = try TerminalsClient(profile: profile, save: { [weak self] updated in
            guard self?.client?.profile.token == updated.token else { return }
            try TerminalsKeychain.save(updated)
        })
        generation = UUID()
        client = next
        records = []; hosts = []; sshProfiles = []
        refreshing = false; opening = false; error = nil
    }

    @discardableResult
    func refresh() async -> Bool {
        guard let client, !refreshing else { return false }
        let current = generation
        refreshing = true
        defer { if current == generation { refreshing = false } }
        do {
            // The first list response establishes the cookie before other requests.
            let records = try await client.terminals()
            let hosts = try await client.hosts()
            let profiles = try await client.sshProfiles()
            guard current == generation else { return false }
            self.records = records; self.hosts = hosts; self.sshProfiles = profiles
            error = nil
            return true
        } catch {
            if current == generation { self.error = error.localizedDescription }
            return false
        }
    }

    func open(_ target: TerminalsTarget, configuration: Configuration) async -> TerminalsRecord? {
        guard let client, !opening else { return nil }
        let current = generation
        opening = true
        defer { if current == generation { opening = false } }
        do {
            let record = try await client.open(target, cols: min(configuration.columns, 500), rows: min(configuration.rows, 250))
            guard current == generation else { return nil }
            await refresh()
            return record
        } catch {
            // A local shell POST may have succeeded even if its response was lost.
            await refresh()
            if current == generation { self.error = error.localizedDescription }
            return nil
        }
    }

    func delete(_ record: TerminalsRecord, origin: String) async -> Bool {
        guard let client, client.profile.origin == origin else { return false }
        do {
            try await client.delete(record.id)
            await refresh()
            return true
        } catch { self.error = error.localizedDescription; return false }
    }
}

extension Workspace {
    func signInTerminals(issuer: String) async -> Bool {
        guard let origin = await terminals.signIn(issuer: issuer) else { return false }
        var config = configuration
        config.terminalsOrigin = origin
        config.terminalsIssuer = try? TerminalsOAuthMetadata.origin(issuer)
        configuration = config
        showTerminalsWorkspace()
        return true
    }

    func showTerminalsWorkspace() {
        connectionQuery = ""
        windowController?.showWindow(nil)
        if !sidebarVisible { sidebarVisible = true }
        Task { await terminals.refresh() }
    }

    func openTerminals(_ record: TerminalsRecord) {
        guard let client = terminals.client else { return }
        let target = LaunchTarget.terminals(origin: client.profile.origin, record: record)
        if let session = sessions.first(where: { $0.target.id == target.id }) {
            select(session.id)
            if !session.running { session.reconnectTerminals(client: client) }
            return
        }
        let session = TerminalSession(target: target, configuration: configuration, terminalsClient: client)
        sessions.append(session); selectedID = session.id
        windowController?.window?.makeKeyAndOrderFront(nil)
        focusSelected()
    }

    func deleteTerminals(_ record: TerminalsRecord, origin: String) async {
        guard await terminals.delete(record, origin: origin) else { return }
        for session in sessions where session.target.id == LaunchTarget.terminals(origin: origin, record: record).id { close(session) }
    }
}
