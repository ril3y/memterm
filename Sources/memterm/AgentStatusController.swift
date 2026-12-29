import AppKit
import MemtermCore
import UserNotifications

// FR-61 / FR-62 — always-on agent status, app side
// (spec: docs/superpowers/specs/2026-11-20-agent-status-design.md).
//
// MemoryEngine's 2 s poll sets `PaneView.agentKind`; this controller
// evaluates ONLY those panes — on pty output (coalesced to 300 ms), on a
// title change, on an OSC 7501 report, and on a 1 s tick — feeds
// MemtermCore's AgentAttentionTracker, and pushes the result to the tab
// strip, the workspace chips, the Dock badge and the alert sink. Panes
// without an agent cost nothing. Read-only: nothing here types or runs.

/// Where alerts go. The system sink posts notifications, plays the sound
/// and sets the Dock badge; probe and smoke runs record instead.
protocol AgentAlertSink: AnyObject {
    func alert(_ alert: AgentAttentionTracker.Alert, tabName: String, paneId: String,
               looking: Bool, config: Config)
    func setDockBadge(_ count: Int)
}

/// Probe/smoke sink: never touches Notification Center, NSSound or the Dock.
final class RecordingAgentAlertSink: AgentAlertSink {
    struct Entry: Equatable {
        let alert: AgentAttentionTracker.Alert
        let paneId: String
        let looking: Bool
    }
    private(set) var entries: [Entry] = []
    private(set) var dockBadge = 0

    func alert(_ alert: AgentAttentionTracker.Alert, tabName: String, paneId: String,
               looking: Bool, config: Config) {
        entries.append(Entry(alert: alert, paneId: paneId, looking: looking))
    }

    func setDockBadge(_ count: Int) { dockBadge = count }
    func reset() { entries.removeAll() }
}

final class SystemAgentAlertSink: NSObject, AgentAlertSink, UNUserNotificationCenterDelegate {
    private unowned let app: MemtermAppDelegate
    private var authorizationRequested = false
    /// UNUserNotificationCenter needs a bundle; an unbundled `swift build`
    /// binary would throw, so it simply gets no banners.
    private lazy var center: UNUserNotificationCenter? = {
        guard Bundle.main.bundleIdentifier != nil,
              Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        return center
    }()

    init(app: MemtermAppDelegate) {
        self.app = app
        super.init()
    }

    func alert(_ alert: AgentAttentionTracker.Alert, tabName: String, paneId: String,
               looking: Bool, config: Config) {
        let wanted = alert == .blocked ? config.agentsNotifyBlocked : config.agentsNotifyDone
        guard wanted else { return }
        if let name = config.agentsSound { NSSound(named: NSSound.Name(name))?.play() }
        // Looking at the pane already: the tab shows it, no banner needed.
        guard !looking, let center else { return }
        let post = {
            let content = UNMutableNotificationContent()
            // FR-62 privacy: the tab's name and a fixed phrase, never screen
            // content (banners can show on the lock screen).
            content.title = tabName.isEmpty ? "memterm" : tabName
            content.body = alert == .blocked ? "Needs your input" : "Finished"
            content.userInfo = ["paneId": paneId]
            // One banner per pane: a newer alert replaces the older one.
            let request = UNNotificationRequest(identifier: "agent-\(paneId)",
                                                content: content, trigger: nil)
            center.add(request)
        }
        if authorizationRequested {
            post()
        } else {
            authorizationRequested = true
            center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                if granted { DispatchQueue.main.async(execute: post) }
            }
        }
    }

    func setDockBadge(_ count: Int) {
        NSApp.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let paneId = response.notification.request.content.userInfo["paneId"] as? String
        DispatchQueue.main.async { [weak self] in
            if let paneId { self?.app.agentStatus.reveal(paneId: paneId) }
            completionHandler()
        }
    }

    /// memterm is frontmost but the user is on another tab: still show it.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler:
                                    @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }
}

