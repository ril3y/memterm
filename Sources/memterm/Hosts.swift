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

    init(account: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.92).cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
        layer?.borderWidth = 1
        open.title = "Reopen as a Hosts tab"
        open.bezelStyle = .inline
        open.image = NSImage(systemSymbolName: "server.rack", accessibilityDescription: nil)
        open.imagePosition = .imageLeading
        open.toolTip = "Open a new connection to \(account). Your current terminal stays open beside it."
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

    /// Reopen as a Hosts tab (founder decisions 2026-12-07): the Hosts
    /// session takes the source pane's exact place, and the live original
    /// moves to an adjacent "Original SSH" tab. Nothing is swapped until the
    /// new session is confirmed (Codex review 3): the shared connection
    /// answers, the new pane's own ssh runs, and the host has printed to it.
    /// With key login that happens off-screen; otherwise the person logs in
    /// in a temporary "Logging in" tab, and a failed or abandoned login
    /// changes nothing. The source's ssh process, destination and saved host
    /// are checked again at the moment of the swap.
    func reopenAsHostsTab(_ endpoint: HostEndpoint, from source: PaneView, sourceIdentity: String) {
        guard !source.hostsReopenPending, let enrollment = enrollment(for: endpoint),
              let connection = hostConnection(for: enrollment),
              let host = hosts.first(where: { $0.tab(containing: source) != nil }),
              let sourceTab = host.tab(containing: source) else { return }
        source.hostsReopenPending = true
        let job = ReopenJob(endpoint: endpoint, enrollment: enrollment, connection: connection,
                            sourceIdentity: sourceIdentity)
        Task.detached(priority: .userInitiated) {
            let ready = Self.readyConnection(connection)
            await MainActor.run { [weak self, weak source] in
                guard let self, let source else { return }
                if ready {
                    let pane = sourceTab.makeProvisionalHostPane(connection: connection, frame: source.frame)
                    self.confirmThenSwap(job, pane: pane, loginTab: nil, source: source, timeout: 20)
                    return
                }
                let alert = NSAlert()
                alert.messageText = "Log in to \(enrollment.label)?"
                alert.informativeText = "memterm couldn't connect without asking (a password, a key passphrase or a new host key is needed). "
                    + "Log in in a new tab; once you're in, that session replaces this pane and your current one moves to an \"Original SSH\" tab. "
                    + "If you don't finish logging in, nothing changes."
                alert.addButton(withTitle: "Log In")
                alert.addButton(withTitle: "Cancel")
                let proceed: (NSApplication.ModalResponse) -> Void = { [weak self, weak source] response in
                    guard let self, let source else { return }
                    guard response == .alertFirstButtonReturn,
                          let login = TerminalWindowController(app: self, workspaceId: sourceTab.workspaceId,
                                                               initialHost: connection) as TerminalWindowController?,
                          let pane = login.allPanes().first else {
                        source.hostsReopenPending = false
                        return
                    }
                    login.customTitle = "Logging in to \(enrollment.label)"
                    self.adoptTab(login, into: host, after: sourceTab)
                    host.select(login, revealing: true)
                    self.confirmThenSwap(job, pane: pane, loginTab: login, source: source, timeout: 300)
                }
                if let window = source.window { alert.beginSheetModal(for: window, completionHandler: proceed) }
                else { proceed(alert.runModal()) }
            }
        }
    }

    struct ReopenJob {
        let endpoint: HostEndpoint
        let enrollment: HostEnrollmentRow
        let connection: HostConnection
        let sourceIdentity: String
    }

    private func confirmThenSwap(_ job: ReopenJob, pane: PaneView, loginTab: TerminalWindowController?,
                                 source: PaneView, timeout: TimeInterval) {
        Task { @MainActor [weak self, weak source, weak pane, weak loginTab] in
            let deadline = Date().addingTimeInterval(timeout)
            var confirmed = false
            while Date() < deadline {
                guard let pane, pane.process?.running == true else { break }
                // The login tab closed by the person: abandoned.
                if loginTab != nil, loginTab?.host == nil { break }
                if pane.hostSessionIdentity() != nil, pane.outputSeen > 0 {
                    let connection = job.connection
                    if await Task.detached(operation: { Self.connectionAnswers(connection) }).value {
                        confirmed = true
                        break
                    }
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard let self, let source else { return }
            source.hostsReopenPending = false
            guard confirmed, let pane else {
                // Never confirmed: an off-screen pane is dropped; a login tab
                // is left for the person to read or close.
                if loginTab == nil { pane?.process?.terminate() }
                NSSound.beep()
                return
            }
            self.commitReopen(job, pane: pane, loginTab: loginTab, source: source)
        }
    }

    private func commitReopen(_ job: ReopenJob, pane: PaneView, loginTab: TerminalWindowController?, source: PaneView) {
        let live = source.liveHostsOfferCandidate()
        guard live?.identity == job.sourceIdentity, live?.endpoint == job.endpoint,
              memory?.store.hostEnrollments().contains(where: { $0 == job.enrollment }) == true,
              let host = hosts.first(where: { $0.tab(containing: source) != nil }),
              let tab = host.tab(containing: source), tab.swap(source, with: pane) else {
            // The source changed while logging in: keep everything as it is.
            if loginTab == nil { pane.process?.terminate() }
            NSSound.beep()
            return
        }
        if let loginTab { discardEmptyTab(loginTab) }
        let original = TerminalWindowController(app: self, workspaceId: tab.workspaceId, adoptedPane: source)
        original.customTitle = "Original SSH"
        adoptTab(original, into: host, after: tab)
        host.select(tab, revealing: true)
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

    /// The shared connection is up, or a background key login brought it up.
    nonisolated static func readyConnection(_ connection: HostConnection) -> Bool {
        func run(_ args: [String], timeout: Double) -> Bool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = args
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let done = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in done.signal() }
            guard (try? process.run()) != nil else { return false }
            if done.wait(timeout: .now() + timeout) == .timedOut { process.terminate(); return false }
            return process.terminationStatus == 0
        }
        return run(connection.checkArguments(), timeout: 5) || run(connection.quietMasterArguments(), timeout: 20)
    }
}
