import Foundation

public struct PersistentTerminal: Decodable, Equatable, Identifiable, Sendable {
    public struct Agent: Decodable, Equatable, Sendable {
        public let kind: String
        public let state: String
    }
    public let id: String
    public let machine: String
    public let label: String
    public let title: String?
    public let status: String
    public let agent: Agent?
    public var tabTitle: String?
    public var displayName: String {
        [title, tabTitle, label].compactMap { $0 }.first { !$0.isEmpty } ?? machine
    }
    enum CodingKeys: String, CodingKey { case id, machine, label, title, status, agent }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        guard id.utf8.count == 64, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw TerminalError.message("永続端末の ID が不正です。")
        }
        machine = try c.decode(String.self, forKey: .machine)
        label = try c.decode(String.self, forKey: .label)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        status = try c.decode(String.self, forKey: .status)
        agent = try c.decodeIfPresent(Agent.self, forKey: .agent)
    }
}

public struct PersistentLayout: Decodable {
    private struct Tab: Decodable { let title: String; let pane: Pane }
    private struct Pane: Decodable {
        let ids: [String]
        enum CodingKeys: CodingKey { case kind, first, second, id }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            switch try c.decode(String.self, forKey: .kind) {
            case "terminal": ids = [try c.decode(String.self, forKey: .id)]
            case "split": ids = try c.decode(Pane.self, forKey: .first).ids + c.decode(Pane.self, forKey: .second).ids
            default: ids = []
            }
        }
    }
    private let tabs: [Tab]
    public func ordered(_ records: [PersistentTerminal]) -> [PersistentTerminal] {
        var remaining = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = [PersistentTerminal]()
        for tab in tabs {
            for id in tab.pane.ids {
                if var item = remaining.removeValue(forKey: id) {
                    item.tabTitle = tab.title
                    result.append(item)
                }
            }
        }
        return result + records.compactMap { remaining.removeValue(forKey: $0.id) }
    }
}
