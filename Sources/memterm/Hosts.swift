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
        (NSTemporaryDirectory() as NSString).appendingPathComponent("memterm-ssh")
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

    /// A Hosts pane wrapper's private wake folder (one per pane, 0700).
    func hostWakeDirectory(paneId: String) -> String {
        let safe = String(paneId.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }.prefix(64))
        let path = (Self.hostControlDirectory as NSString).appendingPathComponent("panes/" + safe)
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        chmod(path, 0o700)
        return path
    }

    /// nil, after telling the person why, when the private socket folder
    /// can't be made or the socket path would not fit (104 bytes).
    func hostConnection(for enrollment: HostEnrollmentRow) -> HostConnection? {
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
            hostConnectionFailed("memterm couldn't prepare its private connection folder (\(directory)).")
            return nil
        }
        let path = HostConnection.controlPath(directory: directory, enrollmentId: enrollment.id)
        guard path.utf8.count < 104 else {
            hostConnectionFailed("The connection socket path is too long for macOS (\(path)).")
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
            $0.user == endpoint.user && $0.hostname == endpoint.hostname && $0.port == endpoint.port
                && $0.sshAlias == endpoint.alias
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

    nonisolated static func connectionAnswers(_ connection: HostConnection) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = connection.checkArguments()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        guard (try? process.run()) != nil else { return false }
        if done.wait(timeout: .now() + 5) == .timedOut { process.terminate(); return false }
        return process.terminationStatus == 0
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
    var onChange: (() -> Void)?

    final class WeakPane { weak var pane: PaneView?; init(_ pane: PaneView) { self.pane = pane } }

    func set(_ id: String, _ value: Status, leader: PaneView? = nil) {
        status[id] = value
        leaders[id] = leader.map(WeakPane.init)
        onChange?()
    }

    func leader(_ id: String) -> PaneView? { leaders[id]?.pane }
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

    /// Clicking a host: connect it and bring back its sessions. Waiting
    /// Hosts panes (memterm's own connect/reconnect prompt) are woken by a
    /// one-use local request, never by typing. If the shared connection is
    /// down, one pane logs in (shown and focused) and the rest join after.
    /// A host with nothing open lands in its first workspace (made if none).
    func connectHost(_ enrollment: HostEnrollmentRow) {
        let coordinator = HostConnectCoordinator.shared
        if coordinator.status[enrollment.id] == .connecting, let leader = coordinator.leader(enrollment.id),
           let tab = controllers.first(where: { $0.allPanes().contains { $0 === leader } }) {
            focus(leader, in: tab)
            return
        }
        let panes = liveHostsPanes(enrollmentId: enrollment.id)
        if panes.isEmpty {
            let workspaces = (memory?.store.listWorkspaces() ?? []).filter { $0.hostEnrollmentId == enrollment.id }
            if let first = workspaces.first(where: { !$0.isParked }) ?? workspaces.first {
                switchToWorkspace(first.id)
            } else if let id = createWorkspace(named: enrollment.label, hostEnrollmentId: enrollment.id) {
                switchToWorkspace(id)
            }
            return
        }
        let waiting = panes.filter { $0.pane.hostWaitingAttempt != nil }
        guard !waiting.isEmpty, let connection = hostConnection(for: enrollment) else {
            if let first = panes.first { focus(first.pane, in: first.tab) }
            return
        }
        Task.detached(priority: .userInitiated) {
            let up = Self.connectionAnswers(connection)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if up {
                    self.wakeWaiting(enrollmentId: enrollment.id, mode: .follower)
                    coordinator.set(enrollment.id, .connected)
                    return
                }
                let leader = waiting.first { $0.tab.workspaceId == self.activeWorkspaceId } ?? waiting[0]
                guard let dir = leader.pane.hostWakeDirectory, let attempt = leader.pane.hostWaitingAttempt,
                      HostConnection.requestWake(directory: dir, attempt: attempt, mode: .leader) else { return }
                self.focus(leader.pane, in: leader.tab)
                coordinator.set(enrollment.id, .connecting, leader: leader.pane)
                self.followLeader(enrollment, connection: connection)
            }
        }
    }

    /// Wakes every waiting Hosts pane on this host (each request is one-use
    /// and names that pane's current attempt).
    func wakeWaiting(enrollmentId: String, mode: HostConnection.WakeMode) {
        for entry in liveHostsPanes(enrollmentId: enrollmentId) {
            guard let dir = entry.pane.hostWakeDirectory, let attempt = entry.pane.hostWaitingAttempt else { continue }
            _ = HostConnection.requestWake(directory: dir, attempt: attempt, mode: mode)
        }
    }

    /// Waits (up to five minutes) for the logging-in pane's connection to
    /// answer, then lets the others join. If that pane closes or goes back
    /// to waiting (a failed or cancelled login), the attempt ends: no second
    /// prompt is started on anyone's behalf.
    private func followLeader(_ enrollment: HostEnrollmentRow, connection: HostConnection) {
        let coordinator = HostConnectCoordinator.shared
        Task { @MainActor [weak self] in
            let deadline = Date().addingTimeInterval(300)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            while Date() < deadline {
                guard let leader = coordinator.leader(enrollment.id), leader.process?.running == true,
                      leader.hostWaitingAttempt == nil else { break }
                if await Task.detached(operation: { Self.connectionAnswers(connection) }).value {
                    self?.wakeWaiting(enrollmentId: enrollment.id, mode: .follower)
                    coordinator.set(enrollment.id, .connected)
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            coordinator.set(enrollment.id, .idle)
        }
    }

    /// The + menu and a host's menu: a new workspace that lives on the host.
    func newWorkspace(onHost enrollment: HostEnrollmentRow) {
        let count = (memory?.store.listWorkspaces() ?? []).filter { $0.hostEnrollmentId == enrollment.id }.count
        promptForText(title: "New Workspace on \(enrollment.label)", message: "Name the new workspace:",
                      initial: count == 0 ? enrollment.label : "\(enrollment.label) \(count + 1)", verb: "Create") { [weak self] name in
            guard let self, let id = self.createWorkspace(named: name, hostEnrollmentId: enrollment.id) else { return }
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
        for pane in open { pane.hostConnection = nil }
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