final class AgentStatusController {
    private unowned let app: MemtermAppDelegate
    let sink: AgentAlertSink
    private(set) var tracker = AgentAttentionTracker()
    /// Live OSC 7501 root reports, keyed by pane id, with the agent they
    /// were reported under (a different agent starting drops the report).
    private var reports: [String: (kind: AgentKind, status: ProgramStatus)] = [:]
    private var dirty: Set<String> = []
    private var flushWork: DispatchWorkItem?
    private var timer: Timer?
    private var shownBadges: [String: AgentBadge] = [:]
    /// Codex review 2026-12-27: the chips' roll-up, computed once per publish.
    private(set) var workspaceBadges: [String: AgentBadge] = [:]
    /// Probe support: how many workspace roll-ups were fanned out to bars.
    private(set) var probeBadgeFanOuts = 0
    /// Founder report 2026-12-16: rule matching only when a pane's title or
    /// screen actually changed.
    private var detections = AgentDetectionCache()
    private var shownDock = -1
    /// UI probe only: how many times each pane's screen text was built.
    private(set) var probeScreenReads: [String: Int] = [:]

    static let outputCoalesce: TimeInterval = 0.3

    init(app: MemtermAppDelegate, sink: AgentAlertSink) {
        self.app = app
        self.sink = sink
    }

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.evaluateAll() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: Inputs

