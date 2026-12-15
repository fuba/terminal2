import AppKit
import Combine
import TerminalCore

@MainActor
final class Workspace: ObservableObject {
    @Published var sessions: [TerminalSession] = []
    @Published var selectedID: UUID? {
        willSet { if newValue != selectedID { selected?.releaseControl() } }
    }
    var syncRevision = UUID()
    var persistentTask: Task<Void, Never>?
    @Published var detachedPersistent: [PersistentTerminal] = []
    @Published var persistentError: String?
    var hiddenIDs = Set<String>()
    @Published var configuration = Configuration() {
        didSet { configurationChanged() }
    }
    @Published var sshProfiles: [SSHProfile] = []
    @Published var peers: [TailscalePeer] = []
    @Published var discoveryError: String?
    @Published var sidebarVisible = false {
        didSet { windowController?.setSidebarVisible(sidebarVisible) }
    }
    @Published var showingConnect = false
    @Published var showingBookmark = false
    @Published var showingPicker = false
    @Published var showingTerminalsLogin = false
    @Published var connectionQuery = ""
    @Published var showingSearch = false
    @Published var error: String?
    let availableShells = Shell.available()
    var shells: [String] { configuration.localShells.filter { FileManager.default.isExecutableFile(atPath: $0) } }
    var searchHandler: ((Bool) -> Void)?
    weak var windowController: TerminalWindowController?
    var onConfigurationChanged: (() -> Void)?
    let terminals = TerminalsWorkspace()
    private var configurationData: Data?
    private var watchTimer: Timer?
    private var applyingExternal = false
    private var refreshing = false
    let configurationURL: URL

    var selected: TerminalSession? { sessions.first { $0.id == selectedID } }
    var targets: [LaunchTarget] {
        shells.map(LaunchTarget.shell) + configuration.bookmarks.compactMap { bookmark in
            if let command = bookmark.command { return .command(bookmark.name, command) }
            if let name = bookmark.ssh, let profile = sshProfiles.first(where: { $0.name == name }) { return .ssh(profile) }
            return nil
        } + sshProfiles.map(LaunchTarget.ssh) + peers.map { .ssh(SSHProfile(name: $0.name, host: $0.host)) }
    }

