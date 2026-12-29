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
    /// Row views not shown right now, kept for reuse (see `rebuild`).
    private var spareHostRows: [AgentHostRowView] = []
    private var spareAgentRows: [AgentRowView] = []
    static let maxSpareRows = 64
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
        // Founder report 2026-12-27 (memterm at 2.4 GB): on macOS 26 each label
        // made and added here leaves ~3 AppKit dependency records on this stack
        // for good, freed or not. Remaking every row on each badge change, in
        // every window, held 6 million of them after 11 days. Rows are reused
        // and re-configured; a view is made only when the list grows.
        // Rows that drop out are kept as spares (Codex review 2026-12-27: an
        // agent leaving and coming back must not make new rows either).
        var hostPool = stack.arrangedSubviews.compactMap { $0 as? AgentHostRowView } + spareHostRows
        var agentPool = stack.arrangedSubviews.compactMap { $0 as? AgentRowView } + spareAgentRows
        var shown: [NSView] = []
        for row in rows {
            switch row {
            case .header(let open, let count, let needsYou):
                header.configure(open: open, count: count, needsYou: needsYou)
            case .modeSwitch:
                continue
            case .host(let name, let open, let count, let needsYou):
                let view = hostPool.isEmpty ? AgentHostRowView() : hostPool.removeFirst()
                view.configure(name: name, open: open, count: count, needsYou: needsYou) { [weak self] in
                    guard let self else { return }
                    var next = self.state
                    let key = AgentListViewState.key(name)
                    if next.openHosts.contains(key) { next.openHosts.remove(key) } else { next.openHosts.insert(key) }
                    self.onStateChange(next)
                }
                shown.append(view)
            case .agent(let entry, let showHost):
                let view = agentPool.isEmpty ? AgentRowView() : agentPool.removeFirst()
                view.configure(entry: entry, indented: !showHost,
                               detail: showHost ? AgentList.hostTitle(entry.host) : AgentList.stateLabel(entry.badge)) { [weak self] in
                    self?.onReveal(entry.paneId)
                }
                shown.append(view)
            }
        }
        for view in hostPool as [NSView] + agentPool {
            view.removeFromSuperview()
            (view as? AgentClickRow)?.park()
        }
        spareHostRows = Array(hostPool.prefix(Self.maxSpareRows))
        spareAgentRows = Array(agentPool.prefix(Self.maxSpareRows))
        for (index, view) in shown.enumerated() {
            if view.superview !== stack {
                stack.insertArrangedSubview(view, at: index)
                view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            } else if stack.arrangedSubviews.firstIndex(of: view) != index {
                stack.insertArrangedSubview(view, at: index)
            }
        }
        invalidateIntrinsicContentSize()
    }

    func probeRows() -> [AgentRowView] { stack.arrangedSubviews.compactMap { $0 as? AgentRowView } }
    func probeHostRows() -> [AgentHostRowView] { stack.arrangedSubviews.compactMap { $0 as? AgentHostRowView } }
    var probeHeader: AgentListHeaderView { header }
    /// Every label the list shows (header and rows), hidden ones included.
    var probeLabelObjects: [NSTextField] {
        let rows = stack.arrangedSubviews.compactMap { $0 as? AgentClickRow }
        return ([header] + rows).flatMap(\.probeLabels)
    }
    var probeLabelIds: Set<ObjectIdentifier> { Set(probeLabelObjects.map(ObjectIdentifier.init)) }
}

