import Foundation
import TerminalCore

extension Workspace {
    func beginWorkspaceSync() {
        persistentTask?.cancel()
        hiddenIDs.removeAll()
        detachedPersistent = []
        persistentTask = Task { [weak self] in
            await self?.syncPersistent()
            guard !Task.isCancelled else { return }
            Task { [weak self] in await self?.connectLegacyWorkspace() }
            while !Task.isCancelled, self != nil {
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                await self?.syncPersistent()
            }
        }
    }

    func syncPersistent() async {
        guard let client = terminals.client else { return }
        let revision = UUID()
        syncRevision = revision
        do {
            let items = try await client.persistentSessions()
            guard !Task.isCancelled, syncRevision == revision, terminals.client === client else { return }
            persistentError = nil
            reconcilePersistent(items, client: client)
            for session in sessions {
                guard case .persistent(let origin, let item) = session.target,
                      origin == client.profile.origin, item.status == "running" else { continue }
                session.reconnectTerminals(client: client)
            }
        } catch {
            guard !Task.isCancelled, syncRevision == revision, terminals.client === client else { return }
            let message = error.localizedDescription
            persistentError = message.contains("403") ? "永続セッションの権限がありません。Terminals に再ログインしてください。" : message
        }
    }

    func reconcilePersistent(_ records: [PersistentTerminal], client: TerminalsClient) {
        let origin = client.profile.origin
        let previous = sessions.filter {
            if case .persistent(let source, _) = $0.target { return source == origin }
            return false
        }
        let other = sessions.filter { session in !previous.contains { $0 === session } }
        var ordered = [TerminalSession]()
        var detached = [PersistentTerminal]()
        var seen = Set<String>()
        for item in records where seen.insert(item.id).inserted {
            let target = LaunchTarget.persistent(origin: origin, record: item)
            if hiddenIDs.contains(target.id) { detached.append(item); continue }
            let session = previous.first { $0.target.id == target.id } ??
                TerminalSession(target: target, configuration: configuration, terminalsClient: client)
            session.workspace = self
            session.updatePersistent(item)
            ordered.append(session)
        }
        if detachedPersistent != detached { detachedPersistent = detached }
        for old in previous where !ordered.contains(where: { $0 === old }) { old.close() }
        let next = ordered + other
        if next.map(\.id) != sessions.map(\.id) {
            sessions = next
            if selected == nil {
                if sessions.isEmpty { open() }
                else { selectedID = sessions.first?.id; focusSelected() }
            }
        }
    }
}
