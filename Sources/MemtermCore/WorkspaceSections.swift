import Foundation

/// The Hosts sidebar's sections (2026-12-07): This Mac first, then each
/// added host in its saved order, each with its workspaces in switcher
/// order. A host with no workspaces still shows (so it can be connected or
/// given one); a workspace whose host is gone shows under This Mac.
public enum WorkspaceSections {
    public struct Section: Equatable {
        public let hostId: String?
        public let title: String
        public let rows: [WorkspaceRow]
    }

    public static let thisMac = "This Mac"

    public static func group(rows: [WorkspaceRow], hosts: [(id: String, label: String)]) -> [Section] {
        let known = Set(hosts.map(\.id))
        let local = rows.filter { $0.hostEnrollmentId.map { !known.contains($0) } ?? true }
        return [Section(hostId: nil, title: thisMac, rows: local)]
            + hosts.map { host in Section(hostId: host.id, title: host.label,
                                          rows: rows.filter { $0.hostEnrollmentId == host.id }) }
    }
}
