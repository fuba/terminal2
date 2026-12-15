import SwiftUI
import AppKit
import TerminalCore
import SwiftTerm

struct WorkspaceView: View {
    @ObservedObject var workspace: Workspace
    var body: some View {
        VStack(spacing: 0) {
            if let session = workspace.selected {
                SessionPane(session: session, workspace: workspace).id(session.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .preferredColorScheme(NSColor(hex: workspace.configuration.background).isLight ? .light : .dark)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await workspace.syncPersistent(); await workspace.terminals.refresh() }
        }
        .sheet(isPresented: $workspace.showingConnect) { ConnectSheet(workspace: workspace) }
        .sheet(isPresented: $workspace.showingBookmark) { BookmarkSheet(workspace: workspace) }
        .sheet(isPresented: $workspace.showingPicker) { ConnectionPicker(workspace: workspace) }
        .sheet(isPresented: $workspace.showingTerminalsLogin) { TerminalsLoginSheet(workspace: workspace, store: workspace.terminals) }
        .alert("Terminal2", isPresented: Binding(get: { workspace.error != nil }, set: { if !$0 { workspace.error = nil } })) {
            Button("OK") { workspace.error = nil }
        } message: { Text(workspace.error ?? "") }
    }
}

struct SessionRow: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject var workspace: Workspace
    let index: Int
    @State private var confirmEnd = false

