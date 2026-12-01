import Foundation

public extension TerminalsTarget {
    var reusesWorkspaceTab: Bool {
        switch self { case .local: return false; case .ssh, .tmux: return true }
    }
}

public enum TerminalsWorkspacePlan {
    public struct Destination {
        public let target: TerminalsTarget
        public let label: String
    }

    public static func missingTargets(records: [TerminalsRecord], hosts: [TerminalsHost], profiles: [TerminalsSSHProfile]) -> [Destination] {
        var represented = records.filter { !$0.ended }.map(\.target)
        var destinations: [Destination] = []
        func include(_ target: TerminalsTarget, label: String) {
            guard !represented.contains(target) else { return }
            represented.append(target)
            destinations.append(Destination(target: target, label: label))
        }
        for host in hosts {
            if host.canOpenShell { include(.local(host: host.id), label: host.label) }
            if host.online {
                for session in host.sessions {
                    include(.tmux(host: host.id, session: session.id), label: host.label + " · " + session.name)
                }
            }
        }
        for profile in profiles { include(.ssh(profile: profile.id), label: profile.label) }
        return destinations
    }
}
