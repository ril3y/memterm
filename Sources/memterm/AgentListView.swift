import AppKit
import MemtermCore

/// Founder ask 2026-11-29 (herdr-style): the Agents section under the
/// workspace chips in the sidebar — every agent pane across workspaces with
/// its state, needs-you first; a click jumps to the pane. Hidden (zero
/// height) when no pane runs an agent.
final class AgentListView: NSView {
    private unowned let app: MemtermAppDelegate
    private let title: NSTextField = {
        let label = NSTextField(labelWithString: "Agents")
        label.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        label.textColor = .tertiaryLabelColor
        return label
    }()
    private let stack = FlippedStackView()
    /// Rows scroll when there are more than the column's share can show.
    private let scroll = NSScrollView()
    private(set) var entries: [AgentListEntry] = []
    /// What a row click does: reveal the pane. Replaceable for the UI probe
    /// (revealing activates the app, which a quiet probe run must not do).
    lazy var onReveal: (String) -> Void = { [unowned self] paneId in
        self.app.agentStatus.reveal(paneId: paneId)
    }
    static let rowHeight: CGFloat = 22
    static let padding: CGFloat = 8

    init(app: MemtermAppDelegate) {
        self.app = app
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = true
        title.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = stack
        addSubview(title)
        addSubview(scroll)
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: topAnchor, constant: Self.padding),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.padding),
            scroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.padding),
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
        ])
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        guard !entries.isEmpty else { return NSSize(width: NSView.noIntrinsicMetric, height: 0) }
        let height = Self.padding + title.intrinsicContentSize.height + 4
            + CGFloat(entries.count) * Self.rowHeight + Self.padding
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    func update(_ newEntries: [AgentListEntry]) {
        guard newEntries != entries else { return }
        entries = newEntries
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for entry in entries {
            let row = AgentRowView(entry: entry) { [weak self] in
                self?.onReveal(entry.paneId)
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        isHidden = entries.isEmpty
        invalidateIntrinsicContentSize()
    }

    func probeRows() -> [AgentRowView] { stack.arrangedSubviews.compactMap { $0 as? AgentRowView } }
}

/// Rows list top-down inside the scroll view.
final class FlippedStackView: NSStackView {
    override var isFlipped: Bool { true }
}

final class AgentRowView: NSView {
    let entry: AgentListEntry
    private let onClick: () -> Void
    private let dot = NSView()
    private let label: NSTextField

    static func color(for badge: AgentBadge) -> NSColor {
        switch badge {
        case .blocked: return .systemOrange
        case .done: return .systemGreen
        case .working: return .controlAccentColor
        case .none: return .tertiaryLabelColor
        }
    }

    init(entry: AgentListEntry, onClick: @escaping () -> Void) {
        self.entry = entry
        self.onClick = onClick
        label = NSTextField(labelWithString: "\(entry.kind.rawValue) — \(entry.label)")
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.layer?.backgroundColor = Self.color(for: entry.badge).cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        label.font = NSFont.systemFont(ofSize: 11)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(dot)
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: AgentListView.rowHeight),
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        toolTip = AgentList.menuTitle(entry)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        dot.layer?.backgroundColor = Self.color(for: entry.badge).cgColor
    }

    /// The whole row is one click target: the dot and label never take the
    /// mouse, so a click anywhere on the row reveals the pane exactly once.
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }
}
