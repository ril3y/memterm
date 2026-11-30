/// Founder bug 2026-11-30: a window close is a user close of ALL its tabs
/// (they are archived), so under confirm_close_tab it asks first, exactly as
/// closing a single tab does. Quit, park/forget and workspace switches close
/// windows programmatically and never ask.
public enum WindowCloseConfirm {
    public static func shouldAsk(tabCount: Int, confirmCloseTab: Bool,
                                 terminating: Bool, switching: Bool) -> Bool {
        tabCount > 0 && confirmCloseTab && !terminating && !switching
    }

    public static func message(tabCount: Int) -> String {
        tabCount == 1 ? "Close this window and its tab?" : "Close this window and its \(tabCount) tabs?"
    }

    /// What the sheet asked about. The sheet is asynchronous: a workspace
    /// switch (from another window) can swap this window's tabs under it, so
    /// the close proceeds only if the window still holds exactly these tabs
    /// (Codex hold 2026-11-30). Otherwise it stays open and the next close
    /// asks again.
    public struct Approval: Equatable, Sendable {
        public let workspaceId: String?
        public let tabIds: Set<String>
        public init(workspaceId: String?, tabIds: [String]) {
            self.workspaceId = workspaceId
            self.tabIds = Set(tabIds)
        }
        public func stillCovers(workspaceId: String?, tabIds: [String]) -> Bool {
            self == Approval(workspaceId: workspaceId, tabIds: tabIds)
        }
    }
}

