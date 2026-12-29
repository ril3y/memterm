import AppKit
import MemtermCore

// Hosts, first slice (founder ask 2026-12-07; spec 2026-12-04): Shell ▸ New
// Hosts Tab… opens a tab on a memterm-owned SSH connection to an enrolled
// host. Every pane on that host shares the connection, and so does pasting
// an image (PaneView copies it over and pastes the host-side path). The
// helper, session memory, reconnect and second-Mac import come later.
extension MemtermAppDelegate {

    /// Private, short (Unix socket paths must fit 104 bytes): one control
    /// socket per enrolled host lives here.
    static var hostControlDirectory: String {
        // Short on purpose: a socket path must fit 104 bytes with its
        // generation suffix and OpenSSH's temporary name.
        (NSTemporaryDirectory() as NSString).appendingPathComponent("mt")
    }

    /// The enrolled host a workspace lives on (nil: this Mac, or a host that
    /// was removed).
    func hostEnrollment(forWorkspace id: String) -> HostEnrollmentRow? {
        guard let store = memory?.store,
              let host = store.listWorkspaces().first(where: { $0.id == id })?.hostEnrollmentId else { return nil }
        return store.hostEnrollments().first { $0.id == host }
    }

    func hostConnectionForWorkspace(_ id: String) -> HostConnection? {
        hostEnrollment(forWorkspace: id).flatMap { hostConnection(for: $0) }
    }

    /// This launch's own token: two memterm copies restoring the same saved
    /// pane never share a wake folder.
    static let launchToken = String(UUID().uuidString.prefix(8)).lowercased()

    /// A Hosts pane wrapper's private wake folder: one per pane and launch,
    /// a real directory owned by this user with mode 0700 (checked before
    /// use). nil if that can't be guaranteed; the pane then waits for Return.
    func hostWakeDirectory(paneId: String) -> String? {
        let safe = String(paneId.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }.prefix(64))
        let path = (Self.hostControlDirectory as NSString)
            .appendingPathComponent("panes/\(Self.launchToken)-\(getpid())/" + safe)
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid(),
              chmod(path, 0o700) == 0 else { return nil }
        return path
    }

    /// nil, after telling the person why, when the private socket folder
    /// can't be made or the socket path would not fit (104 bytes).
    func hostConnection(for enrollment: HostEnrollmentRow, quiet: Bool = false) -> HostConnection? {
        let directory = Self.hostControlDirectory
        let manager = FileManager.default
        // Validate before touching it: it must be a real directory (not a
        // symlink) owned by this user; only then is its mode tightened.
        if !manager.fileExists(atPath: directory) {
            try? manager.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                         attributes: [.posixPermissions: 0o700])
        }
        var info = stat()
        guard lstat(directory, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid(),
              chmod(directory, 0o700) == 0 else {
            if !quiet { hostConnectionFailed("memterm couldn't prepare its private connection folder (\(directory)).") }
            return nil
        }
        let path = HostConnection.controlPath(directory: directory, enrollmentId: enrollment.id)
        // Budget the real socket: base + "-<16 hex>" + OpenSSH's temporary suffix.
        guard HostConnection(enrollment: enrollment, controlPath: path).longestSocketPath < 104 else {
            if !quiet { hostConnectionFailed("The connection socket path is too long for macOS (\(path)).") }
            return nil
        }
        return HostConnection(enrollment: enrollment, controlPath: path)
    }

    private func hostConnectionFailed(_ detail: String) {
        let alert = NSAlert()
        alert.messageText = "Couldn't open a Hosts tab"
        alert.informativeText = detail
        alert.runModal()
    }

    /// Pick a saved host, or type a new one (`user@host`, `user@host:port`,
    /// or an SSH alias). Adding one only records it; nothing connects until
    /// the tab opens, and the login happens in that tab.
    @objc func newHostsTab(_ sender: Any?) {
        guard let store = memory?.store else { return }
        let saved = store.hostEnrollments()
        let alert = NSAlert()
        alert.messageText = "New Hosts Tab"
        alert.informativeText = "Choose a host, or type a new one: user@host, user@host:port, or an SSH alias."
        let field = NSComboBox(frame: NSRect(x: 0, y: 0, width: 300, height: 26))
        field.completes = true
        field.addItems(withObjectValues: saved.map(\.label))
        if let first = saved.first { field.stringValue = first.label }
        alert.accessoryView = field
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let typed = field.stringValue.trimmingCharacters(in: .whitespaces)
        if let existing = saved.first(where: { $0.label == typed }) {
            openHostsTab(existing)
            return
        }
        guard let endpoint = HostEndpoint.parse(typed) else {
            let error = NSAlert()
            error.messageText = "That isn't a host memterm can open"
            error.informativeText = "Use user@host, user@host:port, or an SSH alias from ~/.ssh/config."
            error.runModal()
            return
        }
        let label = endpoint.alias
            ?? (endpoint.user.isEmpty ? endpoint.hostname : "\(endpoint.user)@\(endpoint.hostname)")
            + (endpoint.port == 0 ? "" : ":\(endpoint.port)")
        let enrollment = HostEnrollmentRow(id: UUID().uuidString, label: label, user: endpoint.user,
                                           hostname: endpoint.hostname, port: endpoint.port,
                                           sshAlias: endpoint.alias, storeRoot: "~/.memterm", storeId: nil,
                                           reconnectPaused: false)
        store.upsertHostEnrollment(enrollment)
        openHostsTab(enrollment)
    }

    @discardableResult
    func openHostsTab(_ enrollment: HostEnrollmentRow) -> TerminalWindowController? {
        guard let connection = hostConnection(for: enrollment) else { return nil }
        let controller = TerminalWindowController(
            app: self, workspaceId: keyHost()?.workspaceId ?? activeWorkspaceId,
            initialHost: connection)
        controller.customTitle = enrollment.label
        adoptNewTab(controller)
        return controller
    }
}

// MARK: - Reopen a typed SSH session as a Hosts tab (spec "Reopen a typed SSH session")

/// The inline offer on a pane running a plain `ssh host`: nothing connects
/// on detection; clicking opens a new Hosts tab beside this one (the
/// original stays as it is), ✕ silences it for this ssh process.
final class HostsOfferChip: NSView {
    var onOpen: (() -> Void)?
    var onDismiss: (() -> Void)?
    private let open = NSButton()
    private let close = NSButton()

    convenience init(account: String) {
        self.init(title: "Reopen as a Hosts tab", symbol: "server.rack",
                  tooltip: "Open a new connection to \(account). Your current terminal stays open beside it.")
    }

    init(title: String, symbol: String, tooltip: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.92).cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
        layer?.borderWidth = 1
        open.title = title
        open.bezelStyle = .inline
        open.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        open.imagePosition = .imageLeading
        open.toolTip = tooltip
        open.target = self
        open.action = #selector(openTapped)
        close.isBordered = false
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Dismiss")
        close.contentTintColor = .secondaryLabelColor
        close.target = self
        close.action = #selector(closeTapped)
        let stack = NSStackView(views: [open, close])
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func openTapped() { onOpen?() }
    @objc private func closeTapped() { onDismiss?() }
}

extension MemtermAppDelegate {
    /// Saved hosts with exactly these fields (more than one: ambiguous, so
    /// no offer is made).
    func hostsEnrollmentMatches(_ endpoint: HostEndpoint) -> [HostEnrollmentRow] {
        (memory?.store.hostEnrollments() ?? []).filter {
            endpoint.isSameHost(user: $0.user, hostname: $0.hostname, port: $0.port, alias: $0.sshAlias)
        }
    }

    /// The enrollment for this destination: an existing one with exactly
    /// these fields, or a new one (clicking the offer is the consent to add it).
    func enrollment(for endpoint: HostEndpoint) -> HostEnrollmentRow? {
        guard let store = memory?.store else { return nil }
        let matches = hostsEnrollmentMatches(endpoint)
        if matches.count == 1 { return matches[0] }
        guard matches.isEmpty else { return nil }
        let label = endpoint.alias
            ?? (endpoint.user.isEmpty ? endpoint.hostname : "\(endpoint.user)@\(endpoint.hostname)")
            + (endpoint.port == 0 ? "" : ":\(endpoint.port)")
        let row = HostEnrollmentRow(id: UUID().uuidString, label: label, user: endpoint.user,
                                    hostname: endpoint.hostname, port: endpoint.port, sshAlias: endpoint.alias,
                                    storeRoot: "~/.memterm", storeId: nil, reconnectPaused: false)
        store.upsertHostEnrollment(row)
        return row
    }

