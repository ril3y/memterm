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
