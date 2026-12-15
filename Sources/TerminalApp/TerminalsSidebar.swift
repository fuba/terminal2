import SwiftUI
import TerminalCore

struct TerminalsSidebar: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var store: TerminalsWorkspace
    let query: String
    @State private var closing: TerminalsRecord?
    @State private var closingOrigin = ""

    private func matches(_ text: String) -> Bool { query.isEmpty || text.localizedCaseInsensitiveContains(query) }
    private var matchingRecords: [TerminalsRecord] { store.records.filter { record in
        matches(record.displayName) && !workspace.sessions.contains {
            $0.target.id == LaunchTarget.terminals(origin: store.client?.profile.origin ?? "", record: record).id
        }
    } }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Terminals Workspace").fontWeight(.semibold)
                Spacer()
                if store.refreshing || store.connectingAll { ProgressView().controlSize(.small) }
            }.foregroundStyle(.secondary).padding(.top, 10)
            if store.client != nil {
                Button("Workspace にまとめて接続") { Task { await workspace.connectTerminalsWorkspace() } }
                    .disabled(store.connectingAll || store.opening || store.signingIn)
                if let error = workspace.persistentError {
                    Text("永続セッション — " + error).foregroundStyle(.secondary).textSelection(.enabled)
                }
                ForEach(workspace.detachedPersistent.filter { matches($0.displayName) }) { item in
                    Button { workspace.open(.persistent(origin: store.client?.profile.origin ?? "", record: item)) } label: {
                        Label(item.displayName, systemImage: "arrow.clockwise").frame(minHeight: 24)
                    }.buttonStyle(.plain)
                }
                if !matchingRecords.isEmpty { Text("サーバーに残っている端末").foregroundStyle(.secondary) }
                ForEach(matchingRecords) { record in
                    Button { workspace.open(.terminals(origin: store.client?.profile.origin ?? "", record: record)) } label: {
                        HStack(spacing: 7) {
                            Image(systemName: record.ended ? "stop.circle" : "terminal")
                            Text(record.displayName).multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }.frame(minHeight: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(store.refreshing || store.connectingAll || store.opening || store.signingIn)
                    .contextMenu {
                        Button("再接続") { workspace.open(.terminals(origin: store.client?.profile.origin ?? "", record: record)) }
                        Button("サーバーの端末を終了…", role: .destructive) {
                            closingOrigin = store.client?.profile.origin ?? ""
                            closing = record
                        }
                    }
                    .disabled(store.connectingAll || store.opening || store.signingIn)
                }
                Text("接続先").foregroundStyle(.secondary).padding(.top, 4)
                ForEach(store.hosts) { host in
                    let hostMatches = matches(host.label) || matches(host.machine?.label ?? "")
                    if host.canOpenShell && hostMatches {
                        destination(host.machine?.label ?? host.label, symbol: "plus.rectangle", target: .local(host: host.id))
                    }
                    ForEach(host.sessions.filter { hostMatches || matches($0.name) }) { session in
                        destination((host.machine?.label ?? host.label) + " · " + session.name,
                                    symbol: "rectangle.split.2x2", target: .tmux(host: host.id, session: session.id))
                            .disabled(!host.online)
                    }
                }
                ForEach(store.sshProfiles.filter { matches($0.label) || matches($0.machine?.label ?? "") }) { profile in
                    destination(profile.machine.map { $0.label + " · " + profile.label } ?? profile.label,
                                symbol: "network", target: .ssh(profile: profile.id))
                }
            }
            Button(store.client == nil ? "Terminals にログイン…" : "再ログイン…") { workspace.showingTerminalsLogin = true; workspace.windowController?.showWindow(nil) }
                .buttonStyle(.plain).foregroundStyle(.secondary).frame(minHeight: 24)
                .disabled(store.connectingAll || store.opening || store.signingIn)
            if let error = store.error {
                Text(error).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .padding(.horizontal, 8)
        .confirmationDialog("この端末をサーバーで終了しますか？", isPresented: Binding(get: { closing != nil }, set: { if !$0 { closing = nil } }), titleVisibility: .visible) {
            if let record = closing {
                Button("端末を終了", role: .destructive) {
                    let origin = closingOrigin
                    Task { await workspace.deleteTerminals(record, origin: origin) }
                    closing = nil
                }
            }
            Button("キャンセル", role: .cancel) { closing = nil }
        }
    }

    private func destination(_ name: String, symbol: String, target: TerminalsTarget) -> some View {
        Button {
            Task {
                if let record = await store.open(target, configuration: workspace.configuration) { workspace.openTerminals(record) }
            }
        } label: {
            Label(name, systemImage: symbol).frame(maxWidth: .infinity, minHeight: 24, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(store.opening || store.connectingAll || store.signingIn)
    }
}

struct TerminalsSettings: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var store: TerminalsWorkspace
    var body: some View {
        Section("Terminals Workspace") {
            if let origin = workspace.configuration.terminalsOrigin {
                Text(origin).textSelection(.enabled)
            }
            Button("Workspace を開く") { workspace.showTerminalsWorkspace() }
            Button(store.client == nil ? "Terminals にログイン…" : "再ログイン…") { workspace.showingTerminalsLogin = true; workspace.windowController?.showWindow(nil) }
                .disabled(store.connectingAll || store.opening || store.signingIn)
            if store.client != nil {
                HStack {
                    Button("Workspace にまとめて接続") { Task { await workspace.connectTerminalsWorkspace() } }
                        .disabled(store.connectingAll || store.opening || store.signingIn)
                    if store.connectingAll { ProgressView().controlSize(.small) }
                }
                Button("一覧を更新") { Task { await store.refresh() } }.disabled(store.refreshing || store.connectingAll)
            }
            if let error = store.error { Text(error).foregroundStyle(.secondary).textSelection(.enabled) }
        }
    }
}

struct TerminalsLoginSheet: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var store: TerminalsWorkspace
    @Environment(\.dismiss) private var dismiss
    @State private var issuer = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Terminals に接続").font(.title2)
            TextField("https://terminals.example.com", text: $issuer).textFieldStyle(.roundedBorder)
                .disabled(store.signingIn)
            if let error = store.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button("キャンセル") { store.cancelSignIn(); dismiss() }
                Spacer()
                if store.signingIn { ProgressView().controlSize(.small) }
                Button("ブラウザでログイン") {
                    Task {
                        if await workspace.signInTerminals(issuer: issuer.trimmingCharacters(in: .whitespacesAndNewlines)) { dismiss() }
                    }
                }.disabled(store.signingIn || issuer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24).frame(width: 460)
        .onAppear { issuer = workspace.configuration.terminalsIssuer ?? "" }
        .onDisappear { store.cancelSignIn() }
    }
}
