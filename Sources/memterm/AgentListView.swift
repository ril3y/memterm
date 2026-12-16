import AppKit
import MemtermCore

/// Founder ask 2026-11-29 (herdr-style): the Agents section under the
/// workspace chips in the sidebar — every agent pane across workspaces with
/// its state, needs-you first; a click jumps to the pane. Hidden (zero
/// height) when no pane runs an agent.
///
/// Spec 2026-12-14 (agents by host): folded by default to one header line
/// (`▸ AGENTS 7 · ●1`); opened, a Hosts | All switch, then one foldable row
/// per host (or the flat list). Rows come from `AgentList.rows`; every row
/// is one line, its right-hand count or state never squeezed out.
final class AgentListView: NSView {
    private unowned let app: MemtermAppDelegate
    private let header = AgentListHeaderView()
    private let modeSwitch: NSSegmentedControl = {
        let control = NSSegmentedControl(labels: ["Hosts", "All"], trackingMode: .selectOne, target: nil, action: nil)
        control.controlSize = .small
        control.font = NSFont.systemFont(ofSize: 11)
        control.segmentDistribution = .fillEqually
        return control
    }()
    private let top = NSStackView()
    private let stack = FlippedStackView()
    /// Rows scroll when there are more than the column's share can show.
    private let scroll = NSScrollView()
    private(set) var entries: [AgentListEntry] = []
    private(set) var state = AgentListViewState()
    private var rows: [AgentListRow] = []
    /// What a row click does: reveal the pane. Replaceable for the UI probe
    /// (revealing activates the app, which a quiet probe run must not do).
    lazy var onReveal: (String) -> Void = { [unowned self] paneId in
        self.app.agentStatus.reveal(paneId: paneId)
    }
    /// A fold, unfold or mode change: by default saved app-wide (every
    /// window's list follows). Replaceable for the UI probe.
    lazy var onStateChange: (AgentListViewState) -> Void = { [unowned self] state in
        self.app.setAgentListState(state)
    }
    static let rowHeight: CGFloat = 22
    static let padding: CGFloat = 8
    static let switchHeight: CGFloat = 26

    init(app: MemtermAppDelegate) {
        self.app = app
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = true
        header.onClick = { [weak self] in
            guard let self else { return }
            var next = self.state
            next.sectionOpen.toggle()
            self.onStateChange(next)
        }
        modeSwitch.target = self
        modeSwitch.action = #selector(modeChanged(_:))
        top.orientation = .vertical
        top.alignment = .leading
        top.spacing = 2
        top.translatesAutoresizingMaskIntoConstraints = false
        top.addArrangedSubview(header)
        top.addArrangedSubview(modeSwitch)
        header.translatesAutoresizingMaskIntoConstraints = false
        modeSwitch.translatesAutoresizingMaskIntoConstraints = false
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
        addSubview(top)
        addSubview(scroll)
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: topAnchor, constant: Self.padding - 4),
            top.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            top.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            header.widthAnchor.constraint(equalTo: top.widthAnchor),
            header.heightAnchor.constraint(equalToConstant: Self.rowHeight),
            modeSwitch.leadingAnchor.constraint(equalTo: top.leadingAnchor, constant: 4),
            modeSwitch.trailingAnchor.constraint(equalTo: top.trailingAnchor, constant: -4),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 2),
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
        let listed = rows.filter { if case .header = $0 { return false }; if case .modeSwitch = $0 { return false }; return true }
        var height = Self.padding - 4 + Self.rowHeight + 2 + Self.padding
        if state.sectionOpen { height += 2 + Self.switchHeight + CGFloat(listed.count) * Self.rowHeight }
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    func update(_ newEntries: [AgentListEntry]) {
        guard newEntries != entries else { return }
        entries = newEntries
        rebuild()
    }

    /// The fold and mode this list shows (from the app, or the probe).
    func apply(_ newState: AgentListViewState) {
        guard newState != state else { return }
        state = newState
        rebuild()
    }

    @objc private func modeChanged(_ sender: NSSegmentedControl) {
        var next = state
        next.mode = sender.selectedSegment == 1 ? .all : .hosts
        onStateChange(next)
    }

    /// How many times the row views were rebuilt (the UI probe checks an
    /// unchanged list rebuilds nothing).
    private(set) var probeRebuilds = 0
    private var built = false

    private func rebuild() {
        let newRows = AgentList.rows(entries, state: state)
        modeSwitch.isHidden = !state.sectionOpen
        modeSwitch.selectedSegment = state.mode == .all ? 1 : 0
        scroll.isHidden = !state.sectionOpen
        isHidden = entries.isEmpty
        // Founder report 2026-12-16 ("memterm is lagging"): the same rows
        // (folded, the usual case, that is only the header's counts) never
        // tear down and remake views.
        guard !built || newRows != rows else { return }
        built = true
        probeRebuilds += 1
        rows = newRows
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for row in rows {
            let view: NSView
            switch row {
            case .header(let open, let count, let needsYou):
                header.configure(open: open, count: count, needsYou: needsYou)
                continue
            case .modeSwitch:
                continue
            case .host(let name, let open, let count, let needsYou):
                view = AgentHostRowView(name: name, open: open, count: count, needsYou: needsYou) { [weak self] in
                    guard let self else { return }
                    var next = self.state
                    let key = AgentListViewState.key(name)
                    if next.openHosts.contains(key) { next.openHosts.remove(key) } else { next.openHosts.insert(key) }
                    self.onStateChange(next)
                }
            case .agent(let entry, let showHost):
                view = AgentRowView(entry: entry, indented: !showHost,
                                    detail: showHost ? AgentList.hostTitle(entry.host) : AgentList.stateLabel(entry.badge)) { [weak self] in
                    self?.onReveal(entry.paneId)
                }
            }
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        invalidateIntrinsicContentSize()
    }

    func probeRows() -> [AgentRowView] { stack.arrangedSubviews.compactMap { $0 as? AgentRowView } }
    func probeHostRows() -> [AgentHostRowView] { stack.arrangedSubviews.compactMap { $0 as? AgentHostRowView } }
    var probeHeader: AgentListHeaderView { header }
}