/// One line that acts on a click anywhere on it (subviews never take the
/// mouse), exactly once per click.
class AgentClickRow: NSView {
    var onClick: () -> Void = {}
    /// Set aside as a spare: it must not act on a click for what it last showed.
    func park() { onClick = {}; target = nil }
    /// What a click on this row acts on (a pane or a host). A press whose row
    /// is reassigned to something else before the release does nothing (Codex
    /// review 2026-12-27: a status change can reorder the list mid-click).
    var target: String? {
        didSet { if target != oldValue { identity &+= 1 } }
    }
    private var identity = 0
    private var pressedIdentity: Int?
    /// The labels this row owns, for the UI probe.
    var probeLabels: [NSTextField] { descendants(of: NSTextField.self) }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { pressedIdentity = identity }
    override func mouseUp(with event: NSEvent) {
        let pressed = pressedIdentity
        pressedIdentity = nil
        guard pressed == identity else { return }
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

    /// Lays out the row's one line, once, when the row is made (rows are
    /// re-configured in place, never re-laid: see `AgentListView.rebuild`).
    /// Returns the leading constraint so a row can change its indent.
    @discardableResult
    func lay(_ views: [NSView], leading: CGFloat) -> NSLayoutConstraint {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.spacing = 5
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        let leadingConstraint = row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leading)
        NSLayoutConstraint.activate([
            leadingConstraint,
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        return leadingConstraint
    }

    static func setDisclosure(_ mark: NSTextField, open: Bool) {
        mark.stringValue = open ? "▾" : "▸"
    }

    /// Shows "● n" in the mark, or hides it when nothing needs you.
    static func setNeedsYou(_ mark: NSTextField, _ count: Int) {
        mark.stringValue = "● \(count)"
        mark.isHidden = count == 0
    }
}

/// `▸ AGENTS            7 · ● 1`
final class AgentListHeaderView: AgentClickRow {
    private(set) var open = false
    private(set) var count = 0
    private(set) var needsYou = 0
    private let disclosureMark = AgentClickRow.disclosure(false)
    private let title = AgentClickRow.line("AGENTS", size: 10, weight: .semibold, color: .tertiaryLabelColor)
    private let countLabel = AgentClickRow.trailing("0", color: .tertiaryLabelColor)
    private let needsYouLabel = AgentClickRow.trailing("", color: .systemOrange)

    init() {
        super.init(frame: .zero)
        lay([disclosureMark, title, countLabel, needsYouLabel], leading: 4)
        configure(open: false, count: 0, needsYou: 0)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var probeLabels: [NSTextField] { [disclosureMark, title, countLabel, needsYouLabel] }

    func configure(open: Bool, count: Int, needsYou: Int) {
        self.open = open
        self.count = count
        self.needsYou = needsYou
        Self.setDisclosure(disclosureMark, open: open)
        countLabel.stringValue = "\(count)"
        Self.setNeedsYou(needsYouLabel, needsYou)
        toolTip = open ? "Hide agents" : "Show agents"
    }
    var probeNeedsYouText: String? {
        needsYou > 0 ? "● \(needsYou)" : nil
    }
}

/// `▸ zeus                ● 1 · 2`
final class AgentHostRowView: AgentClickRow {
    private(set) var name: String?
    private(set) var open = false
    private(set) var count = 0
    private(set) var needsYou = 0
    private let disclosureMark = AgentClickRow.disclosure(false)
    private let nameLabel = AgentClickRow.line("", size: 12)
    private let needsYouLabel = AgentClickRow.trailing("", color: .systemOrange)
    private let countLabel = AgentClickRow.trailing("0")

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: AgentListView.rowHeight).isActive = true
        lay([disclosureMark, nameLabel, needsYouLabel, countLabel], leading: 4)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var probeLabels: [NSTextField] { [disclosureMark, nameLabel, needsYouLabel, countLabel] }

    func configure(name: String?, open: Bool, count: Int, needsYou: Int, onClick: @escaping () -> Void) {
        self.name = name
        self.open = open
        self.count = count
        self.needsYou = needsYou
        self.onClick = onClick
        target = "host:" + AgentListViewState.key(name)
        Self.setDisclosure(disclosureMark, open: open)
        nameLabel.stringValue = AgentList.hostTitle(name)
        Self.setNeedsYou(needsYouLabel, needsYou)
        countLabel.stringValue = "\(count)"
        toolTip = "\(AgentList.hostTitle(name)): \(count) agent\(count == 1 ? "" : "s")"
            + (needsYou > 0 ? ", \(needsYou) need\(needsYou == 1 ? "s" : "") you" : "")
    }
}

/// Rows list top-down inside the scroll view.
final class FlippedStackView: NSStackView {
    override var isFlipped: Bool { true }
}

final class AgentRowView: AgentClickRow {
    private(set) var entry = AgentListEntry(paneId: "", kind: .claude, badge: .none, label: "",
                                            workspaceName: "", workspaceOrder: 0, tabOrder: 0)
    private let dot = NSView()
    private let label = AgentClickRow.line("", size: 11)
    private let detailLabel = AgentClickRow.trailing("")
    private var leading: NSLayoutConstraint!

    static func color(for badge: AgentBadge) -> NSColor {
        switch badge {
        case .blocked: return .systemOrange
        case .done: return .systemGreen
        case .working: return .controlAccentColor
        case .none: return .tertiaryLabelColor
        }
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
        ])
        heightAnchor.constraint(equalToConstant: AgentListView.rowHeight).isActive = true
        leading = lay([dot, label, detailLabel], leading: 6)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var probeLabels: [NSTextField] { [label, detailLabel] }

    /// `indented`: under a host row. `detail`: the state (under a host) or
    /// the host (All), right-aligned and never truncated.
    func configure(entry: AgentListEntry, indented: Bool = false, detail: String? = nil, onClick: @escaping () -> Void) {
        self.entry = entry
        self.onClick = onClick
        target = "pane:" + entry.paneId
        label.stringValue = "\(entry.kind.rawValue) — \(entry.label)"
        detailLabel.stringValue = detail ?? ""
        detailLabel.isHidden = detail == nil
        leading.constant = indented ? 20 : 6
        paintDot()
        toolTip = AgentList.menuTitle(entry)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paintDot()
    }

    /// Dynamic system colors resolve under this row's appearance (as
    /// WorkspaceBar's badges do), not whatever appearance is current.
    private func paintDot() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            dot.layer?.backgroundColor = Self.color(for: entry.badge).cgColor
        }
    }

}