    var body: some View {
        let selected = workspace.selectedID == session.id
        let remote = session.target.persistent
        HStack(spacing: 4) {
            Button { workspace.select(session.id) } label: {
                HStack(spacing: 7) {
                    Image(systemName: session.recording ? "record.circle.fill" : session.target.symbol)
                        .foregroundStyle(session.recording ? Color.red : .secondary)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(session.title).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                            .fontWeight(selected ? .semibold : .regular)
                        if let remote {
                            Text([remote.machine, remote.agent?.kind, remote.agent?.state, remote.status == "running" ? nil : remote.status].compactMap { $0 }.joined(separator: " · "))
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    if index < 9, let action = ShortcutAction(rawValue: "selectTab\(index + 1)"),
                       !workspace.configuration.binding(for: action).isEmpty {
                        Text(workspace.configuration.binding(for: action).display).foregroundStyle(.secondary)
                    }
                }.frame(minHeight: 28).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            Button { workspace.close(session) } label: { Image(systemName: "xmark").frame(width: 22, height: 24) }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel(session.title + (session.target.isTerminals ? " を切断" : " を閉じる"))
        }
        .padding(.leading, 7).padding(.trailing, 3).padding(.vertical, 2)
        .background(selected ? Color.accentColor.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .contextMenu {
            Button("このセッションを表示") { workspace.select(session.id) }
            if !session.target.isTerminals {
                Button("新しいセッションで開く") { workspace.open(session.target) }
            } else if !session.running {
                Button("再接続") { workspace.open(session.target) }
            }
            Button(session.recording ? "ログを停止" : "ログを記録") { session.toggleLog() }
            Button("ペースト") { workspace.select(session.id); session.pasteClipboard() }
            Divider()
            Button(session.target.isTerminals ? "切断" : "閉じる", role: .destructive) { workspace.close(session) }
            if case .terminals = session.target {
                Button("サーバーの端末を終了…", role: .destructive) { confirmEnd = true }
            }
        }
        .confirmationDialog("この端末をサーバーで終了しますか？", isPresented: $confirmEnd, titleVisibility: .visible) {
            if case .terminals(let origin, let record) = session.target {
                Button("端末を終了", role: .destructive) {
                    Task { await workspace.deleteTerminals(record, origin: origin) }
                }
            }
            Button("キャンセル", role: .cancel) {}
        }
    }
}

struct ConnectionSidebar: View {
    @ObservedObject var workspace: Workspace
    private var query: String { workspace.connectionQuery }
    @State private var hovered: String?
    private func matches(_ name: String) -> Bool { query.isEmpty || name.localizedCaseInsensitiveContains(query) }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                TextField("セッション・接続先を検索", text: $workspace.connectionQuery).textFieldStyle(.roundedBorder)
                Button { Task { await workspace.syncPersistent(); await workspace.refreshDiscovery() } } label: { Image(systemName: "arrow.clockwise").frame(width: 22, height: 24) }
                    .buttonStyle(.plain).help("再読み込み")
                Button { workspace.sidebarVisible = false } label: { Image(systemName: "xmark").frame(width: 22, height: 24) }
                    .buttonStyle(.plain).help("接続パネルを閉じる")
            }.padding(10)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        heading("セッション")
                        ForEach(Array(workspace.sessions.enumerated()), id: \.element.id) { index, session in
                            if matches(session.title) || matches(session.target.name) || matches(session.target.persistent?.machine ?? "") {
                                SessionRow(session: session, workspace: workspace, index: index).id(session.id)
                            }
                        }
                        let favorites = unique(workspace.targets.filter { workspace.configuration.favorites.contains($0.id) && matches($0.name) })
                        if !favorites.isEmpty {
                            heading("お気に入り")
                            ForEach(favorites) { row($0, pinned: true) }
                        }
                        TerminalsSidebar(workspace: workspace, store: workspace.terminals, query: query)
                        heading("SSH")
                        ForEach(workspace.sshProfiles.filter { matches($0.name) }) { row(.ssh($0)) }
                        Button { workspace.showingConnect = true } label: { Label("接続を追加…", systemImage: "plus").frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3) }
                            .buttonStyle(.plain).foregroundStyle(.secondary).padding(.horizontal, 8)
                        if !workspace.peers.isEmpty {
                            heading("Tailscale")
                            ForEach(workspace.peers.filter { matches($0.name) }) { peer in
                                row(.ssh(SSHProfile(name: peer.name, host: peer.host)), online: peer.online)
                            }
                        }
                        let bookmarks = workspace.configuration.bookmarks.filter { matches($0.name) }
                        if !bookmarks.isEmpty {
                            heading("ブックマーク")
                            ForEach(bookmarks) { bookmark in
                                if let target = bookmarkTarget(bookmark) { row(target) }
                            }
                        }
                        heading("シェル")
                        ForEach(workspace.shells.filter { matches($0) }, id: \.self) { row(.shell($0)) }
                        Menu {
                            ForEach(workspace.availableShells.filter { !workspace.configuration.localShells.contains($0) }, id: \.self) { path in
                                Button(path) { workspace.configuration.localShells.append(path) }
                            }
                            Button("ファイルから追加…") { workspace.addShell() }
                        } label: { Label("シェルを追加…", systemImage: "plus").frame(maxWidth: .infinity, alignment: .leading) }
                            .menuStyle(.borderlessButton).padding(.horizontal, 8).padding(.vertical, 4)
                    }.padding(.horizontal, 8).padding(.bottom, 10)
                }
                .onChange(of: workspace.selectedID, initial: true) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
            if let error = workspace.discoveryError {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary).padding(10).textSelection(.enabled)
            }
            HStack {
                Button { workspace.showingBookmark = true } label: { Label("ブックマーク", systemImage: "bookmark.badge.plus") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
            }.padding(10)
        }.font(.system(size: 13))
    }
    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.top, 10).padding(.bottom, 4).padding(.horizontal, 8)
    }
    private func unique(_ targets: [LaunchTarget]) -> [LaunchTarget] {
        var seen = Set<String>(); return targets.filter { seen.insert($0.id).inserted }
    }
    private func bookmarkTarget(_ bookmark: Bookmark) -> LaunchTarget? {
        if let command = bookmark.command { return .command(bookmark.name, command) }
        if let name = bookmark.ssh, let profile = workspace.sshProfiles.first(where: { $0.name == name }) { return .ssh(profile) }
        return nil
    }
    private func row(_ target: LaunchTarget, pinned: Bool = false, online: Bool? = nil) -> some View {
        Button {
            workspace.windowController?.window?.makeKeyAndOrderFront(nil)
            workspace.open(target)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: pinned ? "star.fill" : target.symbol).foregroundStyle(.secondary).frame(width: 14)
                Text(target.name).lineLimit(nil).multilineTextAlignment(.leading)
                Spacer(minLength: 2)
                if let online { Circle().fill(online ? Color.green : Color.secondary).frame(width: 6, height: 6).accessibilityLabel(online ? "オンライン" : "オフライン") }
            }.frame(minHeight: 24).padding(.horizontal, 8).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(hovered == target.id ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 5))
        .onHover { hovered = $0 ? target.id : nil }
        .contextMenu {
            Button("新しいセッションで開く") { workspace.open(target) }
            Button(workspace.configuration.favorites.contains(target.id) ? "お気に入りから外す" : "お気に入りに追加", systemImage: "star") { workspace.favorite(target) }
        }
    }
}

