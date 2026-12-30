import AppKit
import MemtermCore

/// Back/Forward through the tabs selected before (founder 2026-12-30):
/// ⌘[ / ⌘] and the mouse's side buttons, one history for the whole app,
/// so it crosses workspaces and windows like the Agents menu's reveal.
extension MemtermAppDelegate {
    @objc func tabHistoryBackAction(_ sender: Any?) { navigateTabHistory(back: true) }
    @objc func tabHistoryForwardAction(_ sender: Any?) { navigateTabHistory(back: false) }

    /// Selects the previous (or next) tab that is still open. Returns false
    /// (with a beep) when there is none.
    @discardableResult
    func navigateTabHistory(back: Bool) -> Bool {
        let open = Set(controllers.map(\.tabId))
        let isLive: (String) -> Bool = { open.contains($0) }
        guard let id = back ? tabHistory.back(isLive: isLive) : tabHistory.forward(isLive: isLive),
              let tab = controllers.first(where: { $0.tabId == id }) else {
            NSSound.beep()
            return false
        }
        navigatingTabHistory = true
        defer { navigatingTabHistory = false }
        if tab.workspaceId != activeWorkspaceId { switchToWorkspace(tab.workspaceId) }
        guard let host = tab.host else { return false }
        host.select(tab)
        host.focusWindow()
        return true
    }

    /// Mouse button 4 (back) and 5 (forward), numbered 3 and 4 by AppKit.
    /// Taken only over memterm's own tab windows; elsewhere (Settings, the
    /// dropdown's sheets) the event goes on as usual.
    func handleTabHistoryMouse(button: Int, in window: NSWindow?) -> Bool {
        guard button == 3 || button == 4, let window, hosts.contains(where: { $0.window === window }) else { return false }
        navigateTabHistory(back: button == 3)
        return true
    }

    func installTabHistoryMouseMonitor() {
        guard tabHistoryMouseMonitor == nil else { return }
        tabHistoryMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown) { [weak self] event in
            guard let self else { return event }
            return self.handleTabHistoryMouse(button: event.buttonNumber, in: event.window) ? nil : event
        }
    }
}