    /// Reopen as a Hosts tab (founder decisions 2026-12-07; Codex review 4):
    /// the Hosts session opens in its own temporary tab beside the source,
    /// where the person sees it connect (and logs in if asked). A button in
    /// that tab, "Replace the original pane", moves it into the source
    /// pane's exact place and the live original to an adjacent "Original
    /// SSH" tab. Closing the temporary tab abandons it and changes nothing.
    /// memterm can't yet prove on its own that the new channel reached a
    /// shell (the helper's per-pane receipt will), so the person confirms.
    func reopenAsHostsTab(_ endpoint: HostEndpoint, from source: PaneView, sourceIdentity: String) {
        // Already pending: go to that tab and bring its Replace button back.
        if let pending = source.hostsReopenLogin, controllers.contains(where: { $0 === pending }) {
            pending.host?.select(pending, revealing: true)
            pending.allPanes().first?.restoreReplaceOriginal()
            return
        }
        guard let enrollment = enrollment(for: endpoint),
              let connection = hostConnection(for: enrollment),
              let host = hosts.first(where: { $0.tab(containing: source) != nil }),
              let sourceTab = host.tab(containing: source) else { return }
        let login = TerminalWindowController(app: self, workspaceId: sourceTab.workspaceId, initialHost: connection)
        guard let pane = login.allPanes().first else { return }
        source.hostsReopenLogin = login
        login.customTitle = "Connecting to \(enrollment.label)"
        adoptTab(login, into: host, after: sourceTab)
        host.select(login, revealing: true)
        let job = ReopenJob(endpoint: endpoint, enrollment: enrollment, connection: connection,
                            sourceIdentity: sourceIdentity)
        pane.showReplaceOriginal(label: enrollment.label) { [weak self, weak source, weak pane, weak login] in
            guard let self, let source, let pane, let login else { return }
            self.commitReopen(job, pane: pane, loginTab: login, source: source)
        }
    }

    struct ReopenJob {
        let endpoint: HostEndpoint
        let enrollment: HostEnrollmentRow
        let connection: HostConnection
        let sourceIdentity: String
    }

    private func commitReopen(_ job: ReopenJob, pane: PaneView, loginTab: TerminalWindowController, source: PaneView) {
        // A split temporary tab: moving one pane out of it is declined, so
        // every session stays exactly where it is (Codex review 5).
        if loginTab.allPanes().count != 1 {
            let alert = NSAlert()
            alert.messageText = "Close the extra panes first"
            alert.informativeText = "This tab has been split. Close the other panes in it, then click Replace again."
            if let window = loginTab.window { alert.beginSheetModal(for: window) } else { alert.runModal() }
            return
        }
        // At a "press Enter to reconnect" prompt there is no session to move.
        guard pane.hostSessionIdentity() != nil else {
            NSSound.beep()
            return
        }
        let live = source.liveHostsOfferCandidate()
        guard pane.process?.running == true, loginTab.allPanes().contains(where: { $0 === pane }),
              live?.identity == job.sourceIdentity, live?.endpoint == job.endpoint,
              memory?.store.hostEnrollments().contains(where: { $0 == job.enrollment }) == true,
              let host = hosts.first(where: { $0.tab(containing: source) != nil }),
              let tab = host.tab(containing: source) else {
            // The original changed (exited, or another ssh): keep both as they are.
            NSSound.beep()
            pane.hideReplaceOriginal()
            source.hostsReopenLogin = nil
            return
        }
        pane.hideReplaceOriginal()
        guard tab.swap(source, with: pane) else { NSSound.beep(); return }
        // The temporary tab only goes if moving its pane emptied it (the
        // person may have split it meanwhile).
        discardEmptyTab(loginTab)
        source.hostsReopenLogin = nil
        // Done: the original's own chip has nothing left to offer.
        source.dismissedHostsOffer = job.sourceIdentity
        source.setHostsOffer(source.hostsOffer)
        let original = TerminalWindowController(app: self, workspaceId: tab.workspaceId, adoptedPane: source)
        original.customTitle = "Original SSH"
        adoptTab(original, into: host, after: tab)
        host.select(tab, revealing: true)
        // Founder 2026-12-07: two tabs to one host is clutter. Offer to close
        // the original (never silently: something may still run in it).
        let alert = NSAlert()
        alert.messageText = "Close the original \(job.enrollment.label) session?"
        alert.informativeText = "Anything still running in it will stop. Its scrollback stays in Timeline like any closed tab."
        // Keep is the default: Return never closes a session.
        alert.addButton(withTitle: "Keep It in a Tab")
        alert.addButton(withTitle: "Close It")
        // Return keeps it; Close has no key equivalent (Escape can't close it).
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[1].keyEquivalent = ""
        let decide: (NSApplication.ModalResponse) -> Void = { [weak original, weak source] response in
            guard response == .alertSecondButtonReturn, let original, let source,
                  original.allPanes().contains(where: { $0 === source }) else { return }
            // Only the same ssh process the person agreed to close: if it
            // ended (or something else runs there now), leave the tab be.
            let live = source.liveHostsOfferCandidate()
            guard live?.identity == job.sourceIdentity, live?.endpoint == job.endpoint else { NSSound.beep(); return }
            original.close(pane: source)
        }
        if let window = tab.window { alert.beginSheetModal(for: window, completionHandler: decide) } else { decide(alert.runModal()) }
    }

    /// Whether a generation (by default the current one) answers; never prompts.
    nonisolated static func connectionAnswers(_ connection: HostConnection,
                                              generation chosen: HostConnection.Generation? = nil) -> Bool {
        guard let generation = chosen ?? connection.currentGeneration() else { return false }
        let outcome = BoundedProcess.run(executable: "/usr/bin/ssh", arguments: connection.checkArguments(generation),
                                         input: Data(), deadline: 5, outputLimit: 4096)
        return outcome.succeeded
    }

}


// MARK: - Hosts sidebar: connect, new workspace on a host, remove (2026-12-07)

/// One connection attempt per host (Codex sidebar review): one pane logs in,
/// the others wait and only join once that connection answers. The header's
/// state comes from here, never from drawing.
final class HostConnectCoordinator {
    enum Status: Equatable { case idle, connecting, connected }
    static let shared = HostConnectCoordinator()
    private(set) var status: [String: Status] = [:]
    private var leaders: [String: WeakPane] = [:]
    /// The latest read-only storage check per host (helper slice 1).
    private(set) var reports: [String: HostStorageReport] = [:]
    private var reportRuns: [String: UUID] = [:]
    /// Which generation each current report describes, and which one a
    /// run still in flight was asked to measure.
    private(set) var reportGenerations: [String: String] = [:]
    private var reportRequested: [String: String] = [:]

    func beginReport(_ id: String, generation: String?) -> UUID {
        let token = UUID()
        reportRuns[id] = token
        reportRequested[id] = generation
        return token
    }

    /// Applied only if it is still the current run, the host is connected,
    /// and the generation it measured is still the current one.
    func finishReport(_ id: String, token: UUID, generation: String?, current: String?, report: HostStorageReport) {
        guard reportRuns[id] == token, status[id] == .connected, generation == current else { return }
        reports[id] = report
        reportGenerations[id] = generation
        reportRequested[id] = nil
        onChange?()
    }