    func paneOutput(_ pane: PaneView) {
        guard pane.agentKind != nil, app.config.agentsStatus else { return }
        dirty.insert(pane.paneId)
        guard flushWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.flushWork = nil
            self?.flushDirty()
        }
        flushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.outputCoalesce, execute: work)
    }

    func paneTitleChanged(_ pane: PaneView) { paneOutput(pane) }

    /// OSC 7501 payload (after "7501;"). Only root reports drive a pane.
    func paneReported(_ pane: PaneView, payload: ArraySlice<UInt8>) {
        guard let text = String(bytes: payload, encoding: .utf8),
              let status = ProgramStatus.parse(text), !status.isSubRecord else { return }
        if status.isClear || status.agentState == nil {
            reports[pane.paneId] = nil
        } else if let kind = pane.agentKind {
            reports[pane.paneId] = (kind, status)
        }
        dirty.insert(pane.paneId)
        flushDirty()
    }

    /// The user looked at this tab (selected it, or its window became key):
    /// a finished agent there is seen.
    func tabLooked(_ tab: TerminalWindowController) {
        var changed = false
        for pane in tab.allPanes() where tracker.markSeen(pane: pane.paneId) { changed = true }
        if changed { publish() }
    }

    func appBecameActive() {
        if let tab = app.keyHost()?.selectedTab { tabLooked(tab) }
    }

    /// Settings flipped `[agents] status`: off clears every indicator now.
    func configChanged() { evaluateAll() }

    // MARK: Evaluation

    func evaluateAll() {
        var live: Set<String> = []
        var agents: Set<String> = []
        for controller in app.controllers {
            for pane in controller.allPanes() {
                live.insert(pane.paneId)
                if pane.agentKind != nil || tracker.kind(of: pane.paneId) != nil {
                    agents.insert(pane.paneId)
                    evaluate(pane, in: controller)
                }
            }
        }
        detections.retain(only: agents)
        for id in tracker.trackedPanes where !live.contains(id) {
            tracker.remove(pane: id)
            reports[id] = nil
        }
        dirty.removeAll()
        // One list pass per tick: publish() already republished on a change.
        if !publish() { publishList() }
    }

    private func flushDirty() {
        guard !dirty.isEmpty else { return }
        let ids = dirty
        dirty.removeAll()
        for controller in app.controllers {
            for pane in controller.allPanes() where ids.contains(pane.paneId) {
                evaluate(pane, in: controller)
            }
        }
        publish()
    }

    private func evaluate(_ pane: PaneView, in controller: TerminalWindowController) {
        let kind = app.config.agentsStatus ? pane.agentKind : nil
        if let report = reports[pane.paneId], report.kind != kind { reports[pane.paneId] = nil }
        var detection: AgentDetection?
        if let kind {
            // Codex review 2026-12-27 §4: the screen text is built only when
            // the pane's row fingerprint or grid size moved.
            detection = reports[pane.paneId]?.status.detection
                ?? detections.detect(pane: pane.paneId, kind: kind, title: pane.paneTitle,
                                     screenKey: pane.screenChangeKey(), screen: { [self] in
                                         if ProbeSupport.isUIProbe { probeScreenReads[pane.paneId, default: 0] += 1 }
                                         return pane.liveScreenText()
                                     })
        }
        let looking = isLooking(controller)
        let now = ProcessInfo.processInfo.systemUptime
        if let alert = tracker.observe(pane: pane.paneId, kind: kind, detection: detection,
                                       looking: looking, now: now) {
            sink.alert(alert, tabName: controller.displayTitle, paneId: pane.paneId,
                       looking: looking, config: app.config)
        }
    }

    /// FR-62 "looking": memterm is active, the tab's window is the focused
    /// host and on screen, and the tab is selected. Probe runs are often not
    /// the active app (activation denied), so they skip the isActive term.
    func isLooking(_ tab: TerminalWindowController) -> Bool {
        guard let host = tab.host, host.selectedTab === tab,
              host === app.keyHost(), host.window?.isVisible == true else { return false }
        return NSApp.isActive || ProbeSupport.isUIProbe
    }

    // MARK: Output

    /// Returns whether any badge changed (the list was republished then).
    @discardableResult
    private func publish() -> Bool {
        var changedTabs: [TerminalWindowController] = []
        var anyChange = false
        var seen: Set<String> = []
        var tabBadges: [(workspaceId: String, badge: AgentBadge)] = []
        for controller in app.controllers {
            var tabChanged = false
            var tabStrongest = AgentBadge.none
            for pane in controller.allPanes() {
                seen.insert(pane.paneId)
                let badge = tracker.badge(of: pane.paneId)
                tabStrongest = max(tabStrongest, badge)
                if (shownBadges[pane.paneId] ?? .none) != badge {
                    shownBadges[pane.paneId] = badge == .none ? nil : badge
                    tabChanged = true
                }
            }
            if tabChanged { changedTabs.append(controller) }
            tabBadges.append((controller.workspaceId, tabStrongest))
        }
        for id in shownBadges.keys where !seen.contains(id) { shownBadges[id] = nil; anyChange = true }
        anyChange = anyChange || !changedTabs.isEmpty
        for tab in changedTabs { tab.host?.tabChanged(tab) }
        // Roll up once; repaint only the chips whose workspace value moved
        // (also catches a tab moved between workspaces, which changes no pane).
        let rolled = WorkspaceBadges.rollUp(tabBadges)
        let movedWorkspaces = WorkspaceBadges.changed(from: workspaceBadges, to: rolled)
        workspaceBadges = rolled
        if !movedWorkspaces.isEmpty {
            probeBadgeFanOuts += 1
            for host in app.hosts { host.refreshAgentBadges(movedWorkspaces) }
        }
        if anyChange { publishList() }
        let dock = app.config.agentsDockBadge ? tracker.needsYouCount : 0
        if dock != shownDock {
            shownDock = dock
            sink.setDockBadge(dock)
        }
        return anyChange
    }

    func badge(forPane paneId: String) -> AgentBadge { tracker.badge(of: paneId) }

    func badge(forTab tab: TerminalWindowController) -> AgentBadge {
        AgentBadge.strongest(tab.allPanes().map { tracker.badge(of: $0.paneId) })
    }

    /// Workspace chip: blocked or done anywhere in the workspace. Working
    /// is left to the chip's existing output pulse.
    func badge(forWorkspace id: String) -> AgentBadge { workspaceBadges[id] ?? .none }

    // MARK: - Agents list (sidebar section + Window ▸ Agents)

    private var shownList: AgentList.Published?

    /// Every agent pane across workspaces, needs-you first.
    func listEntries() -> [AgentListEntry] {
        // With agent status off nothing is tracked, so every agent would
        // read "idle": list nothing rather than a wrong state.
        guard app.config.agentsStatus else { return [] }
        var found: [(TerminalWindowController, PaneView, AgentKind)] = []
        for controller in app.controllers {
            for pane in controller.allPanes() {
                if let kind = pane.agentKind ?? tracker.kind(of: pane.paneId) {
                    found.append((controller, pane, kind))
                }
            }
        }
        // Workspace names only when there is something to list (the 1 s tick
        // must not query the store for nothing).
        guard !found.isEmpty else { return [] }
        let workspaces = app.memory?.store.listWorkspaces() ?? []
        var order: [String: (Int, String)] = [:]
        for (index, row) in workspaces.enumerated() { order[row.id] = (index, row.name) }
        let entries = found.map { controller, pane, kind -> AgentListEntry in
            let (workspaceOrder, workspaceName) = order[controller.workspaceId] ?? (Int.max, "")
            return AgentListEntry(paneId: pane.paneId, kind: kind,
                                  badge: tracker.badge(of: pane.paneId),
                                  label: AgentList.listLabel(controller.displayTitle),
                                  workspaceName: workspaceName,
                                  workspaceOrder: workspaceOrder,
                                  tabOrder: controller.host?.tabs.firstIndex { $0 === controller } ?? 0,
                                  host: pane.agentHost)
        }
        return AgentList.ordered(entries)
    }

    /// The list as last published (a new window starts from it).
    var currentList: [AgentListEntry] { shownList?.entries ?? [] }

    /// Pushes the list to every host and rebuilds Window ▸ Agents, only when
    /// it changed (agents start/stop, states move, tabs rename).
    func publishList() {
        let entries = listEntries()
        let published = AgentList.Published(entries: entries, statusOn: app.config.agentsStatus,
                                            messagingOn: app.agentMail.isRunning)
        guard published != shownList else { return }
        shownList = published
        for host in app.hosts { host.refreshAgentList(entries) }
        let menu = app.agentsMenu
        menu.removeAllItems()
        if entries.isEmpty {
            let none = NSMenuItem(title: AgentList.emptyMenuTitle(statusOn: published.statusOn),
                                  action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        // Spec 2026-12-14: one section per host (this Mac first), each
        // agent still one click away.
        for group in AgentList.byHost(entries) {
            menu.addItem(NSMenuItem.sectionHeader(title: AgentList.hostTitle(group.host)))
            for entry in group.entries {
                let item = NSMenuItem(title: AgentList.menuTitle(entry),
                                      action: #selector(MemtermAppDelegate.revealAgentItem(_:)),
                                      keyEquivalent: "")
                item.target = app
                item.representedObject = entry.paneId
                menu.addItem(item)
            }
        }
        // FR-66: messaging controls. A running shell is never enrolled in
        // place; a new tab is the way to get one that is.
        menu.addItem(.separator())
        if published.messagingOn {
            let newTab = NSMenuItem(title: "New Tab with Messaging",
                                    action: #selector(MemtermAppDelegate.newWindowForTab(_:)), keyEquivalent: "")
            newTab.target = app
            menu.addItem(newTab)
            let pause = NSMenuItem(title: "Pause Agent Messaging",
                                   action: #selector(MemtermAppDelegate.toggleAgentMessaging(_:)), keyEquivalent: "")
            pause.target = app
            menu.addItem(pause)
        } else {
            let on = NSMenuItem(title: "Turn On Agent Messaging",
                                action: #selector(MemtermAppDelegate.toggleAgentMessaging(_:)), keyEquivalent: "")
            on.target = app
            menu.addItem(on)
        }
    }

    /// Notification click: bring the pane forward (workspace → window → tab → pane).
    func reveal(paneId: String) {
        guard let tab = app.controllers.first(where: { c in
            c.allPanes().contains { $0.paneId == paneId }
        }), let pane = tab.allPanes().first(where: { $0.paneId == paneId }) else { return }
        if tab.workspaceId != app.activeWorkspaceId { app.switchToWorkspace(tab.workspaceId) }
        guard let host = tab.host else { return }
        host.select(tab)
        host.focusWindow()
        host.window?.makeFirstResponder(pane)
        NSApp.activate(ignoringOtherApps: true)
        tabLooked(tab)
    }
}
