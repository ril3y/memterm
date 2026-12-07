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
        var isDirectory: ObjCBool = false
        do {
            try manager.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)
            let attributes = try manager.attributesOfItem(atPath: directory)
            guard manager.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue,
                  attributes[.type] as? FileAttributeType == .typeDirectory,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
                throw CocoaError(.fileWriteNoPermission)
            }
        } catch {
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
            + (endpoint.port == 22 ? "" : ":\(endpoint.port)")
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
    /// The enrollment for this destination: an existing one with exactly
    /// these fields, or a new one (clicking the offer is the consent to add it).
    func enrollment(for endpoint: HostEndpoint) -> HostEnrollmentRow? {
        guard let store = memory?.store else { return nil }
        if let existing = store.hostEnrollments().first(where: {
            $0.user == endpoint.user && $0.hostname == endpoint.hostname && $0.port == endpoint.port
                && $0.sshAlias == endpoint.alias
        }) {
            return existing
        }
        let label = endpoint.alias
            ?? (endpoint.user.isEmpty ? endpoint.hostname : "\(endpoint.user)@\(endpoint.hostname)")
            + (endpoint.port == 22 ? "" : ":\(endpoint.port)")
        let row = HostEnrollmentRow(id: UUID().uuidString, label: label, user: endpoint.user,
                                    hostname: endpoint.hostname, port: endpoint.port, sshAlias: endpoint.alias,
                                    storeRoot: "~/.memterm", storeId: nil, reconnectPaused: false)
        store.upsertHostEnrollment(row)
        return row
    }

    /// Opens the host as a Hosts tab right after the source pane's tab.
    func reopenAsHostsTab(_ endpoint: HostEndpoint, from source: PaneView) {
        guard let enrollment = enrollment(for: endpoint) else { return }
        let sourceHost = source.window.flatMap { window in hosts.first { $0.window === window } }
        let sourceTab = sourceHost?.tab(containing: source)
        guard let controller = openHostsTab(enrollment) else { return }
        if let sourceHost, let sourceTab, controller.host === sourceHost,
           let from = sourceHost.tabs.firstIndex(where: { $0 === controller }),
           let at = sourceHost.tabs.firstIndex(where: { $0 === sourceTab }), at + 1 < from {
            sourceHost.reorderTab(from: from, to: at + 1)
            sourceHost.reorderCommitted()
        }
    }
}
