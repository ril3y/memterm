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
        /// Stable id for remembering a collapsed section: the host's
        /// enrollment id, or `thisMacKey`.
        public var key: String { hostId ?? WorkspaceSections.thisMacKey }
    }

    public static let thisMac = "This Mac"
    public static let thisMacKey = "this-mac"

    /// The workspaces a collapsed section hides (founder 2026-12-17). The
    /// active one stays visible under its collapsed header, so the sidebar
    /// always shows where you are.
    public static func hiddenByCollapse(_ sections: [Section], collapsed: Set<String>,
                                        activeId: String) -> Set<String> {
        Set(sections.filter { collapsed.contains($0.key) }
            .flatMap(\.rows).map(\.id).filter { $0 != activeId })
    }

    public static func group(rows: [WorkspaceRow], hosts: [(id: String, label: String)]) -> [Section] {
        let known = Set(hosts.map(\.id))
        let local = rows.filter { $0.hostEnrollmentId.map { !known.contains($0) } ?? true }
        return [Section(hostId: nil, title: thisMac, rows: local)]
            + hosts.map { host in Section(hostId: host.id, title: host.label,
                                          rows: rows.filter { $0.hostEnrollmentId == host.id }) }
    }
}