struct TerminalSurface: NSViewRepresentable {
    let session: TerminalSession
    let configuration: Configuration
    func makeNSView(context: Context) -> NativeTerminalView {
        let view = session.terminal
        view.registerForDraggedTypes([.fileURL])
        DispatchQueue.main.async { session.start(configuration: configuration); view.window?.makeFirstResponder(view) }
        return view
    }
    func updateNSView(_ view: NativeTerminalView, context: Context) {}
}

struct SessionPane: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject var workspace: Workspace
    var body: some View {
        VStack(spacing: 0) {
            if workspace.showingSearch { SearchBar(session: session, workspace: workspace, close: { workspace.showingSearch = false; workspace.focusSelected() }) }
            TerminalSurface(session: session, configuration: workspace.configuration)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 12) {
                Image(systemName: session.running ? session.target.symbol : "stop.circle").foregroundStyle(.secondary)
                Text(session.status.isEmpty ? session.directory.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~", options: .anchored) : session.status)
                    .lineLimit(2).textSelection(.enabled)
                Spacer(minLength: 4)
                if !session.running && !session.connectingTerminals {
                    Button("再接続") { workspace.open(session.target, directory: session.directory); if !session.target.isTerminals { workspace.close(session) } }.buttonStyle(.link)
                }
                Button { session.toggleLog() } label: { Image(systemName: session.recording ? "record.circle.fill" : "record.circle").foregroundStyle(session.recording ? Color.red : .secondary) }
                    .buttonStyle(.plain).help((session.recording ? "ログを停止 " : "ログを記録 ") + workspace.configuration.binding(for: .toggleLog).display)
                Text(session.metalActive ? "Metal" : "Core Graphics").foregroundStyle(.tertiary)
                Text(session.gridLabel).monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.system(size: 12)).padding(.horizontal, 14).padding(.vertical, 7)
            .background(.bar)
        }
        .onAppear { updateTitle() }
        .onChange(of: session.title) { _, _ in updateTitle() }
        .alert("セッション", isPresented: Binding(get: { session.error != nil }, set: { if !$0 { session.error = nil } })) {
            Button("OK") { session.error = nil }
        } message: { Text(session.error ?? "") }
    }
    private func updateTitle() {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
        workspace.windowController?.window?.title = session.title + " — Terminal2 · v" + build
    }
}