    /// A newer generation took over: the report becomes historical and a new
    /// check is due.
    func generationChanged(_ id: String, to current: String?) -> Bool {
        // A completed report, or a run still measuring an older generation.
        guard let measured = reportGenerations[id] ?? reportRequested[id], measured != current else { return false }
        reportGenerations[id] = nil
        reportRequested[id] = nil
        reportRuns[id] = nil
        if let report = reports[id], report.historicalSince == nil {
            reports[id] = report.historical(since: Date().formatted(date: .abbreviated, time: .shortened))
        }
        onChange?()
        return true
    }
    /// Called once each time a host turns connected.
    var onConnected: ((String) -> Void)?
    /// The attempt the leader was woken for (nil: a login it started itself).
    private(set) var leaderAttempt: [String: String] = [:]
    /// The current Connect operation per host. Parking, removing or a newer
    /// click replaces it; work that finds a different token stops.
    private var operations: [String: UUID] = [:]
    var onChange: (() -> Void)?

    final class WeakPane { weak var pane: PaneView?; init(_ pane: PaneView) { self.pane = pane } }

    func begin(_ id: String) -> UUID {
        let token = UUID()
        operations[id] = token
        return token
    }

    func isCurrent(_ id: String, _ token: UUID) -> Bool { operations[id] == token }

    func invalidate(_ id: String) {
        operations[id] = nil
        if status[id] == .connecting { set(id, .idle) }
    }

    func invalidateAll() { for id in Array(operations.keys) { invalidate(id) } }

    func set(_ id: String, _ value: Status, leader: PaneView? = nil, attempt: String? = nil) {
        guard status[id] != value || leader != nil else { return }
        let became = value == .connected && status[id] != .connected
        let lost = value != .connected && status[id] == .connected
        status[id] = value
        if lost {
            // That connection's check is over; its last report stays, marked.
            reportRuns[id] = nil
            if let report = reports[id], report.historicalSince == nil {
                reports[id] = report.historical(since: Date().formatted(date: .abbreviated, time: .shortened))
            }
        }
        if became { onConnected?(id) }
        leaders[id] = leader.map(WeakPane.init)
        leaderAttempt[id] = attempt
        onChange?()
    }

    func leader(_ id: String) -> PaneView? { leaders[id]?.pane }

    /// Keeps the header dots honest: every 15 s, each host with open Hosts
    /// panes is checked (off the main thread, bounded); none open is idle.
    func startRefreshing(_ app: MemtermAppDelegate) {
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self, weak app] _ in
            guard let self, let app else { return }
            for enrollment in app.memory?.store.hostEnrollments() ?? [] {
                guard self.status[enrollment.id] != .connecting else { continue }
                guard !app.liveHostsPanes(enrollmentId: enrollment.id).isEmpty,
                      let connection = app.hostConnection(for: enrollment, quiet: true) else {
                    self.set(enrollment.id, .idle)
                    continue
                }
                Task.detached(priority: .utility) {
                    let up = MemtermAppDelegate.connectionAnswers(connection)
                    await MainActor.run {
                        // Still enrolled, still with open sessions, not mid-connect.
                        guard self.status[enrollment.id] != .connecting,
                              app.memory?.store.hostEnrollments().contains(where: { $0.id == enrollment.id }) == true,
                              !app.liveHostsPanes(enrollmentId: enrollment.id).isEmpty else { return }
                        self.set(enrollment.id, up ? .connected : .idle)
                        if up, self.generationChanged(enrollment.id, to: connection.currentGeneration()?.id) {
                            app.checkHostStorage(enrollment.id)
                        }
                    }
                }
            }
        }
    }
}

extension MemtermAppDelegate {
    /// Live Hosts panes on this host, in workspaces that aren't parked.
    func liveHostsPanes(enrollmentId: String) -> [(tab: TerminalWindowController, pane: PaneView)] {
        let parked = Set((memory?.store.listWorkspaces() ?? []).filter(\.isParked).map(\.id))
        return controllers.filter { !parked.contains($0.workspaceId) }.flatMap { tab in
            tab.allPanes().filter { $0.hostConnection?.enrollment.id == enrollmentId }.map { (tab, $0) }
        }
    }

    func focus(_ pane: PaneView, in tab: TerminalWindowController) {
        if tab.workspaceId != activeWorkspaceId { switchToWorkspace(tab.workspaceId) }
        tab.host?.select(tab, revealing: true)
        tab.window?.makeFirstResponder(pane)
    }

