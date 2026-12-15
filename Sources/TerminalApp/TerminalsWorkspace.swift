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
    @Published private(set) var connectingAll = false
    @Published var error: String?
    private(set) var client: TerminalsClient?
    private var generation = UUID()
    private var browserLogin: TerminalsBrowserLogin?
    private var loginGeneration = UUID()
    private var refreshTask: Task<Bool, Never>?

    init(client: TerminalsClient? = nil) { self.client = client }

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
        guard !signingIn, !opening, !connectingAll else { return nil }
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
        refreshTask?.cancel(); refreshTask = nil
        client = next
        records = []; hosts = []; sshProfiles = []
        refreshing = false; opening = false; error = nil
    }

    @discardableResult
    func refresh() async -> Bool {
        if let refreshTask { return await refreshTask.value }
        guard let client, !connectingAll else { return false }
        let current = generation
        refreshing = true
        let task = Task { [weak self] in
            do {
                let records = try await client.terminals()
                let hosts = try await client.hosts()
                let profiles = try await client.sshProfiles()
                guard let self, current == self.generation else { return false }
                self.records = records; self.hosts = hosts; self.sshProfiles = profiles
                self.error = nil
                return true
            } catch {
                if let self, current == self.generation { self.error = error.localizedDescription }
                return false
            }
        }
        refreshTask = task
        let success = await task.value
        if current == generation { refreshTask = nil; refreshing = false }
        return success
    }

    func open(_ target: TerminalsTarget, configuration: Configuration) async -> TerminalsRecord? {
        guard let client, !opening, !connectingAll else { return nil }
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
        guard let client, client.profile.origin == origin, !opening, !connectingAll else { return false }
        let current = generation
        opening = true
        defer { if current == generation { opening = false } }
        do {
            try await client.delete(record.id)
            await refresh()
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    struct BatchResult {
        let client: TerminalsClient
        let records: [TerminalsRecord]
        let failures: [String]
    }

    func openAll(configuration: Configuration) async throws -> BatchResult {
        guard let client, !connectingAll, !opening, !signingIn else {
            throw TerminalError.message("Workspace の処理が完了してから接続してください。")
        }
        let current = generation
        connectingAll = true; error = nil
        defer { if current == generation { connectingAll = false } }
        // Finish the first cookie-establishing request before issuing another one.
        if let refreshTask { _ = await refreshTask.value }
        var records = try await client.terminals()
        let hosts = try await client.hosts()
        let profiles = try await client.sshProfiles()
        guard current == generation, !Task.isCancelled else { throw CancellationError() }
        self.records = records; self.hosts = hosts; self.sshProfiles = profiles
        let missing = TerminalsWorkspacePlan.missingTargets(records: records, hosts: hosts, profiles: profiles)
        var failed: [(TerminalsTarget, String)] = []
        for destination in missing {
            do {
                let record = try await client.open(destination.target, cols: min(configuration.columns, 500), rows: min(configuration.rows, 250))
                guard current == generation, !Task.isCancelled else { throw CancellationError() }
                records.removeAll { $0.id == record.id }
                records.append(record)
                self.records = records
            } catch {
                guard current == generation, !Task.isCancelled, !(error is CancellationError) else { throw CancellationError() }
                failed.append((destination.target, destination.label + " — " + error.localizedDescription))
            }
        }
        var failures: [String] = []
        // Recover a successful POST with a lost response without creating another shell.
        do { records = try await client.terminals() }
        catch { failures.append("端末一覧の再確認 — " + error.localizedDescription) }
        guard current == generation, !Task.isCancelled else { throw CancellationError() }
        self.records = records
        let active = records.filter { !$0.ended }
        failures += failed.filter { item in !active.contains { $0.target == item.0 } }.map(\.1)
        return BatchResult(client: client, records: active, failures: failures)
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
        beginWorkspaceSync()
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
        let attached = attachTerminals([record], client: client, preserveSelection: false)
        attached.forEach { $0.reconnectTerminals(client: client) }
        windowController?.window?.makeKeyAndOrderFront(nil)
    }

    @discardableResult
    func attachTerminals(_ records: [TerminalsRecord], client: TerminalsClient, preserveSelection: Bool = true) -> [TerminalSession] {
        let origin = client.profile.origin
        var attached: [TerminalSession] = []
        for record in records {
            var existing = sessions.first {
                guard case .terminals(let savedOrigin, let saved) = $0.target else { return false }
                return savedOrigin == origin && saved.id == record.id && saved.target == record.target
            }
            if existing == nil, record.target.reusesWorkspaceTab {
                existing = sessions.first {
                    guard case .terminals(let savedOrigin, let saved) = $0.target else { return false }
                    return savedOrigin == origin && saved.target == record.target
                }
            }
            let session: TerminalSession
            if let existing {
                existing.replaceTerminalsRecord(record, origin: origin)
                session = existing
            } else {
                session = TerminalSession(target: .terminals(origin: origin, record: record), configuration: configuration, terminalsClient: client)
                sessions.append(session)
            }
            session.workspace = self
            if !attached.contains(where: { $0 === session }) { attached.append(session) }
        }
        if let first = attached.first, !preserveSelection || selected == nil { selectedID = first.id }
        focusSelected()
        return attached
    }

    func connectTerminalsWorkspace() async {
        hiddenIDs.removeAll()
        await syncPersistent()
        await connectLegacyWorkspace()
    }

    func connectLegacyWorkspace() async {
        guard terminals.client != nil, !terminals.connectingAll else { return }
        do {
            let result = try await terminals.openAll(configuration: configuration)
            let attached = attachTerminals(result.records, client: result.client)
            attached.forEach { $0.reconnectTerminals(client: result.client) }
            if !result.failures.isEmpty { error = "一部の端末を開けませんでした。\n" + result.failures.joined(separator: "\n") }
        } catch is CancellationError {
        } catch { self.error = error.localizedDescription }
    }

    func deleteTerminals(_ record: TerminalsRecord, origin: String) async {
        guard await terminals.delete(record, origin: origin) else { return }
        for session in sessions where session.target.id == LaunchTarget.terminals(origin: origin, record: record).id { close(session) }
    }
}