/// One line that acts on a click anywhere on it (subviews never take the
/// mouse), exactly once per click.
class AgentClickRow: NSView {
    var onClick: () -> Void = {}
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }

    /// A label that truncates on one line and gives way first.
    static func line(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                     color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.usesSingleLineMode = true
        label.cell?.wraps = false
        label.cell?.truncatesLastVisibleLine = true
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return label
    }

    /// The right-hand part (count, state, host): never truncated.
    static func trailing(_ text: String, color: NSColor = .secondaryLabelColor) -> NSTextField {
        let label = line(text, size: 11, color: color)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .horizontal)
        return label
    }

    static func disclosure(_ open: Bool) -> NSTextField {
        let mark = line(open ? "▾" : "▸", size: 9, color: .secondaryLabelColor)
        mark.setContentCompressionResistancePriority(.required, for: .horizontal)
        mark.widthAnchor.constraint(equalToConstant: 10).isActive = true
        return mark
    }

    /// "●1" in orange when anything here needs you, else nothing.
    static func needsYouMark(_ count: Int) -> NSTextField? {
        guard count > 0 else { return nil }
        return trailing("● \(count)", color: .systemOrange)
    }

    /// Lays out the row's one line. Adds constraints only to the new line
    /// stack (removed with it on the header's re-configure), never to the
    /// row itself: rows set their height once, when made.
    func lay(_ views: [NSView], leading: CGFloat) {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.spacing = 5
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leading),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
}

/// `▸ AGENTS            7 · ● 1`
final class AgentListHeaderView: AgentClickRow {
    private(set) var open = false
    private(set) var count = 0
    private(set) var needsYou = 0
    func configure(open: Bool, count: Int, needsYou: Int) {
        self.open = open
        self.count = count
        self.needsYou = needsYou
        subviews.forEach { $0.removeFromSuperview() }
        let title = Self.line("AGENTS", size: 10, weight: .semibold, color: .tertiaryLabelColor)
        var views: [NSView] = [Self.disclosure(open), title, Self.trailing("\(count)", color: .tertiaryLabelColor)]
        if let mark = Self.needsYouMark(needsYou) { views.append(mark) }
        lay(views, leading: 4)
        toolTip = open ? "Hide agents" : "Show agents"
    }
    var probeNeedsYouText: String? {
        needsYou > 0 ? "● \(needsYou)" : nil
    }
}

/// `▸ zeus                ● 1 · 2`
final class AgentHostRowView: AgentClickRow {
    let name: String?
    let open: Bool
    let count: Int
    let needsYou: Int
    init(name: String?, open: Bool, count: Int, needsYou: Int, onClick: @escaping () -> Void) {
        self.name = name
        self.open = open
        self.count = count
        self.needsYou = needsYou
        super.init(frame: .zero)
        self.onClick = onClick
        translatesAutoresizingMaskIntoConstraints = false
        var views: [NSView] = [Self.disclosure(open), Self.line(AgentList.hostTitle(name), size: 12)]
        if let mark = Self.needsYouMark(needsYou) { views.append(mark) }
        views.append(Self.trailing("\(count)"))
        heightAnchor.constraint(equalToConstant: AgentListView.rowHeight).isActive = true
        lay(views, leading: 4)
        toolTip = "\(AgentList.hostTitle(name)): \(count) agent\(count == 1 ? "" : "s")"
            + (needsYou > 0 ? ", \(needsYou) need\(needsYou == 1 ? "s" : "") you" : "")
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// Rows list top-down inside the scroll view.
final class FlippedStackView: NSStackView {
    override var isFlipped: Bool { true }
}

final class AgentRowView: AgentClickRow {
    let entry: AgentListEntry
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

    /// `indented`: under a host row. `detail`: the state (under a host) or
    /// the host (All), right-aligned and never truncated.
    init(entry: AgentListEntry, indented: Bool = false, detail: String? = nil, onClick: @escaping () -> Void) {
        self.entry = entry
        label = Self.line("\(entry.kind.rawValue) — \(entry.label)", size: 11)
        super.init(frame: .zero)
        self.onClick = onClick
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.layer?.backgroundColor = Self.color(for: entry.badge).cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
        ])
        var views: [NSView] = [dot, label]
        if let detail { views.append(Self.trailing(detail)) }
        heightAnchor.constraint(equalToConstant: AgentListView.rowHeight).isActive = true
        lay(views, leading: indented ? 20 : 6)
        toolTip = AgentList.menuTitle(entry)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        dot.layer?.backgroundColor = Self.color(for: entry.badge).cgColor
    }

}
