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
}