    /// Clicking a host: connect it and bring back its sessions (Codex
    /// sidebar reviews). Its non-parked workspaces are brought back in the
    /// background if they aren't open yet; parked ones are never touched.
    /// Waiting Hosts panes (memterm's own connect prompt) are woken by a
    /// one-use local request, never by typing. If the shared connection is
    /// down, one pane logs in (shown) and the rest join after; a login
    /// already running by hand leads instead. Every step after a wait
    /// re-checks that this is still the current Connect for the host and
    /// that each pane is still open, on this host and not parked.
    func connectHost(_ enrollment: HostEnrollmentRow) {
        let coordinator = HostConnectCoordinator.shared
        if coordinator.status[enrollment.id] == .connecting, let leader = coordinator.leader(enrollment.id),
           let tab = controllers.first(where: { $0.allPanes().contains { $0 === leader } }), !isParked(tab.workspaceId) {
            focus(leader, in: tab)
            return
        }
        let all = memory?.store.listWorkspaces() ?? []
        let workspaces = all.filter { $0.hostEnrollmentId == enrollment.id }
        // Its sessions count wherever they are: a Reopen'd or Shell-opened
        // Hosts tab can sit in a This Mac workspace, open or only saved.
        // (Bringing such a workspace back in the background also starts its
        // local tabs, hidden, exactly as switching to it later would.)
        let holding = Set(memory?.store.workspacesWithHostSessions(enrollmentId: enrollment.id) ?? [])
        let open = all.filter { !$0.isParked && ($0.hostEnrollmentId == enrollment.id || holding.contains($0.id)) }
        guard !open.isEmpty || !liveHostsPanes(enrollmentId: enrollment.id).isEmpty else {
            offerParkedOrNew(enrollment, parked: workspaces)
            return
        }
        let token = coordinator.begin(enrollment.id)
        for workspace in open where workspace.id != activeWorkspaceId
            && !controllers.contains(where: { $0.workspaceId == workspace.id }) {
            materializeHidden(workspace.id)
        }
        guard let connection = hostConnection(for: enrollment) else {
            hostRestores.cancel(enrollment.id)
            return
        }
        Task { @MainActor [weak self] in
            // Let restored wrappers start and publish their waiting attempts.
            for _ in 0..<25 {
                guard let self, coordinator.isCurrent(enrollment.id, token) else { return }
                let panes = self.liveHostsPanes(enrollmentId: enrollment.id)
                if !panes.isEmpty, panes.allSatisfy({ $0.pane.hostWaitingAttempt != nil || $0.pane.hostSessionIdentity() != nil }) { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            let up = await Task.detached(operation: { Self.connectionAnswers(connection) }).value
            guard let self, coordinator.isCurrent(enrollment.id, token) else { return }
            let panes = self.liveHostsPanes(enrollmentId: enrollment.id)
            if up {
                self.wakeWaiting(enrollment.id, mode: .follower)
                coordinator.set(enrollment.id, .connected)
                if let first = panes.first(where: { $0.tab.workspaceId == self.activeWorkspaceId }) ?? panes.first {
                    self.focus(first.pane, in: first.tab)
                }
                return
            }
            // A login already under way (opened by hand) leads.
            if let running = panes.first(where: { $0.pane.hostSessionIdentity() != nil }) {
                coordinator.set(enrollment.id, .connecting, leader: running.pane)
                self.focus(running.pane, in: running.tab)
                self.followLeader(enrollment, connection: connection, token: token)
                return
            }
            let waiting = panes.filter { $0.pane.hostWaitingAttempt != nil }
            guard let leader = waiting.first(where: { $0.tab.workspaceId == self.activeWorkspaceId }) ?? waiting.first,
                  let attempt = self.wake(leader.pane, enrollmentId: enrollment.id, mode: .leader) else {
                if let first = panes.first { self.focus(first.pane, in: first.tab) }
                self.hostRestores.cancel(enrollment.id)  // nothing to log in with
                return
            }
            coordinator.set(enrollment.id, .connecting, leader: leader.pane, attempt: attempt)
            self.focus(leader.pane, in: leader.tab)
            self.followLeader(enrollment, connection: connection, token: token)
        }
    }

    private func isParked(_ workspaceId: String) -> Bool {
        memory?.store.listWorkspaces().first(where: { $0.id == workspaceId })?.isParked ?? true
    }

    /// A host whose workspaces are all parked (or that has none): ask, and
    /// never unpark on a plain click.
    private func offerParkedOrNew(_ enrollment: HostEnrollmentRow, parked: [WorkspaceRow]) {
        guard let first = parked.first else {
            newWorkspace(onHost: enrollment)
            return
        }
        let alert = NSAlert()
        alert.messageText = "\(enrollment.label)'s workspaces are all parked"
        alert.informativeText = "Reopen one, or start a new workspace on \(enrollment.label)."
        alert.addButton(withTitle: "Reopen “\(first.name)”")
        alert.addButton(withTitle: "New Workspace")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            // The person chose this one: reopen it and carry on connecting.
            switchToWorkspace(first.id)
            connectHost(enrollment)
        case .alertSecondButtonReturn: newWorkspace(onHost: enrollment)
        default:
            // Cancel: a Restore asked for with this connect is dropped too.
            hostRestores.cancel(enrollment.id)
        }
    }

    /// Restores a saved workspace's tabs without showing it (its windows
    /// stay hidden, like any non-active workspace's).
    func materializeHidden(_ workspaceId: String) {
        guard let engine = memory else { return }
        let stored = engine.store.loadState(workspaceId: workspaceId)
        guard !stored.isEmpty else { return }
        restoreWindows(stored, workspaceId: workspaceId, presenting: false)
        materializedWorkspaceIds.insert(workspaceId)
    }

    /// One wake, re-checked at the moment: the pane is open, still a Hosts
    /// pane on this host, its workspace isn't parked, and it is waiting now.
    /// Returns the attempt it woke (nil: not woken). `attempt`, when given,
    /// must still be the pane's current one.
    @discardableResult
    func wake(_ pane: PaneView, enrollmentId: String, mode: HostConnection.WakeMode, attempt expected: String? = nil) -> String? {
        guard pane.hostConnection?.enrollment.id == enrollmentId,
              let tab = controllers.first(where: { $0.allPanes().contains { $0 === pane } }),
              !isParked(tab.workspaceId),
              let dir = pane.hostWakeDirectory, let attempt = pane.hostWaitingAttempt,
              expected == nil || expected == attempt,
              HostConnection.requestWake(directory: dir, attempt: attempt, mode: mode) else { return nil }
        return attempt
    }

    func wakeWaiting(_ enrollmentId: String, mode: HostConnection.WakeMode) {
        for entry in liveHostsPanes(enrollmentId: enrollmentId) { wake(entry.pane, enrollmentId: enrollmentId, mode: mode) }
    }

    /// Waits (up to five minutes) for the logging-in pane's connection to
    /// answer, then lets the others join. If that pane closes or goes back
    /// to waiting (a failed or cancelled login), or this Connect is replaced,
    /// it stops: no second prompt is started on anyone's behalf.
    private func followLeader(_ enrollment: HostEnrollmentRow, connection: HostConnection, token: UUID) {
        let coordinator = HostConnectCoordinator.shared
        /// The leader is still logging in: open, on this host, and either
        /// running its ssh or still holding the very wake it was sent (not
        /// yet consumed). A *new* waiting attempt means the login ended.
        func leaderStillLoggingIn() -> PaneView? {
            guard let leader = coordinator.leader(enrollment.id), leader.process?.running == true,
                  leader.hostConnection?.enrollment.id == enrollment.id,
                  controllers.contains(where: { $0.allPanes().contains { $0 === leader } }) else { return nil }
            let waiting = leader.hostWaitingAttempt
            if waiting == nil { return leader }
            return waiting == coordinator.leaderAttempt[enrollment.id] ? leader : nil
        }
        Task { @MainActor [weak self] in
            let deadline = Date().addingTimeInterval(300)
            while Date() < deadline, coordinator.isCurrent(enrollment.id, token) {
                guard leaderStillLoggingIn() != nil else { break }
                let up = await Task.detached(operation: { Self.connectionAnswers(connection) }).value
                // Re-check the exact leader after the wait, not just the token.
                guard coordinator.isCurrent(enrollment.id, token), leaderStillLoggingIn() != nil else { break }
                if up {
                    self?.wakeWaiting(enrollment.id, mode: .follower)
                    coordinator.set(enrollment.id, .connected)
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            if coordinator.isCurrent(enrollment.id, token) {
                coordinator.invalidate(enrollment.id)
                // The login this Restore rode on failed or was abandoned.
                self?.hostRestores.cancel(enrollment.id)
            }
        }
    }

    /// The + menu and a host's menu: a new workspace that lives on the host.
    func newWorkspace(onHost enrollment: HostEnrollmentRow) {
        let count = (memory?.store.listWorkspaces() ?? []).filter { $0.hostEnrollmentId == enrollment.id }.count
        promptForText(title: "New Workspace on \(enrollment.label)", message: "Name the new workspace:",
                      initial: count == 0 ? enrollment.label : "\(enrollment.label) \(count + 1)", verb: "Create") { [weak self] name in
            // The host may have been removed while the sheet was open.
            guard let self, self.memory?.store.hostEnrollments().contains(where: { $0.id == enrollment.id }) == true,
                  let id = self.createWorkspace(named: name, hostEnrollmentId: enrollment.id) else { return }
            self.switchToWorkspace(id)
        }
    }

    /// Remove Host: its workspaces stay and move to This Mac. Open sessions
    /// keep running under their own names until closed (nothing turns a live
    /// remote session into a local one), lose Hosts actions now, and restore
    /// as local shells next time. Nothing on the host is deleted.
    func removeHost(_ enrollment: HostEnrollmentRow) {
        let open = controllers.flatMap { $0.allPanes() }.filter { $0.hostConnection?.enrollment.id == enrollment.id }
        let alert = NSAlert()
        alert.messageText = "Remove \(enrollment.label)?"
        alert.informativeText = "Its workspaces move to This Mac. "
            + (open.isEmpty ? "" : "\(open.count) open session\(open.count == 1 ? "" : "s") keep running until you close them, then come back as local shells. ")
            + "Nothing on \(enrollment.label) is deleted."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Remove")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        HostConnectCoordinator.shared.invalidate(enrollment.id)
        for pane in controllers.flatMap({ $0.allPanes() })
            where pane.hostConnection?.enrollment.id == enrollment.id || pane.hostSlotEnrollmentId == enrollment.id {
            pane.hostConnection = nil
            pane.hostSlotEnrollmentId = nil
        }
        memory?.store.removeHostEnrollment(enrollment.id)
        HostConnectCoordinator.shared.set(enrollment.id, .idle)
        memory?.scheduleTopologySave()
        rebuildWorkspaceMenu()
    }

    /// Add Host… from the + menu: record it and open its first workspace.
    @objc func addHostAction(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Add Host"
        alert.informativeText = "user@host, user@host:port, or an SSH alias. memterm only records it; you log in when it connects."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let endpoint = HostEndpoint.parse(field.stringValue), let enrollment = enrollment(for: endpoint) else {
            NSSound.beep()
            return
        }
        connectHost(enrollment)
    }
}


// MARK: - Helper slice 1: a read-only storage check (2026-12-07)

extension MemtermAppDelegate {
    /// One helper request over the shared connection: the request written
    /// on its own thread, stdout and stderr read as they arrive (capped),
    /// everything under one deadline; a stuck ssh is terminated, then
    /// killed. Only a clean exit with a strict framed reply counts.
    nonisolated static func runInlineHelper(_ request: HostHelperRequest, connection: HostConnection,
                                            generation: HostConnection.Generation) -> HostHelperResponse? {
        guard let input = try? request.encode() else { return nil }
        let outcome = BoundedProcess.run(executable: "/usr/bin/ssh", arguments: connection.inlineHelperArguments(generation),
                                         input: input, deadline: 20, outputLimit: HostHelperResponse.maxBytes)
        guard outcome.succeeded else { return nil }
        return try? HostHelperResponse.parse(outcome.stdout)
    }

    /// Who the host is and what survives a reboot there: the store and the
    /// default Codex and Claude session folders, each as actually measured.
    /// Read-only; nothing is installed. Each run has a token: only the
    /// current run (this connection) updates the screen.
    func checkHostStorage(_ enrollmentId: String) {
        guard let enrollment = memory?.store.hostEnrollments().first(where: { $0.id == enrollmentId }),
              let connection = hostConnection(for: enrollment, quiet: true) else { return }
        let token = HostConnectCoordinator.shared.beginReport(enrollmentId, generation: connection.currentGeneration()?.id)
        Task.detached(priority: .utility) {
            var entries: [HostStorageReport.Entry] = []
            // Every call of one check rides the same generation.
            let measured = connection.currentGeneration()
            if let generation = measured,
               let hello = Self.runInlineHelper(HostHelperRequest(op: "hello"), connection: connection, generation: generation),
               let home = hello.value("home"), home.hasPrefix("/"), !home.contains("\n") {
                let root = enrollment.storeRoot == "~" ? home
                    : enrollment.storeRoot.hasPrefix("~/") ? home + "/" + enrollment.storeRoot.dropFirst(2) : enrollment.storeRoot
                for (label, path) in [("Hosts store", root),
                                      ("Codex sessions (default location)", home + "/.codex/sessions"),
                                      ("Claude sessions (default location)", home + "/.claude/projects")] {
                    if let r = Self.runInlineHelper(HostHelperRequest(op: "storage", fields: [("path", path)]),
                                                    connection: connection, generation: generation) {
                        entries.append(.init(label: label, path: path, resolved: r.value("resolved"),
                                             exists: r.value("exists").map { $0 == "yes" },
                                             fstype: r.value("fstype"), unusable: r.value("unusable")))
                    } else {
                        entries.append(.unavailable(label: label, path: path))
                    }
                }
            } else {
                entries.append(.unavailable(label: "This host", path: enrollment.label))
            }
            let report = HostStorageReport(entries: entries)
            let current = connection.currentGeneration()
            await MainActor.run {
                HostConnectCoordinator.shared.finishReport(enrollmentId, token: token, generation: measured?.id,
                                                           current: current?.id, report: report)
            }
        }
    }

    func showStorageReport(_ enrollment: HostEnrollmentRow) {
        let alert = NSAlert()
        alert.messageText = "\(enrollment.label): what survives a reboot"
        if let report = HostConnectCoordinator.shared.reports[enrollment.id], !report.entries.isEmpty {
            alert.informativeText = report.lines.joined(separator: "\n")
                + "\n\n“Likely kept” means a disk filesystem; memterm confirms it once it sees the same store after a restart."
        } else {
            alert.informativeText = "Not checked yet. Connect to \(enrollment.label) and memterm checks it."
        }
        alert.runModal()
    }
}

// MARK: - Session keeper (founder decision 2026-12-07, after herdr)

extension MemtermAppDelegate {
    /// One keeper request (list/kill) over that generation: never prompts or
    /// dials. nil unless ssh exited cleanly.
    nonisolated static func runHolder(_ command: String, connection: HostConnection,
                                      generation: HostConnection.Generation) -> Data? {
        let outcome = BoundedProcess.run(executable: "/usr/bin/ssh",
                                         arguments: connection.holderArguments(generation, command: command),
                                         input: Data(), deadline: 15, outputLimit: 4 << 20)
        return outcome.succeeded ? outcome.stdout : nil
    }

    /// Ends session `id` on the host. True once the keeper answered (whether
    /// or not it still held it).
    nonisolated static func endHostSession(_ id: String, connection: HostConnection,
                                           generation: HostConnection.Generation) -> Bool {
        guard connection.currentGeneration()?.id == generation.id,
              let command = HostHolder.killCommand(id: id),
              let data = runHolder(command, connection: connection, generation: generation),
              let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return reply["ok"] as? Bool == true
    }

    /// Hosts panes the person closed: their sessions on the host end too.
    /// Each is noted first, so one that can't be reached now is ended on the
    /// next connect and is never brought back as found.
    func endHostSessions(_ panes: [PaneView]) {
        guard let store = memory?.store else { return }
        for pane in panes {
            // A restored pane that never connected still names its host: its
            // close is noted and carried out on the next connect.
            guard let hostId = pane.hostConnection?.enrollment.id ?? pane.hostSlotEnrollmentId,
                  HostHolder.isSessionId(pane.paneId) else { continue }
            let id = pane.paneId
            // Never reopened as found this run, whatever an in-flight list
            // says (its close marker may clear before that list lands).
            closedHostSessionsThisRun.insert(id)
            store.markHostSessionClosed(id, enrollmentId: hostId)
            guard let connection = pane.hostConnection else { continue }
            Task.detached(priority: .utility) {
                guard let generation = connection.currentGeneration(),
                      Self.endHostSession(id, connection: connection, generation: generation) else { return }
                await MainActor.run { store.clearHostSessionClosed(id) }
            }
        }
    }

    /// Once per connection (generation) of a host: end the sessions closed
    /// while it was unreachable, then ask its keeper what it holds and open a
    /// tab for each session no tab here knows (running agents included).
    func syncHostSessionsIfNeeded(_ pane: PaneView) {
        guard let connection = pane.hostConnection, let store = memory?.store,
              let generation = pane.hostSession()?.generation else { return }
        let hostId = connection.enrollment.id
        // One reconciliation per host at a time; a later poll picks up what
        // is still to do.
        guard !hostSyncInFlight.contains(hostId) else { return }
        // A Restore request lives for a few minutes (a login can be slow);
        // an older one is dropped, never acted on later by a plain connect.
        // A Restore request is taken by exactly one reconciliation. It goes
        // back only if that one asked the host nothing and no newer request
        // has been made since; nothing an older run reports touches a newer
        // request.
        let request = hostRestores.take(hostId)
        let restore = request != nil
        guard restore || hostSessionSync[hostId] != generation.id else { return }
        hostSyncInFlight.insert(hostId)
        let closed = store.closedHostSessions(enrollmentId: hostId)
        let closedThisRun = closedHostSessionsThisRun
        let cancellation = request?.cancellation ?? RestoreCancellation()
        Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .utility) { () -> ([String], HostHolder.Listing?, RestoreReport?) in
                let ended = closed.filter { Self.endHostSession($0, connection: connection, generation: generation) }
                // Revive only after every pending close is settled: a close
                // that didn't go through stays skipped.
                let report = restore ? Self.reviveHostAgents(connection: connection, generation: generation,
                                                             skipping: Set(closed).union(closedThisRun),
                                                             cancellation: cancellation) : nil
                let list = Self.runHolder(HostHolder.listCommand(), connection: connection, generation: generation)
                return (ended, list.flatMap(HostHolder.parseListing), report)
            }.value
            guard let self else { return }
            self.hostSyncInFlight.remove(hostId)
            for id in result.0 { store.clearHostSessionClosed(id) }
            // A Restore that sent anything to the host is done and reported,
            // even if the final list is lost or the connection changed
            // midway (it is never replayed). One that sent nothing goes back.
            if let request {
                let outcome: HostRestoreQueue.Outcome = result.2.map { $0.finished ? .finished(sentAny: $0.sentAny) : .notAsked } ?? .notAsked
                if self.hostRestores.complete(hostId, request, outcome: outcome,
                                              attemptStillCurrent: connection.currentGeneration()?.id == generation.id),
                   let report = result.2 {
                    self.showRestoreReport(report, host: connection.enrollment.label)
                }
            }
            // The keeper didn't answer (still logging in, link down): the
            // generation isn't counted as synced.
            guard let listing = result.1 else { return }
            // Results for a connection that has since dropped, or a host
            // since removed, are not applied.
            guard connection.currentGeneration()?.id == generation.id,
                  store.hostEnrollments().contains(where: { $0.id == hostId }) else { return }
            self.hostSessionSync[hostId] = generation.id
            self.openFoundHostSessions(listing.sessions, connection: connection)
            if result.2 == nil, listing.version >= HostHolder.safeReviveVersion {
                let closedNow = store.closedHostSessions(enrollmentId: hostId)
                self.offerHostRestore(listing.gone.filter { !closedNow.contains($0.id) && !self.closedHostSessionsThisRun.contains($0.id) },
                                      enrollment: connection.enrollment)
            }
        }
    }

    /// A plain connect only reattaches sessions still running. When the
    /// host's keeper also remembers agents whose sessions ended (a reboot,
    /// a quit), ask once per launch whether to bring them back; Restore runs
    /// the same path as the host menu's Restore Sessions.
    private func offerHostRestore(_ saved: [HostHolder.Gone], enrollment: HostEnrollmentRow) {
        guard !saved.isEmpty, !hostRestoreOffered.contains(enrollment.id),
              !ProbeSupport.isUIProbe, !ProbeSupport.isSmoke else { return }
        hostRestoreOffered.insert(enrollment.id)
        let names = saved.map { gone -> String in
            if let name = gone.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty { return name }
            return "\(gone.kind) in \((gone.cwd as NSString).lastPathComponent)"
        }
        let alert = NSAlert()
        alert.messageText = "\(enrollment.label) has \(saved.count) saved session\(saved.count == 1 ? "" : "s")"
        alert.informativeText = "Restore them? Each one opens in a tab and its agent continues where it left off.\n\n"
            + names.joined(separator: ", ")
        alert.addButton(withTitle: "Restore")
        alert.addButton(withTitle: "Not Now")
        let respond: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            if response == .alertFirstButtonReturn { self?.restoreHostSessions(enrollment) }
        }
        if let window = keyHost()?.window { alert.beginSheetModal(for: window, completionHandler: respond) }
        else { respond(alert.runModal()) }
    }