struct SearchBar: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject var workspace: Workspace
    let close: () -> Void
    @State private var query = ""
    @State private var summary = ""
    @FocusState private var focused: Bool
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("端末内を検索", text: $query).textFieldStyle(.plain).focused($focused)
                .onChange(of: query) { _, _ in find(backward: false) }
            Text(summary).foregroundStyle(.secondary).monospacedDigit()
            Button { find(backward: true) } label: { Image(systemName: "chevron.up") }.help("前の一致")
            Button { find(backward: false) } label: { Image(systemName: "chevron.down") }.help("次の一致")
            Button { session.terminal.clearSearch(); close() } label: { Image(systemName: "xmark") }.help("検索を閉じる")
        }
        .buttonStyle(.plain).padding(12).background(.bar)
        .onAppear { focused = true; workspace.searchHandler = { find(backward: $0) } }
        .onDisappear { workspace.searchHandler = nil }
    }
    private func find(backward: Bool) {
        if query.isEmpty { session.terminal.clearSearch(); summary = ""; return }
        if backward { _ = session.terminal.findPrevious(query) } else { _ = session.terminal.findNext(query) }
        let result = session.terminal.searchMatchSummary(query)
        summary = result.total == 0 ? "一致なし" : "\(result.index) / \(result.total)"
    }
}

struct ConnectSheet: View {
    @ObservedObject var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var name = ""
    @State private var user = ""
    @State private var port = ""
    @State private var identity = ""
    @State private var save = true
    @State private var error = ""
    @FocusState private var hostFocused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Label("SSH 接続", systemImage: "network").font(.title2.weight(.semibold))
            Form {
                TextField("ホスト / SSH の別名", text: $host).focused($hostFocused)
                TextField("ユーザー", text: $user)
                TextField("ポート", text: $port).help("空欄なら SSH 設定または 22")
                TextField("秘密鍵のパス", text: $identity)
                Toggle("接続先を保存", isOn: $save)
                if save { TextField("表示名", text: $name) }
            }.textFieldStyle(.roundedBorder)
            if !error.isEmpty { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("キャンセル") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("接続") { connect() }.keyboardShortcut(.defaultAction).disabled(host.isEmpty)
            }
        }.padding(24).frame(width: 440)
        .onAppear { hostFocused = true }
    }
    private func connect() {
        do {
            if !port.isEmpty && Int(port) == nil { throw TerminalError.message("ポートには数値を指定してください。") }
            let profile = SSHProfile(name: name.isEmpty ? host : name, host: host, user: user.isEmpty ? nil : user, port: Int(port), identityFile: identity.isEmpty ? nil : identity)
            try profile.validate()
            if save { workspace.addProfile(profile, connect: true) } else { workspace.open(.ssh(profile)) }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct BookmarkSheet: View {
    @ObservedObject var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var command = ""
    @State private var ssh = ""
    @State private var remote = false
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("ブックマーク").font(.title2.weight(.semibold))
            Form {
                TextField("名前", text: $name)
                Toggle("SSH 接続", isOn: $remote)
                if remote {
                    Picker("接続先", selection: $ssh) {
                        Text("選択してください").tag("")
                        ForEach(workspace.sshProfiles) { Text($0.name).tag($0.name) }
                    }
                } else { TextField("コマンド", text: $command) }
            }.textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("キャンセル") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    workspace.configuration.bookmarks.removeAll { $0.name == name }
                    workspace.configuration.bookmarks.append(Bookmark(name: name, command: remote ? nil : command, ssh: remote ? ssh : nil))
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(name.isEmpty || (remote ? ssh.isEmpty : command.isEmpty))
            }
        }.padding(24).frame(width: 440)
    }
}

struct ConnectionPicker: View {
    @ObservedObject var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var focused: Bool
    private var matches: [LaunchTarget] {
        var seen = Set<String>()
        return workspace.targets.filter { seen.insert($0.id).inserted && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }
    }
    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Image(systemName: "magnifyingglass")
                TextField("接続先 / シェルを検索", text: $query).textFieldStyle(.plain).focused($focused)
                    .onSubmit { if let first = matches.first { workspace.open(first); dismiss() } }
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(14)
            List(matches) { target in
                Button { workspace.open(target); dismiss() } label: {
                    Label(target.name, systemImage: target.symbol).padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }.listStyle(.plain)
        }.frame(width: 500, height: 400).onAppear { focused = true }
    }
}