    init(configurationURL: URL = AppPaths.config) {
        self.configurationURL = configurationURL
        do {
            try AppPaths.prepare()
            configuration = try AppPaths.load(from: configurationURL)
            if !FileManager.default.fileExists(atPath: configurationURL.path) { try AppPaths.save(configuration, to: configurationURL) }
            configurationData = try Data(contentsOf: configurationURL)
        } catch { self.error = "設定を読み込めませんでした。\n" + error.localizedDescription }
        reloadSSH()
        watchTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadConfiguration() }
        }
        Task { await refreshDiscovery() }
        terminals.restore(origin: configuration.terminalsOrigin)
        if terminals.client != nil { beginWorkspaceSync() }
    }

    private func configurationChanged() {
        do {
            _ = try configuration.validated()
            if !applyingExternal {
                try AppPaths.save(configuration, to: configurationURL)
                configurationData = try Data(contentsOf: configurationURL)
            }
            sessions.forEach { $0.apply(configuration) }
            reloadSSH()
            windowController?.applyAppearance()
            onConfigurationChanged?()
        } catch { self.error = error.localizedDescription }
    }
    func reloadConfiguration() {
        guard let data = try? Data(contentsOf: configurationURL), data != configurationData else { return }
        configurationData = data
        do {
            let next = try AppPaths.load(from: configurationURL)
            applyingExternal = true
            configuration = next
            applyingExternal = false
            Diagnostics.log("Configuration reloaded")
        } catch { self.error = "設定の変更を適用できませんでした。\n" + error.localizedDescription }
    }
    func reloadSSH() {
        let aliases = SSHConfigDiscovery.aliases()
        let explicitNames = Set(configuration.sshProfiles.map(\.name))
        sshProfiles = configuration.sshProfiles + aliases.filter { !explicitNames.contains($0) }.map { SSHProfile(name: $0, host: $0) }
        sshProfiles.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    func refreshDiscovery() async {
        guard !refreshing else { return }
        refreshing = true; defer { refreshing = false }
        reloadSSH()
        do { peers = try await TailscalePeer.discover(); discoveryError = nil }
        catch { discoveryError = error.localizedDescription; Diagnostics.log("Tailscale discovery: \(error)") }
        await terminals.refresh()
    }
    func open(_ target: LaunchTarget? = nil, directory: String? = nil) {
        let target = target ?? .shell(configuration.shell)
        if case .persistent(let origin, let record) = target {
            guard let client = terminals.client, client.profile.origin == origin else { return }
            hiddenIDs.remove(target.id)
            detachedPersistent.removeAll { $0.id == record.id }
            let session = sessions.first { $0.target.id == target.id } ?? TerminalSession(target: target, configuration: configuration, terminalsClient: client)
            if !sessions.contains(where: { $0 === session }) { sessions.append(session) }
            session.workspace = self
            session.reconnectTerminals(client: client)
            select(session.id)
            return
        }
        if case .terminals(let origin, let record) = target {
            guard terminals.client?.profile.origin == origin else { error = "この端末の Terminals サーバーにログインしてください。"; return }
            if let session = sessions.first(where: { $0.target.id == target.id && $0.running }) { select(session.id); return }
            Task {
                guard await terminals.refresh(), terminals.client?.profile.origin == origin else { return }
                guard let current = terminals.records.first(where: { $0.id == record.id && $0.target == record.target }) else {
                    error = "Terminals の端末が見つかりません。一覧から選び直してください。"; return
                }
                openTerminals(current)
            }
            return
        }
        var cwd = directory
        if cwd == nil, let selected, case .ssh = selected.target {} else if cwd == nil { cwd = selected?.directory }
        if let candidate = cwd, !FileManager.default.fileExists(atPath: candidate) { cwd = nil }
        let session = TerminalSession(target: target, configuration: configuration, directory: cwd)
        session.workspace = self
        sessions.append(session); selectedID = session.id
        focusSelected()
    }
    func close(_ session: TerminalSession) {
        guard let index = sessions.firstIndex(where: { $0.id == session.id }) else { return }
        if let record = session.target.persistent {
            hiddenIDs.insert(session.target.id)
            detachedPersistent.append(record)
        }
        session.close(); sessions.remove(at: index)
        if selectedID == session.id { selectedID = sessions.isEmpty ? nil : sessions[min(index, sessions.count - 1)].id }
        if sessions.isEmpty { open() }
        focusSelected()
    }
    func toggleSessionSidebar() {
        if !sidebarVisible { connectionQuery = "" }
        sidebarVisible.toggle()
        if sidebarVisible { Task { await syncPersistent() } }
    }
    func select(_ id: UUID) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        selectedID = id
        windowController?.window?.makeKeyAndOrderFront(nil)
        focusSelected()
    }
    func cycle(_ delta: Int) {
        guard !sessions.isEmpty else { return }
        let index = sessions.firstIndex { $0.id == selectedID } ?? 0
        select(sessions[(index + delta + sessions.count) % sessions.count].id)
    }
    func focusSelected() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let terminal = self.selected?.terminal else { return }
            self.windowController?.window?.makeFirstResponder(terminal)
        }
    }
    func favorite(_ target: LaunchTarget) {
        if configuration.favorites.contains(target.id) { configuration.favorites.removeAll { $0 == target.id } }
        else { configuration.favorites.append(target.id) }
    }
    func addProfile(_ profile: SSHProfile, connect: Bool) {
        do {
            try profile.validate()
            configuration.sshProfiles.removeAll { $0.name == profile.name }
            configuration.sshProfiles.append(profile)
            if connect { open(.ssh(profile)) }
        } catch { self.error = error.localizedDescription }
    }
    func assignShortcut(_ chord: KeyChord, to action: ShortcutAction) {
        var config = configuration
        config.assign(chord, to: action)
        configuration = config
    }
    func addShell() {
        let panel = NSOpenPanel()
        panel.title = "シェルを追加"
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/bin")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard FileManager.default.isExecutableFile(atPath: url.path) else { error = "実行可能なシェルを選択してください。"; return }
        if !configuration.localShells.contains(url.path) { configuration.localShells.append(url.path) }
    }
    func shutdown() { persistentTask?.cancel(); watchTimer?.invalidate(); sessions.forEach { $0.close() } }
}