    typealias RestoreReport = HostRestoreReport

    /// Restore Sessions on a host's menu (founder decision 2026-12-08):
    /// connect, start every agent the host's keeper remembers whose session
    /// is gone or back at its prompt, and open a tab for every session no tab
    /// here shows. The keeper runs only the resume command it recorded.
    func restoreHostSessions(_ enrollment: HostEnrollmentRow) {
        hostRestores.request(enrollment.id)
        let panes = controllers.flatMap { $0.allPanes() }.filter { $0.hostConnection?.enrollment.id == enrollment.id }
        if let live = panes.first(where: { $0.hostSession() != nil }) {
            syncHostSessionsIfNeeded(live)
        } else {
            // Once connected, the pane poll runs the restore.
            connectHost(enrollment)
        }
    }

    /// Revives each remembered agent whose session is gone: the keeper
    /// starts it in a new session in its recorded folder. A session still
    /// there is never typed into. Needs a keeper that answers as v3+ (an
    /// older server still running on the host would type into a shell).
    nonisolated static func reviveHostAgents(connection: HostConnection, generation: HostConnection.Generation,
                                             skipping closed: Set<String>,
                                             cancellation: RestoreCancellation) -> RestoreReport {
        HostRestoreRun.perform(
            skipping: closed, cancellation: cancellation,
            stillCurrent: { connection.currentGeneration()?.id == generation.id },
            list: { runHolder(HostHolder.listCommand(), connection: connection, generation: generation)
                .flatMap(HostHolder.parseListing) },
            revive: { id in HostHolder.reviveCommand(id: id)
                .flatMap { runHolder($0, connection: connection, generation: generation) }
                .flatMap(HostHolder.parseRevive) },
            settle: { Thread.sleep(forTimeInterval: 3) })
    }

