import Foundation

/// One agent pane as the Agents list shows it (founder ask 2026-11-29,
/// herdr-style: every agent across workspaces, its state, click to jump).
public struct AgentListEntry: Equatable, Sendable {
    public let paneId: String
    public let kind: AgentKind
    public let badge: AgentBadge
    public let label: String
    public let workspaceName: String
    public let workspaceOrder: Int
    public let tabOrder: Int

    public init(paneId: String, kind: AgentKind, badge: AgentBadge, label: String,
                workspaceName: String, workspaceOrder: Int, tabOrder: Int) {
        self.paneId = paneId
        self.kind = kind
        self.badge = badge
        self.label = label
        self.workspaceName = workspaceName
        self.workspaceOrder = workspaceOrder
        self.tabOrder = tabOrder
    }
}

public enum AgentList {
    /// What was last shown: the entries and whether agent status was on (the
    /// empty menu's text depends on it), so a toggle with no agents still
    /// republishes.
    public struct Published: Equatable, Sendable {
        public let entries: [AgentListEntry]
        public let statusOn: Bool
        /// FR-66: the menu's Pause / New Tab items depend on it.
        public let messagingOn: Bool
        public init(entries: [AgentListEntry], statusOn: Bool, messagingOn: Bool = false) {
            self.entries = entries
            self.statusOn = statusOn
            self.messagingOn = messagingOn
        }
    }

    public static func emptyMenuTitle(statusOn: Bool) -> String {
        statusOn ? "No agents running" : "Agent status is off (Settings)"
    }

    /// Needs you (blocked), then finished, then working, then idle; within a
    /// state, workspace order then tab order.
    public static func ordered(_ entries: [AgentListEntry]) -> [AgentListEntry] {
        entries.sorted { a, b in
            if a.badge != b.badge { return a.badge > b.badge }
            if a.workspaceOrder != b.workspaceOrder { return a.workspaceOrder < b.workspaceOrder }
            if a.tabOrder != b.tabOrder { return a.tabOrder < b.tabOrder }
            return a.paneId < b.paneId
        }
    }

    public static func stateLabel(_ badge: AgentBadge) -> String {
        switch badge {
        case .blocked: return "needs you"
        case .done: return "done"
        case .working: return "working"
        case .none: return "idle"
        }
    }

    /// Window ▸ Agents item title.
    public static func menuTitle(_ entry: AgentListEntry) -> String {
        "\(entry.kind.rawValue) — \(entry.label) (\(entry.workspaceName)) · \(stateLabel(entry.badge))"
    }
}
