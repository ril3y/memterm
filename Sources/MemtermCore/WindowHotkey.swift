/// Founder ask 2026-11-30: in window mode (the drop-down off), the drop-down
/// hotkey hides memterm and brings it back. Frontmost with a window showing:
/// hide (like ⌘H). Hidden, behind another app, or windowless: bring it
/// forward. Opt-in via [dropdown] window_hotkey.
public enum WindowHotkey {
    public enum Action: Equatable, Sendable { case hide, show }

    public static func action(appActive: Bool, appHidden: Bool, hasVisibleWindow: Bool) -> Action {
        appActive && !appHidden && hasVisibleWindow ? .hide : .show
    }

    /// The global hotkey is registered when either mode wants it.
    public static func registersHotkey(dropdownEnabled: Bool, windowHotkey: Bool) -> Bool {
        dropdownEnabled || windowHotkey
    }

    /// Show brings back the active workspace's window (the first one holding
    /// tabs), never a hidden host of another workspace; with none, the
    /// caller makes one (the Dock-reopen path). Codex hold 2026-11-30.
    public struct HostInfo: Equatable, Sendable {
        public let workspaceId: String?
        public let hasTabs: Bool
        public init(workspaceId: String?, hasTabs: Bool) {
            self.workspaceId = workspaceId
            self.hasTabs = hasTabs
        }
    }
    public enum ShowTarget: Equatable, Sendable { case existing(Int), create }

    public static func showTarget(hosts: [HostInfo], activeWorkspaceId: String) -> ShowTarget {
        hosts.firstIndex { $0.workspaceId == activeWorkspaceId && $0.hasTabs }.map(ShowTarget.existing) ?? .create
    }

    /// While the hotkey is registered the app stays resident after its last
    /// window closes, so the hotkey can bring a terminal back.
    public static func terminatesAfterLastWindow(dropdownEnabled: Bool, windowHotkey: Bool, hasTabs: Bool) -> Bool {
        !registersHotkey(dropdownEnabled: dropdownEnabled, windowHotkey: windowHotkey) && !hasTabs
    }
}