    func showRestoreReport(_ report: RestoreReport, host: String) {
        var lines: [String] = []
        if !report.revived.isEmpty { lines.append("Started again: " + report.revived.joined(separator: ", ") + ".") }
        if !report.cancelled.isEmpty { lines.append("Cancelled before starting: " + report.cancelled.joined(separator: ", ") + ".") }
        if !report.unconfirmed.isEmpty {
            lines.append("Asked to start, but the host didn't answer to confirm: " + report.unconfirmed.joined(separator: ", ") + ".")
        }
        if !report.notTried.isEmpty {
            lines.append("Not tried, the connection changed: " + report.notTried.joined(separator: ", ") + ". Use Restore Sessions again.")
        }
        if report.inventoryUnreadable {
            lines.append("\(host)'s list of saved sessions (~/.memterm/holder/agents.json) can't be read, so nothing was started.")
        }
        if !report.exitedRightAway.isEmpty {
            lines.append("Started but exited right away (see its tab): " + report.exitedRightAway.joined(separator: ", ") + ".")
        }
        if !report.missingFolders.isEmpty {
            lines.append("Not started, its folder is gone: " + report.missingFolders.joined(separator: ", ") + ".")
        }
        if !report.shells.isEmpty {
            lines.append("Open at a prompt (press ⌘R in the tab to resume): " + report.shells.joined(separator: ", ") + ".")
        }
        if report.olderKeeper {
            lines.append("\(host) is still running an older session keeper, so nothing was started. It updates once its current sessions end; until then, resume from each tab with ⌘R.")
        }
        if lines.isEmpty { lines.append("Every session on \(host) is already open and running.") }
        let alert = NSAlert()
        alert.messageText = "Restored \(host)"
        alert.informativeText = lines.joined(separator: "\n\n")
        alert.addButton(withTitle: "OK")
        if let window = keyHost()?.window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    private func openFoundHostSessions(_ sessions: [HostHolder.Session], connection: HostConnection) {
        guard let store = memory?.store else { return }
        let hostId = connection.enrollment.id
        var known = store.allPaneIds().union(store.closedHostSessions(enrollmentId: hostId))
            .union(closedHostSessionsThisRun)
        for tab in controllers { for pane in tab.allPanes() { known.insert(pane.paneId) } }
        let found = sessions.filter { !known.contains($0.id) }.sorted { $0.created < $1.created }
        guard !found.isEmpty else { return }
        // Beside this host's open tabs: its own workspace if one is open,
        // else wherever a tab on it is, else the front window.
        let hostWorkspaces = Set(store.listWorkspaces().filter { !$0.isParked && $0.hostEnrollmentId == hostId }.map(\.id))
        let anchor = controllers.first { hostWorkspaces.contains($0.workspaceId) && $0.host != nil }
            ?? controllers.first { tab in tab.host != nil && tab.allPanes().contains { $0.hostConnection?.enrollment.id == hostId } }
        guard let windowHost = anchor?.host ?? keyHost() else { return }
        for session in found {
            let tab = TerminalWindowController(app: self, workspaceId: anchor?.workspaceId ?? windowHost.workspaceId ?? activeWorkspaceId,
                                               initialHost: connection, hostSessionId: session.id)
            tab.customTitle = Self.foundSessionTitle(session, host: connection.enrollment.label)
            adoptBackgroundTab(tab, into: windowHost)
        }
        memory?.scheduleTopologySave()
        refreshWorkspaceChips()
    }

    /// The program in front (an agent's name), else the title it set, else
    /// the host.
    nonisolated static func foundSessionTitle(_ session: HostHolder.Session, host: String) -> String {
        if let name = session.agent?.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty { return name }
        let shells: Set<String> = ["sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh"]
        if let first = session.cmd.first {
            let name = (first as NSString).lastPathComponent.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            if !name.isEmpty, !shells.contains(name), !["node", "python", "python3"].contains(name) { return name }
        }
        let title = session.title.trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? host : title
    }
}

// MARK: - Restore after an update (founder ask 2026-12-08)

extension MemtermAppDelegate {
    static let agentAdapters: Set<String> = ["claude", "codex", "gemini", "hermes"]

    static var buildIdentity: String { "\(BuildStamp.version) (\(BuildStamp.gitHash)) \(BuildStamp.buildTimeUTC)" }

