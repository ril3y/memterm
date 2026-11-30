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
}