    /// Before Sparkle swaps the app: flush the journal and keep a copy of the
    /// database in `update-snapshots/` (the newest five good ones are kept).
    /// Started when the update finishes downloading, off the main thread;
    /// at install it waits at most a few seconds for that copy, so a slow
    /// disk never holds the installer up. A copy is written under a
    /// `.partial` name and only renamed to `.db` once VACUUM INTO succeeded;
    /// older copies are pruned only after a new one is in place.
    func snapshotBeforeUpdate(to version: String, waitSeconds: Double = 0) {
        guard let engine = memory else { return }
        let safeVersion = String(version.filter { $0.isLetter || $0.isNumber || $0 == "." }.prefix(32))
        if updateSnapshotTask == nil || updateSnapshotVersion != safeVersion {
            // At download time the journal is flushed first. At install time
            // (no copy was started) nothing runs on the main thread before the
            // bounded wait: the copy takes what is already written.
            if waitSeconds == 0 { engine.flushSync() }
            let store = engine.store
            let dir = MemoryEngine.baseDir.appendingPathComponent("update-snapshots")
            updateSnapshotVersion = safeVersion
            updateSnapshotTask = Task.detached(priority: .utility) {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                         attributes: [.posixPermissions: 0o700])
                let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
                let final = dir.appendingPathComponent("\(stamp)-before-\(safeVersion).db")
                let partial = dir.appendingPathComponent("\(stamp)-before-\(safeVersion).db.partial")
                try? FileManager.default.removeItem(at: partial)
                guard store.backup(to: partial.path),
                      (try? FileManager.default.moveItem(at: partial, to: final)) != nil else {
                    try? FileManager.default.removeItem(at: partial)
                    return nil
                }
                let old = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                    .filter { $0.hasSuffix(".db") }.sorted().dropLast(5)
                for name in old { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
                store.setMeta("update_snapshot", final.path)
                return final.path
            }
        }
        guard waitSeconds > 0, let task = updateSnapshotTask else { return }
        // Install time: give a copy already under way a short moment.
        let done = DispatchSemaphore(value: 0)
        Task.detached { _ = await task.value; done.signal() }
        _ = done.wait(timeout: .now() + waitSeconds)
    }

    /// First launch of a new version: offer to bring every active session
    /// back. Restore All starts each remembered agent here (its resume
    /// command, run: the founder's explicit choice for this one gesture) and
    /// runs Restore Sessions on every host.
    func offerRestoreAfterUpdateIfNeeded() {
        guard !ProbeSupport.isUIProbe, !ProbeSupport.isSmoke, let store = memory?.store else { return }
        let current = Self.buildIdentity
        let previous = store.getMeta("last_launch_build")
        store.setMeta("last_launch_build", current)
        // A journal from before this was recorded (an older memterm) counts
        // as an update when it holds tabs.
        let workspaces = store.listWorkspaces().filter { !$0.isParked }
        let resumable = workspaces.filter { workspace in
            store.loadState(workspaceId: workspace.id).contains { window in
                window.tabs.contains { tab in tab.panes.values.contains { Self.agentAdapters.contains($0.snapshot?.adapter ?? "") } }
            }
        }
        // Hosts the old plain-ssh tabs point at (added on Restore All) plus
        // the hosts already saved.
        let sshArgvs = workspaces.flatMap { workspace in
            store.loadState(workspaceId: workspace.id).flatMap { window in
                window.tabs.flatMap { tab in tab.panes.values.compactMap { pane -> [String]? in
                    guard let snapshot = pane.snapshot, snapshot.adapter == "ssh" else { return nil }
                    return snapshot.argv
                } }
            }
        }
        let saved = store.hostEnrollments()
        let newEndpoints = HostEndpoint.uniqueSSHDestinations(sshArgvs).filter { endpoint in
            !saved.contains { endpoint.isSameHost(user: $0.user, hostname: $0.hostname, port: $0.port, alias: $0.sshAlias) }
        }
        let hostLabels = saved.map(\.label) + newEndpoints.map(\.label)
        guard previous != current, previous != nil || !workspaces.isEmpty,
              !resumable.isEmpty || !hostLabels.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "memterm was updated"
        var lines = ["Restore all active sessions?"]
        if !resumable.isEmpty {
            lines.append("Agents in \(resumable.count) workspace\(resumable.count == 1 ? "" : "s") on this Mac start again where they left off.")
        }
        if !hostLabels.isEmpty {
            lines.append("Hosts (\(hostLabels.joined(separator: ", "))) reconnect and restore their sessions."
                + (newEndpoints.isEmpty ? "" : " Hosts your SSH tabs used are added to the sidebar."))
        }
        alert.informativeText = lines.joined(separator: "\n\n")
        alert.addButton(withTitle: "Restore All")
        alert.addButton(withTitle: "Not Now")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let added = newEndpoints.compactMap { enrollment(for: $0) }
        var seen = Set<String>()
        let hosts = (saved + added).filter { seen.insert($0.id).inserted }
        if !added.isEmpty { refreshWorkspaceChips() }
        restoreAllSessions(workspaces: resumable.map(\.id), hosts: hosts)
    }

    func restoreAllSessions(workspaces: [String], hosts: [HostEnrollmentRow]) {
        for id in workspaces where !materializedWorkspaceIds.contains(id) { materializeHidden(id) }
        // The approved set, fixed now: local panes of the approved
        // workspaces whose resume offer is the one restore armed, for an
        // agent. Nothing chosen later (another offer, a Hosts pane, a pane
        // opened meanwhile) is ever typed into.
        let approved = Set(workspaces)
        let targets: [RestoreAllTarget] = controllers.filter { approved.contains($0.workspaceId) }.flatMap { tab in
            tab.allPanes().compactMap { pane -> RestoreAllTarget? in
                guard pane.hostConnection == nil, pane.hostSlotEnrollmentId == nil, pane.humanInputCount == 0,
                      let command = pane.pendingResumeCommand, command == pane.restoredCarry.armedCommand,
                      let first = command.split(separator: " ").first, Self.agentAdapters.contains(String(first))
                else { return nil }
                return RestoreAllTarget(pane: pane, command: command)
            }
        }
        for host in hosts { restoreHostSessions(host) }
        guard !targets.isEmpty else { return }
        Task { @MainActor [weak self] in
            var waiting = targets
            // Each pane runs its command once its own shell is in front and
            // it has had a moment to draw its prompt; up to 15 seconds.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            for _ in 0..<30 where !waiting.isEmpty {
                guard let self else { return }
                waiting = waiting.filter { target in
                    switch self.restoreAllReadiness(target) {
                    case .ready(let folder):
                        self.handOffToShell(target, folder: folder)
                        return false
                    case .gone: return false
                    case .notYet: return true
                    }
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    /// Counts each key press into the pane that receives it, so Restore All
    /// can tell the person started typing there.
    func installHumanInputMonitor() {
        guard humanInputMonitor == nil else { return }
        humanInputMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            (event.window?.firstResponder as? PaneView)?.humanInputCount += 1
            return event
        }
    }

    struct RestoreAllTarget {
        let pane: PaneView
        let command: String
    }

    enum RestoreAllReadiness: Equatable { case ready(folder: String), notYet, gone }

    /// The command goes to the pane's own shell through its private pipe
    /// (ShellIntegration): the shell runs it only if its line is empty and it
    /// is in `folder`. memterm never presses Return into a line it can't
    /// see; its one marker byte answers the shell's "armed" and is never
    /// handled by the person's key bindings. A skipped run keeps ⌘R.
    func handOffToShell(_ target: RestoreAllTarget, folder: String) {
        guard let dir = memory?.historyDir else { return }
        let pipe = dir.appendingPathComponent(ShellIntegration.histSafePaneId(target.pane.paneId) + ".restore").path
        let handoff = RestoreHandoff(command: target.command, inputCount: target.pane.humanInputCount)
        target.pane.restoreHandoff = handoff
        if !handoff.send(toPipe: pipe, folder: folder) { target.pane.restoreHandoff = nil }
    }

    /// Affirmative evidence that the line is empty and the shell is reading
    /// it: still the same pane and armed offer; nothing has ever been typed,
    /// pasted or sent from the phone into it; the shell has drawn its prompt
    /// (an OSC 133 prompt mark, so startup scripts are done); its zsh watches
    /// its restore pipe, and checks the line and folder itself; the shell,
    /// not another program, owns the terminal; and the folder the offer was
    /// made for is verified now, as ⌘R does (a startup hook may have cd'd
    /// before the next poll). A pane without these is never sent anything:
    /// its ⌘R offer stays.
    func restoreAllReadiness(_ target: RestoreAllTarget) -> RestoreAllReadiness {
        let pane = target.pane
        guard controllers.contains(where: { $0.allPanes().contains { $0 === pane } }),
              pane.hostConnection == nil,
              pane.pendingResumeCommand == target.command, pane.restoredCarry.armedCommand == target.command,
              pane.humanInputCount == 0 else { return .gone }
        guard pane.restoreWidgetReady, pane.getTerminal().activeSemanticPromptOrigin != nil else { return .notYet }
        guard let process = pane.process, process.running,
              let pgid = ProcessInspector.foregroundPgid(masterFd: process.childfd),
              pgid == process.shellPid else { return .notYet }
        // The cwd recheck ⌘R uses; it may disarm the offer, so look again.
        guard memory?.restoreOfferMayType(pane) == true else { return .notYet }
        guard pane.pendingResumeCommand == target.command else { return .gone }
        let folder = pane.restoredCarry.armedSurvivesCd
            ? ProcessInspector.cwd(of: process.shellPid).map(RestoredCarry.real)
            : pane.restoredCarry.startedCwd
        guard let folder else { return .notYet }
        return .ready(folder: folder)
    }
}

// MARK: Waiting for another tab's login (HostLoginWait)

extension MemtermAppDelegate {
    /// Once a second: every Hosts pane whose wrapper is waiting on its host's
    /// login lock is told who holds it, and its Enter request is acted on:
    /// go to the tab that is logging in, or end a login no tab owns.
    func startLoginWaitWatch() {
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.serviceWaitingHostPanes() }
        }
    }

    private func serviceWaitingHostPanes() {
        let manager = FileManager.default
        var waiting: [(pane: PaneView, dir: String, connection: HostConnection)] = []
        for tab in controllers {
            for pane in tab.allPanes() {
                guard let connection = pane.hostConnection else { continue }
                if let dir = pane.hostWakeDirectory,
                   manager.fileExists(atPath: dir + "/" + HostLoginWait.blockedFile) {
                    waiting.append((pane, dir, connection))
                }
            }
        }
        guard !waiting.isEmpty else { return }
        let shells = paneShells()
        for entry in waiting {
            let holder = loginHolder(entry.connection, shells: shells)
            var tabName: String?
            var workspaceName: String?
            if case .tab = holder.kind, let owner = holder.owner {
                tabName = owner.tab.displayTitle
                workspaceName = memory?.store.listWorkspaces().first { $0.id == owner.tab.workspaceId }?.name
            }
            let text = HostLoginWait.describe(holder.kind, tabName: tabName, workspaceName: workspaceName) + "\n"
            let holderPath = entry.dir + "/" + HostLoginWait.holderFile
            if (try? String(contentsOfFile: holderPath, encoding: .utf8)) != text {
                let staging = holderPath + ".\(getpid())"
                if (try? text.write(toFile: staging, atomically: false, encoding: .utf8)) != nil {
                    if rename(staging, holderPath) != 0 { unlink(staging) }
                }
            }
            let gotoPath = entry.dir + "/" + HostLoginWait.gotoFile
            guard manager.fileExists(atPath: gotoPath) else { continue }
            unlink(gotoPath)
            switch holder.kind {
            case .tab:
                if let owner = holder.owner { focus(owner.pane, in: owner.tab) }
            case .orphan:
                // Codex review 2026-12-27 §5: the exact record classified
                // here travels with the request; a replacement login that
                // started since is never the one ended.
                let connection = entry.connection
                if let observed = holder.record {
                    Task.detached(priority: .userInitiated) { Self.endOrphanLogin(connection, observed: observed) }
                }
            case .otherCopy, .unknown:
                break
            }
        }
    }

    /// Every open pane by its shell's pid (a Hosts pane's shell is its
    /// wrapper, the parent of any login supervisor it starts).
    func paneShells() -> [pid_t: (tab: TerminalWindowController, pane: PaneView)] {
        var shells: [pid_t: (tab: TerminalWindowController, pane: PaneView)] = [:]
        for tab in controllers {
            for pane in tab.allPanes() {
                if let pid = pane.process?.shellPid, pid > 0 { shells[pid] = (tab, pane) }
            }
        }
        return shells
    }

    /// Who holds this host's login lock, from the lock's record and the live
    /// processes: the tab whose wrapper shell is the supervisor's parent, or
    /// a phantom (no tab), another copy of memterm, or unknown.
    func loginHolder(_ connection: HostConnection,
                             shells: [pid_t: (tab: TerminalWindowController, pane: PaneView)])
        -> (kind: HostLoginWait.Holder, owner: (tab: TerminalWindowController, pane: PaneView)?,
            record: HostLoginWait.LockRecord?) {
        let record = Self.lockRecord(connection)
        let state = record.map(Self.lockState(of:))
        let kind = HostLoginWait.classify(state) { pid in shells[pid]?.pane.paneId }
        let owner = state?.supervisorParent.flatMap { shells[$0] }
        return (kind, owner, record)
    }

    nonisolated static func lockState(_ connection: HostConnection) -> HostLoginWait.LockState? {
        lockRecord(connection).map(lockState(of:))
    }

    /// The host's lock record as it is now (nil: missing or unreadable).
    nonisolated static func lockRecord(_ connection: HostConnection) -> HostLoginWait.LockRecord? {
        guard case .record(let supervisor, let child) = HostsLockCommand.readRecord(connection.controlPath + ".lock.attempt")
        else { return nil }
        return HostLoginWait.LockRecord(supervisor: .init(pid: supervisor.pid, start: supervisor.start),
                                        child: child.map { .init(pid: $0.pid, start: $0.start) })
    }

    /// One record's processes checked against the live ones.
    nonisolated static func lockState(of record: HostLoginWait.LockRecord) -> HostLoginWait.LockState {
        let supervisorAlive = liveness(record.supervisor) != .gone
        return HostLoginWait.LockState(
            supervisorAlive: supervisorAlive,
            supervisorParent: supervisorAlive ? ProcessInspector.parentPid(of: record.supervisor.pid) : nil,
            childAlive: record.child.map { liveness($0) != .gone } ?? false)
    }

    nonisolated private static func liveness(_ identity: HostLoginWait.ProcessIdentity) -> HostsLockCommand.Liveness {
        HostsLockCommand.liveness((identity.pid, identity.start))
    }

    /// Ends a login no tab owns (the person pressed Enter in a waiting tab):
    /// the lock record observed now, then the variant below.
    nonisolated static func endOrphanLogin(_ connection: HostConnection) {
        guard let observed = lockRecord(connection) else { return }
        endOrphanLogin(connection, observed: observed)
    }

    /// Ends the phantom `observed` names (HostLoginWait.endOrphan: acted on
    /// only while the lock still holds that exact record, re-verified right
    /// before each signal): only processes that are still the very same
    /// ones (pid and start time) and are what memterm started for this host:
    /// its ssh on this host's socket, and its lock supervisor. Asked to stop,
    /// then killed after two seconds if still there.
    nonisolated static func endOrphanLogin(_ connection: HostConnection, observed: HostLoginWait.LockRecord) {
        let controlPath = connection.controlPath
        HostLoginWait.endOrphan(observed: observed, HostLoginWait.OrphanEndSystem(
            readRecord: { lockRecord(connection) },
            lockState: { lockState(of: $0) },
            isLive: { liveness($0) == .live },
            isLoginChild: { child in
                guard let argv = ProcessInspector.argv(of: child.pid) else { return false }
                return argv.first.map { ($0 as NSString).lastPathComponent } == "ssh"
                    && argv.contains(where: { $0.hasPrefix("ControlPath=" + controlPath + "-") })
            },
            isLoginSupervisor: { supervisor in
                guard let argv = ProcessInspector.argv(of: supervisor.pid) else { return false }
                return argv.count >= 3 && argv[1] == "--hosts-lock" && argv[2] == controlPath + ".lock"
            },
            signal: { pid, signal in _ = kill(pid, signal) },
            pause: { Thread.sleep(forTimeInterval: $0) }))
    }
}
