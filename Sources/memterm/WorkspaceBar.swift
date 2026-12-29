import AppKit
import MemtermCore

// Founder UX stage (2026-08-31): "i would almost expect to be able to see the
// workspaces and then click on the name to change vs right clicking" — and
// then: "workspaces should be on top then tabs below it".
//
// The workspace bar: a 26 pt strip, row 1 of the custom chrome
// (WindowHostController hosts it as a PLAIN subview above our TabStripView —
// the custom-tab-chrome stage; the titlebar-accessory homes of earlier
// stages, and their height/stacking caveats, are gone). Because the bar is
// plain chrome now, the host passes the traffic-light clearance as
// leadingInset (AppKit no longer insets it for free) and window.title stays
// synced on the host. All workspaces render as chips (color dot + name):
// the active one visually distinct, parked ones dimmed with "(parked)",
// plus a "+" to create one.
//
//   click a chip           = switch to it (a PARKED chip ignores clicks —
//                            reopen is right-click ▸ Reopen only); a single
//                            click on the ACTIVE chip is a no-op (already
//                            active — founder polish 2026-09-01: single-click
//                            rename fired accidentally too often)
//   double-click a chip    = inline rename (label swaps for a text field —
//                            Enter/focus-loss commits, Esc cancels; no dialog)
//   right-click a chip     = that workspace's menu (Rename, Color, Park/
//                            Reopen, Delete…)
//
// The bar is additive: the gear's workspace popup, ⌃⌘n keys, and the Shell
// menu all keep working. Always visible; `workspace_bar = false` hides it.

final class WorkspaceBarView: NSVisualEffectView {
    /// Reference-design row height; the live height is ChromeMetrics'
    /// workspaceBarHeight (the host owns the constraint).
    static let height: CGFloat = CGFloat(ChromeMetrics.reference.workspaceBarHeight)
    private var metrics = ChromeMetrics.reference

    private unowned let app: MemtermAppDelegate
    private let stack = NSStackView()
    private let addButton = NSButton()
    private let separator = NSView()
    /// Founder request: the bar names itself so the chips are self-explanatory.
    private let titleLabel: NSTextField = {
        let label = NSTextField(labelWithString: "Workspaces:")
        label.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        label.textColor = .tertiaryLabelColor
        return label
    }()
    private var chipsById: [String: WorkspaceChipView] = [:]
    private let leadingInset: CGFloat
    /// Founder bug 2026-10-24: chips that don't fit move here (the
    /// compaction plan's last step) instead of holding the window wide.
    private let overflowButton = NSButton()
    /// Trailing clearance for the gear (see the constraints in init).
    private static let trailingClearance: CGFloat = 44
    private var currentPlan: WorkspaceBarCompaction.Plan?
    private var plannedWidth: CGFloat = -1
    /// Spec 2026-10-02 §3/§7: the same bar lays out as a top row or as a
    /// left/right sidebar column. The host moves the view; this lays it out.
    private(set) var position: WorkspaceBarPosition = .top
    private var horizontalLayout: [NSLayoutConstraint] = []
    private var verticalLayout: [NSLayoutConstraint] = []
    /// Sidebar: every chip spans the column's width.
    private var chipWidthConstraints: [NSLayoutConstraint] = []
    private var verticalPlan: WorkspaceBarCompaction.VerticalPlan?
    private var plannedHeight: CGFloat = -1
    /// Sidebar column padding.
    private static let sidebarPadding: CGFloat = 8
    /// Founder 2026-12-17: sidebar sections collapse (remembered across
    /// launches, in the state store so probe worlds keep their own), and a
    /// section's workspaces sit indented under its header. One set for every
    /// window's sidebar.
    private static let collapsedKey = "sidebar.collapsed_sections"
    private static var collapsedCache: Set<String>?
    private(set) var collapsedSections: Set<String> {
        get {
            if let cached = Self.collapsedCache { return cached }
            let saved = app.memory?.store.getMeta(Self.collapsedKey) ?? ""
            let set = Set(saved.split(separator: "\n").map(String.init))
            Self.collapsedCache = set
            return set
        }
        set {
            Self.collapsedCache = newValue
            app.memory?.store.setMeta(Self.collapsedKey, newValue.sorted().joined(separator: "\n"))
        }
    }
    private var sectionHeaders: [String: HostSectionHeader] = [:]
    /// The sections as last drawn (empty when the sidebar shows no headers).
    private var drawnSections: [WorkspaceSections.Section] = []
    private var drawnActiveId = ""
    static let sectionIndent: CGFloat = 12

    /// `leadingInset`: where the chip row starts. Under the custom chrome the
    /// bar is the TOP chrome row of a plain window, so the host passes the
    /// traffic-light clearance (the titlebar-accessory era got that inset
    /// from AppKit for free).
    init(app: MemtermAppDelegate, leadingInset: CGFloat = 10) {
        self.app = app
        self.leadingInset = leadingInset
        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: Self.height))
        material = .headerView
        blendingMode = .withinWindow
        state = .followsWindowActiveState

        // Hairline under the bar so it reads as chrome, not terminal content.
        separator.wantsLayer = true
        separator.layer?.backgroundColor = NSColor.separatorColor.cgColor
        separator.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
        separator.autoresizingMask = [.width, .maxYMargin]
        addSubview(separator)

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        // The row must never set the window's minimum width: when it is
        // short of room it compacts (relayoutChips), and past the last step
        // it clips rather than pushing back on the window.
        stack.setClippingResistancePriority(.defaultLow, for: .horizontal)
        addSubview(stack)

        overflowButton.title = ""
        overflowButton.image = NSImage(systemSymbolName: "chevron.right.2",
                                       accessibilityDescription: "More Workspaces")
        overflowButton.isBordered = false
        overflowButton.setButtonType(.momentaryChange)
        overflowButton.contentTintColor = .secondaryLabelColor
        overflowButton.toolTip = "More workspaces"
        overflowButton.target = self
        overflowButton.action = #selector(showOverflowMenu(_:))
        overflowButton.translatesAutoresizingMaskIntoConstraints = false
        overflowButton.isHidden = true

        addButton.title = ""
        addButton.image = NSImage(systemSymbolName: "plus",
                                  accessibilityDescription: "New Workspace")
        addButton.isBordered = false
        addButton.setButtonType(.momentaryChange)
        addButton.contentTintColor = .secondaryLabelColor
        addButton.toolTip = "New Workspace or Host"
        addButton.target = self
        addButton.action = #selector(showAddMenu(_:))
        addButton.translatesAutoresizingMaskIntoConstraints = false

        // Trailing clearance 44: the bar row shares its trailing edge with
        // the gear button (the old .right accessory, now a chrome subview) —
        // chips must never crowd under it. Leading comes from the host
        // (traffic-light clearance when this is the top chrome row).
        // centerY constant is POSITIVE-DOWN in AppKit autolayout: -0.5 lifts
        // the chip row half a point so it centers in the 25pt band ABOVE the
        // 1pt bottom hairline (the old +0.5 rode the pills 1pt low — founder
        // screenshot 2026-09-01; the probe's chip-vertical-centering step
        // gates this on rendered pixels now).
        horizontalLayout = [
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingInset),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -0.5),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor,
                                            constant: -Self.trailingClearance),
        ]
        // Sidebar: a top-down column, padded, chips at full column width.
        verticalLayout = [
            stack.topAnchor.constraint(equalTo: topAnchor, constant: Self.sidebarPadding),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.sidebarPadding),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.sidebarPadding),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor,
                                          constant: -Self.sidebarPadding),
        ]
        stack.setClippingResistancePriority(.defaultLow, for: .vertical)
        NSLayoutConstraint.activate(horizontalLayout)
    }

    /// Moves the bar between its top-row and sidebar layouts. The host has
    /// already put the view in the right container; this re-lays the chips.
    func setPosition(_ newPosition: WorkspaceBarPosition) {
        guard newPosition != position else { return }
        position = newPosition
        let vertical = newPosition.axis == .vertical
        NSLayoutConstraint.deactivate(vertical ? horizontalLayout : verticalLayout)
        NSLayoutConstraint.activate(vertical ? verticalLayout : horizontalLayout)
        stack.orientation = vertical ? .vertical : .horizontal
        stack.alignment = vertical ? .leading : .centerY
        stack.spacing = vertical ? 4 : 6
        titleLabel.stringValue = vertical ? "Workspaces" : "Workspaces:"
        // A sidebar chip's name gets the whole column (the top bar's 220 pt
        // cap would contradict the column width at large chrome sizes).
        for chip in chipsById.values { chip.spansColumn = vertical }
        layoutSeparator()
        applyChipWidthConstraints()
        currentPlan = nil
        verticalPlan = nil
        plannedWidth = -1
        plannedHeight = -1
        if !vertical {
            // Back on top: every chip starts from full again; the
            // horizontal plan re-compacts as needed.
            for chip in chipsById.values { chip.isHidden = false; chip.setDisplay(mode: .full, maxWidth: nil) }
        }
        needsLayout = true
        relayoutChips(force: true)
    }

    /// The hairline sits on the edge that faces the terminal: under a top
    /// bar, on the inner side of a sidebar.
    private func layoutSeparator() {
        switch position {
        case .top:
            separator.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
            separator.autoresizingMask = [.width, .maxYMargin]
        case .left:
            separator.frame = NSRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height)
            separator.autoresizingMask = [.height, .minXMargin]
        case .right:
            separator.frame = NSRect(x: 0, y: 0, width: 1, height: bounds.height)
            separator.autoresizingMask = [.height, .maxXMargin]
        }
    }

    /// Sidebar chips span the stack's width; on top they size to content.
    private func applyChipWidthConstraints() {
        NSLayoutConstraint.deactivate(chipWidthConstraints)
        chipWidthConstraints = []
        guard position.axis == .vertical else { return }
        for chip in stack.arrangedSubviews.compactMap({ $0 as? WorkspaceChipView }) {
            chipWidthConstraints.append(chip.widthAnchor.constraint(equalTo: stack.widthAnchor))
        }
        NSLayoutConstraint.activate(chipWidthConstraints)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        separator.layer?.backgroundColor = NSColor.separatorColor.cgColor
    }

    /// Chrome-row placement: empty bar space acts as titlebar — dragging
    /// the window by it must keep working (chips opt out; they handle clicks).
    override var mouseDownCanMoveWindow: Bool { true }

    /// FR-58 spirit: right-click on empty bar space still reaches "create".
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu(title: "Workspaces")
        let item = NSMenuItem(title: "New Workspace…",
                              action: #selector(MemtermAppDelegate.newWorkspaceAction(_:)),
                              keyEquivalent: "")
        item.target = app
        menu.addItem(item)
        return menu
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Rebuilds the chip row. Chip views are reused by workspace id so an
    /// in-progress inline rename survives unrelated refreshes. `activity`:
    /// per-workspace output marks (founder UX: a hidden workspace's chip
    /// pulses while output flows, keeps an unseen ring after).
    /// A structural rebuild requested while a rename editor was open —
    /// replayed by editingEnded() (founder 2026-09-19: rebuilding the row
    /// pulled the editing chip out of the window, which ends the edit).
    private var pendingUpdate: (workspaces: [WorkspaceRow], activeId: String,
                                activity: [String: TabActivityState])?

    /// Founder report 2026-12-16 ("memterm is lagging"): pty output only
    /// moves activity marks, so the chips change their dot and ring in place
    /// (no store read, no chip reconfigure, no relayout). A refresh held for
    /// a drag or an open rename gets the new marks too.
    func updateActivity(_ state: (String) -> TabActivityState) {
        if let pending = pendingUpdate {
            var activity: [String: TabActivityState] = [:]
            for row in pending.workspaces { activity[row.id] = state(row.id) }
            pendingUpdate = (pending.workspaces, pending.activeId, activity)
        }
        for (id, chip) in chipsById { chip.showActivity(state(id)) }
    }

    /// FR-61: repaint each chip's agent mark in place.
    /// Codex review 2026-12-27: only the workspaces whose roll-up moved.
    func refreshAgentBadges(_ workspaceIds: Set<String>) {
        for id in workspaceIds { chipsById[id]?.refreshAgentBadge() }
    }

    /// FR-66: unread agent mail per workspace, shown on its chip.
    func showMailCounts(_ counts: [String: Int]) {
        for (id, chip) in chipsById { chip.mailCount = counts[id] ?? 0 }
    }

    /// Full refreshes so far (the UI probe checks output never causes one).
    private(set) var probeFullUpdates = 0

    /// Codex review 2026-12-27: bar-side reads of the host enrollments (the
    /// refresh passes one shared snapshot, so a refresh adds none here).
    nonisolated(unsafe) static var probeEnrollmentReads = 0
    private func readEnrollments() -> [HostEnrollmentRow] {
        Self.probeEnrollmentReads += 1
        return app.memory?.store.hostEnrollments() ?? []
    }

    func update(workspaces: [WorkspaceRow], activeId: String,
                activity: [String: TabActivityState] = [:], hosts snapshot: [HostEnrollmentRow]? = nil) {
        probeFullUpdates += 1
        // A chip is being dragged: the preview is the truth until release
        // (Codex review 2026-12-07), so refreshes wait.
        if chipDragParticipants != nil {
            pendingUpdate = (workspaces, activeId, activity)
            return
        }
        let metrics = app.chromeMetrics
        if metrics != self.metrics { applyMetrics(metrics) }
        // Same workspaces in the same order: reconfigure the chips IN PLACE.
        // No view churn, so an in-progress inline rename keeps its editor
        // (removing a view that holds the first responder ends editing).
        let currentIds = stack.arrangedSubviews.compactMap { ($0 as? WorkspaceChipView)?.workspaceId }
        let hosts = snapshot ?? readEnrollments()
        let sections = sectionSignature(workspaces, hosts: hosts)
        if currentIds == renderedOrder(workspaces, hosts: hosts), sections == lastSections {
            noteSections(workspaces, activeId: activeId, hosts: hosts)
            for workspace in workspaces {
                guard let chip = chipsById[workspace.id] else { continue }
                chip.apply(metrics: metrics)
                chip.configure(name: workspace.name,
                               color: MemtermAppDelegate.nsColor(hex: workspace.color),
                               isActive: workspace.id == activeId,
                               isParked: workspace.isParked,
                               activity: activity[workspace.id] ?? .idle)
            }
            relayoutChips(force: true)  // a rename or switch changes widths
            return
        }
        // The set or order changed: a rebuild is needed — but never under an
        // open rename. Defer it until the edit ends.
        if chipsById.values.contains(where: { $0.probeIsEditing }) {
            pendingUpdate = (workspaces, activeId, activity)
            return
        }
        pendingUpdate = nil
        mtdrag("rebuild")
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        stack.addArrangedSubview(titleLabel)
        lastSections = sections
        var kept: [String: WorkspaceChipView] = [:]
        let vertical = position.axis == .vertical
        let grouped = WorkspaceSections.group(rows: workspaces, hosts: hosts.map { ($0.id, $0.label) })
        // The sidebar shows This Mac and each host as sections (headers only
        // once a host exists); the top bar badges host workspaces instead.
        let showsSections = vertical && !hosts.isEmpty
        let ordered: [(header: WorkspaceSections.Section?, row: WorkspaceRow?)] = showsSections
            ? grouped.flatMap { section in [(section, nil)] + section.rows.map { (nil, $0) } }
            : workspaces.map { (nil, $0) }
        noteSections(workspaces, activeId: activeId, hosts: hosts)
        // Codex review 2026-12-27: headers are pooled by section key and
        // reconfigured in place — remaking them left AppKit dependency
        // records on this long-lived bar for every label ever created.
        let pooled = sectionHeaders
        sectionHeaders = [:]
        for entry in ordered {
            if let section = entry.header {
                let key = section.key
                let header = pooled[key] ?? HostSectionHeader(app: app)
                header.configure(section: section,
                                 enrollment: hosts.first { $0.id == section.hostId },
                                 collapsed: collapsedSections.contains(key)) { [weak self] in
                    self?.toggleSection(key)
                }
                sectionHeaders[key] = header
                stack.addArrangedSubview(header)
                continue
            }
            guard let workspace = entry.row else { continue }
            let chip = chipsById[workspace.id] ?? WorkspaceChipView(app: app,
                                                                    workspaceId: workspace.id)
            chip.hostBadge = vertical ? nil : hosts.first { $0.id == workspace.hostEnrollmentId }?.label
            chip.sectionKey = grouped.first { $0.rows.contains { $0.id == workspace.id } }?.hostId ?? ""
            chip.spansColumn = position.axis == .vertical
            chip.indent = showsSections ? Self.sectionIndent : 0
            chip.apply(metrics: metrics)
            chip.configure(name: workspace.name,
                           color: MemtermAppDelegate.nsColor(hex: workspace.color),
                           isActive: workspace.id == activeId,
                           isParked: workspace.isParked,
                           activity: activity[workspace.id] ?? .idle)
            kept[workspace.id] = chip
            stack.addArrangedSubview(chip)
        }
        chipsById = kept
        stack.addArrangedSubview(overflowButton)
        stack.addArrangedSubview(addButton)
        applyChipWidthConstraints()
        relayoutChips(force: true)
    }

    // MARK: - Compaction (founder bug 2026-10-24)

    override func layout() {
        super.layout()
        relayoutChips(force: false)
    }

    /// Fits the chips into the bar's current width with
    /// WorkspaceBarCompaction's plan (title, then initials, then dots, then
    /// the active name, then overflow). Runs on every width change and every
    /// update; a no-op when neither the width nor the plan changed.
    private func relayoutChips(force: Bool) {
        if position.axis == .vertical {
            relayoutSidebar(force: force)
            return
        }
        let width = bounds.width
        guard force || width != plannedWidth else { return }
        plannedWidth = width
        let chips = stack.arrangedSubviews.compactMap { $0 as? WorkspaceChipView }
        guard !chips.isEmpty else { return }
        let available = Double(width - leadingInset - Self.trailingClearance)
        let plan = WorkspaceBarCompaction.plan(
            available: available,
            titleWidth: Double(titleLabel.intrinsicContentSize.width),
            addWidth: Double(addButton.intrinsicContentSize.width),
            overflowWidth: Double(overflowButton.intrinsicContentSize.width),
            spacing: Double(stack.spacing),
            minActiveWidth: Double(WorkspaceChipView.minimumActiveWidth(metrics)),
            chips: chips.map { chip in
                WorkspaceBarCompaction.Chip(
                    id: chip.workspaceId,
                    fullWidth: Double(chip.naturalWidth(for: .full)),
                    initialsWidth: Double(chip.naturalWidth(for: .initials)),
                    dotWidth: Double(chip.naturalWidth(for: .dot)),
                    isActive: chip.isActive)
            })
        guard force || plan != currentPlan else { return }
        currentPlan = plan
        titleLabel.isHidden = !plan.showTitle
        for chip in chips {
            // Never compact or hide a chip mid-rename: its editor is up.
            if chip.probeIsEditing { continue }
            chip.isHidden = plan.overflow.contains(chip.workspaceId)
            chip.setDisplay(mode: plan.modes[chip.workspaceId] ?? .full,
                            maxWidth: chip.isActive ? plan.activeMaxWidth.map { CGFloat($0) } : nil)
        }
        overflowButton.isHidden = plan.overflow.isEmpty
    }

    /// Sidebar fit: chips keep their full names (truncated to the column)
    /// and the ones that don't fit the height move into overflow
    /// (WorkspaceBarCompaction.verticalPlan; the active chip never does).
    private func relayoutSidebar(force: Bool) {
        let height = bounds.height
        let width = bounds.width
        guard force || height != plannedHeight || width != plannedWidth else { return }
        let widthChanged = width != plannedWidth
        plannedHeight = height
        plannedWidth = width
        let allChips = stack.arrangedSubviews.compactMap { $0 as? WorkspaceChipView }
        guard !allChips.isEmpty else { return }
        let folded = WorkspaceSections.hiddenByCollapse(drawnSections, collapsed: collapsedSections,
                                                        activeId: drawnActiveId)
        for chip in allChips where folded.contains(chip.workspaceId) && !chip.probeIsEditing { chip.isHidden = true }
        let chips = allChips.filter { !folded.contains($0.workspaceId) }
        guard !chips.isEmpty else {
            overflowButton.isHidden = true
            return
        }
        let plan = WorkspaceBarCompaction.verticalPlan(
            available: Double(height - 2 * Self.sidebarPadding),
            // Section headers take room too: counted with the title.
            titleHeight: Double(titleLabel.intrinsicContentSize.height)
                + stack.arrangedSubviews.compactMap { $0 as? HostSectionHeader }
                    .reduce(0) { $0 + Double($1.fittingSize.height) + Double(stack.spacing) },
            addHeight: Double(addButton.intrinsicContentSize.height),
            overflowHeight: Double(overflowButton.intrinsicContentSize.height),
            chipHeight: Double(metrics.chipHeight),
            spacing: Double(stack.spacing),
            chips: chips.map { ($0.workspaceId, $0.isActive) })
        guard force || widthChanged || plan != verticalPlan else { return }
        verticalPlan = plan
        titleLabel.isHidden = !plan.showTitle
        for chip in chips {
            if chip.probeIsEditing { continue }
            chip.isHidden = plan.overflow.contains(chip.workspaceId)
            chip.setDisplay(mode: .full, maxWidth: nil)
        }
        overflowButton.isHidden = plan.overflow.isEmpty
    }

    /// The ids in the overflow menu, whichever axis is laid out.
    private var overflowIds: [String] {
        position.axis == .vertical ? (verticalPlan?.overflow ?? []) : (currentPlan?.overflow ?? [])
    }

    @objc private func showOverflowMenu(_ sender: NSButton) {
        let menu = NSMenu(title: "More Workspaces")
        for id in overflowIds {
            guard let chip = chipsById[id] else { continue }
            let item = NSMenuItem(title: chip.workspaceName,
                                  action: #selector(switchFromOverflow(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            item.image = chip.menuDotImage
            menu.addItem(item)
        }
        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    @objc private func switchFromOverflow(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        DispatchQueue.main.async { [weak app] in app?.switchToWorkspace(id) }
    }

    /// MEMTERM_UI_PROBE support: the plan the bar is drawing right now.
    func probeCompactionPlan() -> WorkspaceBarCompaction.Plan? { currentPlan }

    /// MEMTERM_UI_PROBE support: the sidebar plan (vertical axis only).
    func probeSidebarPlan() -> WorkspaceBarCompaction.VerticalPlan? { verticalPlan }

    /// MEMTERM_UI_PROBE support: the visible row's right edge, bar coords.
    func probeRowMaxX() -> CGFloat {
        stack.arrangedSubviews.filter { !$0.isHidden }
            .map { $0.convert($0.bounds, to: self).maxX }.max() ?? 0
    }

    // MARK: Hosts sections (2026-12-07)

    private var lastSections: [String] = []

    /// The sections the sidebar draws (none on the top bar, or before any
    /// host exists), for collapse.
    private func noteSections(_ workspaces: [WorkspaceRow], activeId: String, hosts: [HostEnrollmentRow]) {
        drawnActiveId = activeId
        drawnSections = position.axis == .vertical && !hosts.isEmpty
            ? WorkspaceSections.group(rows: workspaces, hosts: hosts.map { ($0.id, $0.label) }) : []
    }

    /// Chevron on a section header: fold or unfold it, and remember.
    func toggleSection(_ key: String) {
        if collapsedSections.contains(key) { collapsedSections.remove(key) } else { collapsedSections.insert(key) }
        // Every window's sidebar redraws (the set is part of the section
        // signature, so their headers rebuild with the new chevron).
        app.refreshWorkspaceChips()
    }

    /// MEMTERM_UI_PROBE support: a section's header, by key.
    func probeSectionHeader(_ key: String) -> HostSectionHeader? { sectionHeaders[key] }

    /// Chip order as drawn: grouped by section in the sidebar (once hosts
    /// exist), switcher order otherwise.
    private func renderedOrder(_ workspaces: [WorkspaceRow], hosts: [HostEnrollmentRow]) -> [String] {
        guard position.axis == .vertical, !hosts.isEmpty else { return workspaces.map(\.id) }
        return WorkspaceSections.group(rows: workspaces, hosts: hosts.map { ($0.id, $0.label) }).flatMap { $0.rows.map(\.id) }
    }

    /// What decides the section layout: hosts (with their connection state)
    /// and each workspace's place.
    private func sectionSignature(_ workspaces: [WorkspaceRow], hosts: [HostEnrollmentRow]) -> [String] {
        let status = HostConnectCoordinator.shared.status
        return [position.axis == .vertical ? "v" : "h", "collapsed:" + collapsedSections.sorted().joined(separator: ",")]
            + hosts.map { "\($0.id):\($0.label):\(String(describing: status[$0.id])):\(HostConnectCoordinator.shared.reports[$0.id]?.headline ?? "")" }
            + workspaces.map { "\($0.id)@\($0.hostEnrollmentId ?? "")" }
    }

    @objc private func showAddMenu(_ sender: NSButton) {
        let menu = NSMenu()
        let new = menu.addItem(withTitle: "New Workspace", action: #selector(MemtermAppDelegate.newWorkspaceAction(_:)),
                               keyEquivalent: "")
        new.target = app
        let hosts = app.memory?.store.hostEnrollments() ?? []
        if !hosts.isEmpty { menu.addItem(.separator()) }
        for host in hosts {
            let item = menu.addItem(withTitle: "New Workspace on \(host.label)", action: #selector(newOnHost(_:)),
                                    keyEquivalent: "")
            item.target = self
            item.representedObject = host.id
        }
        for host in hosts {
            let item = menu.addItem(withTitle: "Connect to \(host.label)", action: #selector(MemtermAppDelegate.connectHostItem(_:)),
                                    keyEquivalent: "")
            item.target = app
            item.representedObject = host.id
        }
        menu.addItem(.separator())
        let add = menu.addItem(withTitle: "Add Host…", action: #selector(MemtermAppDelegate.addHostAction(_:)),
                               keyEquivalent: "")
        add.target = app
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    @objc private func newOnHost(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let host = app.memory?.store.hostEnrollments().first(where: { $0.id == id }) else { return }
        app.newWorkspace(onHost: host)
    }

    // MARK: Drag to reorder (founder ask 2026-12-07)

    private var chipViews: [WorkspaceChipView] {
        stack.arrangedSubviews.compactMap { $0 as? WorkspaceChipView }
    }

    /// The chips visible when the drag began; only they change places
    /// (chips hidden by overflow keep their slots).
    private var chipDragParticipants: [String]?

    /// Live preview: the dragged chip moves to the slot under the pointer.
    func dragChip(_ chip: WorkspaceChipView, toWindowPoint windowPoint: NSPoint) {
        // Only within its own section (This Mac, or one host).
        if chipDragParticipants == nil {
            chipDragParticipants = chipViews.filter { !$0.isHidden && $0.sectionKey == chip.sectionKey }.map(\.workspaceId)
        }
        let visible = chipViews.filter { !$0.isHidden && $0.sectionKey == chip.sectionKey }
        guard let from = visible.firstIndex(of: chip) else {
            mtdrag("dragChip: chip not among visible \(visible.count)")
            return
        }
        let point = stack.convert(windowPoint, from: nil)
        let vertical = position.axis == .vertical
        // Down the sidebar y decreases (unflipped), so negate it to keep
        // "further along" increasing.
        let along: (NSRect) -> Double = { vertical ? -Double($0.midY) : Double($0.midX) }
        let to = WorkspaceReorder.targetIndex(midpoints: visible.map { along($0.frame) },
                                              pointer: vertical ? -Double(point.y) : Double(point.x),
                                              dragged: from)
        mtdrag("dragChip from=\(from) to=\(to) visible=\(visible.count) pointer=\(point) mids=\(visible.map { Int($0.frame.midY) })")
        guard to != from, visible.indices.contains(to) else { return }
        let anchor = visible[to]
        stack.removeArrangedSubview(chip)
        guard let anchorIndex = stack.arrangedSubviews.firstIndex(of: anchor) else { return }
        stack.insertArrangedSubview(chip, at: to > from ? anchorIndex + 1 : anchorIndex)
        relayoutChips(force: true)
    }

    /// The drop: the bar's new order becomes the switcher's.
    func endChipDrag() {
        guard let participants = chipDragParticipants.map(Set.init) else { return }
        chipDragParticipants = nil
        let order = chipViews.map(\.workspaceId).filter(participants.contains)
        mtdrag("end order=\(order.map { $0.prefix(6) })")
        // A refresh that waited holds the old order; the reorder below
        // refreshes every bar with the new one, which supersedes it.
        pendingUpdate = nil
        app.reorderWorkspaces(visibleInNewOrder: order)
    }

    func beginRename(workspaceId: String) {
        chipsById[workspaceId]?.beginRename()
    }

    /// A chip's inline editor closed: apply any rebuild that was held back.
    func editingEnded() {
        guard let pending = pendingUpdate else { return }
        pendingUpdate = nil
        update(workspaces: pending.workspaces, activeId: pending.activeId, activity: pending.activity)
    }

    /// Appearance › Size: the bar's own text follows ChromeMetrics (chips
    /// pick theirs up in update / configure).
    func applyMetrics(_ metrics: ChromeMetrics) {
        self.metrics = metrics
        titleLabel.font = NSFont.systemFont(ofSize: CGFloat(metrics.chipFontSize),
                                            weight: .semibold)
        for chip in chipsById.values { chip.apply(metrics: metrics) }
    }

    /// MEMTERM_UI_PROBE support: the rendered chip labels, in order.
    func chipTitlesForProbe() -> [String] {
        stack.arrangedSubviews.compactMap { ($0 as? WorkspaceChipView)?.probeTitle }
    }

    /// MEMTERM_UI_PROBE support: the activity mark a chip is rendering.
    func chipActivityForProbe(workspaceId: String) -> TabActivityState? {
        chipsById[workspaceId]?.activityState
    }

    /// Chip-centering gate support: a PARKED chip's dimmed size-9 "(parked)"
    /// suffix legitimately extends below the shared text baseline (its
    /// parentheses and descender), so the rendered-band centering assertion
    /// measures the normal chips only.
    func probeChipIsParked(_ workspaceId: String) -> Bool {
        chipsById[workspaceId]?.isParked == true
    }

    /// TESTING.md §2.3 (bug 2 regression): each chip's frame in bar
    /// coordinates, for rendered-bitmap contrast sampling.
    // MARK: - Tab drop (founder ask: drag a tab onto a chip to move it)

    /// What a tab dragged to `windowPoint` would drop on. Hidden chips (moved
    /// to the overflow menu) are not targets; the tab's own workspace is not
    /// a destination (WorkspaceBarDrop.target(_:excluding:)).
    func tabDropTarget(atWindowPoint windowPoint: NSPoint,
                       ownWorkspaceId: String) -> WorkspaceBarDrop.Target {
        guard window != nil, !isHiddenOrHasHiddenAncestor else { return .outside }
        let point = convert(windowPoint, from: nil)
        // A control on the bar (the overflow "more workspaces" button, the
        // gear) is occupied space, not bare bar: no drop there.
        // What is actually on top at this point, across the whole window: a
        // sibling drawn over the bar (the top row's gear) is not bar.
        guard let frameView = window?.contentView?.superview,
              let hit = frameView.hitTest(windowPoint), hit.isDescendant(of: self) else {
            return .outside
        }
        do {
            var view: NSView? = hit
            var overButton = false
            while let current = view, current !== self {
                if current is WorkspaceChipView { overButton = false; break }
                if current is NSButton { overButton = true }
                view = current.superview
            }
            if overButton { return .outside }
        }
        let chips = chipsById.compactMap { id, chip -> (id: String, frame: CGRect)? in
            guard chip.superview != nil, !chip.isHidden, chip.frame.width >= 1 else { return nil }
            return (id, chip.convert(chip.bounds, to: self))
        }
        let raw = WorkspaceBarDrop.target(at: point, bounds: bounds, chips: chips,
                                          axis: position.axis)
        return WorkspaceBarDrop.target(raw, excluding: ownWorkspaceId)
    }

    /// Highlights the drop target under a dragged tab (nil clears it).
    func showTabDropTarget(_ target: WorkspaceBarDrop.Target?) {
        for (id, chip) in chipsById {
            chip.isDropTarget = target == .workspace(id: id)
        }
        isNewWorkspaceDropTarget = target == .newWorkspace
    }

    private(set) var isNewWorkspaceDropTarget = false {
        didSet {
            guard oldValue != isNewWorkspaceDropTarget else { return }
            wantsLayer = true
            layer?.backgroundColor = isNewWorkspaceDropTarget
                ? NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor : nil
        }
    }

    /// The overflow button's center in window coordinates while it shows.
    func probeOverflowButtonWindowCenter() -> NSPoint? {
        guard !overflowButton.isHidden, overflowButton.superview != nil,
              overflowButton.frame.width >= 1 else { return nil }
        return overflowButton.convert(NSPoint(x: overflowButton.bounds.midX,
                                              y: overflowButton.bounds.midY), to: nil)
    }

    func probeDropTargetChipIds() -> [String] {
        chipsById.filter { $0.value.isDropTarget }.map(\.key)
    }

    func probeChipFrames() -> [(id: String, frame: NSRect)] {
        chipsById.compactMap { id, chip in
            guard chip.superview != nil, chip.frame.width >= 1 else { return nil }
            return (id, chip.convert(chip.bounds, to: self))
        }
    }

    /// TESTING.md §2.3 (bug 2, text half): each chip's LABEL frame in bar
    /// coordinates. The whole-chip sample can be carried by the color dot /
    /// active background while the text itself is invisible — meta-gate
    /// mutation (chip text alpha 0.05) proved it — so the gate samples the
    /// text region separately.
    func probeChipLabelFrames() -> [(id: String, frame: NSRect)] {
        chipsById.compactMap { id, chip in
            guard chip.superview != nil, chip.frame.width >= 1,
                  chip.probeLabelFrame.width >= 1 else { return nil }
            return (id, chip.convert(chip.probeLabelFrame, to: self))
        }
    }

    /// MEMTERM_UI_PROBE support (chip-click-rename-gate leg): the live chip
    /// view for a workspace, so the probe can drive its REAL mouseDown with
    /// synthesized single/double clicks (gesture-path fidelity).
    func probeChipView(_ workspaceId: String) -> WorkspaceChipView? {
        chipsById[workspaceId]
    }
}

/// One workspace chip: color dot + name, rounded background when active,
/// dimmed with a "(parked)" suffix when parked. Owns the inline-rename editor.
/// The dot is a real layer-backed view (not a glyph) so it can carry the
/// activity marks: a pulse while a hidden workspace's output flows, a ring
/// while output sits unseen (WorkspaceActivityCenter drives the states).
final class WorkspaceChipView: NSView, NSTextFieldDelegate {
    let workspaceId: String
    private unowned let app: MemtermAppDelegate
    private let label = NSTextField(labelWithString: "")
    private let dot = NSView()
    private let ring = NSView()
    /// FR-61: a small mark on the dot's top-right — orange when an agent in
    /// this workspace needs you, green when one finished unseen.
    private let agentMark = NSView()
    private(set) var agentBadge: AgentBadge = .none
    /// Founder 2026-08-31: quick close on hover — ✕ parks a live workspace
    /// (memory kept, reversible); on an already-parked chip it forgets, with
    /// one confirmation since that deletes memory. Space is always reserved so
    /// chips don't jump on hover; the glyph fades in.
    private let closeButton = NSButton()
    private var editor: NSTextField?
    private var renameCancelled = false
    private(set) var isActive = false
    /// A dragged tab is over this chip: outline it in the accent color.
    var isDropTarget = false {
        didSet {
            guard oldValue != isDropTarget else { return }
            layer?.borderWidth = isDropTarget ? 2 : 0
            layer?.borderColor = isDropTarget ? NSColor.controlAccentColor.cgColor : nil
        }
    }
    private(set) var isParked = false
    private var name = ""
    private var dotColor = NSColor.systemGray
    private(set) var activityState: TabActivityState = .idle
    /// Appearance › Size: every size-bearing constant below is the reference
    /// design's, scaled by ChromeMetrics (apply(metrics:)).
    private var metrics = ChromeMetrics.reference
    private var dotSize: NSLayoutConstraint!
    private var ringSize: NSLayoutConstraint!
    private var dotLeading: NSLayoutConstraint!
    /// Sidebar: how far the dot and name sit in from the chip's edge, so a
    /// section's workspaces read as under its header (founder 2026-12-17).
    var indent: CGFloat = 0 {
        didSet { if oldValue != indent { dotLeading?.constant = 7 + indent } }
    }
    private var closeSize: NSLayoutConstraint!
    private var labelBaseline: NSLayoutConstraint!
    private var chipHeight: NSLayoutConstraint!
    private var labelMaxWidth: NSLayoutConstraint!
    /// Founder bug 2026-10-24: how much of the name the bar has room for.
    private(set) var displayMode: WorkspaceChipMode = .full
    /// Sidebar (spec 2026-10-02 §7): the chip spans the column, so its name
    /// takes whatever width is left — no 220 pt cap, which could contradict
    /// the column width at large chrome sizes.
    var spansColumn = false {
        didSet {
            labelMaxWidth.isActive = !spansColumn
            // The sidebar's dots are smaller (founder 2026-12-17: too large).
            if oldValue != spansColumn { apply(metrics: metrics, force: true) }
        }
    }
    private var maxWidth: CGFloat?
    /// The label's widest full name (the pre-compaction cap).
    private static let fullLabelMax: CGFloat = 220

    private static let pulseKey = "memterm.chip.pulse"

    init(app: MemtermAppDelegate, workspaceId: String) {
        self.app = app
        self.workspaceId = workspaceId
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        ring.translatesAutoresizingMaskIntoConstraints = false
        ring.wantsLayer = true
        ring.layer?.cornerRadius = 7
        ring.layer?.borderWidth = 1.5
        ring.isHidden = true
        addSubview(ring)
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        addSubview(dot)
        agentMark.translatesAutoresizingMaskIntoConstraints = false
        agentMark.wantsLayer = true
        agentMark.layer?.cornerRadius = 3.5
        agentMark.layer?.borderWidth = 1
        agentMark.isHidden = true
        addSubview(agentMark)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.isBordered = false
        closeButton.setButtonType(.momentaryChange)
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill",
                                    accessibilityDescription: "Close Workspace")?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        closeButton.contentTintColor = .tertiaryLabelColor
        closeButton.alphaValue = 0  // revealed on hover
        closeButton.target = self
        closeButton.action = #selector(closeTapped(_:))
        addSubview(closeButton)
        dotSize = dot.widthAnchor.constraint(equalToConstant: 8)
        ringSize = ring.widthAnchor.constraint(equalToConstant: 14)
        closeSize = closeButton.widthAnchor.constraint(equalToConstant: 13)
        chipHeight = heightAnchor.constraint(equalToConstant: 19)
        dotLeading = dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7)
        NSLayoutConstraint.activate([
            dotLeading,
            agentMark.widthAnchor.constraint(equalToConstant: 7),
            agentMark.heightAnchor.constraint(equalToConstant: 7),
            agentMark.centerXAnchor.constraint(equalTo: dot.trailingAnchor, constant: -1),
            agentMark.centerYAnchor.constraint(equalTo: dot.topAnchor, constant: 1),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dotSize,
            dot.heightAnchor.constraint(equalTo: dot.widthAnchor),
            ring.centerXAnchor.constraint(equalTo: dot.centerXAnchor),
            ring.centerYAnchor.constraint(equalTo: dot.centerYAnchor),
            ringSize,
            ring.heightAnchor.constraint(equalTo: ring.widthAnchor),
            label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -2),
            // Pin the TEXT BASELINE, not the frame center: frame-centering
            // rode the glyphs high (font-box descender space is empty for
            // typical names, plus pixel rounding of the fractional frame) —
            // founder screenshot 2026-09-01. 3.85pt below chip center
            // (constants are positive-down) optically centers the size-10
            // glyph band (council #10 dropped the chips one size below the
            // tab pills; 4.25 was the size-11 tuning, scaled 10/11); the
            // probe's chip-vertical-centering step gates the rendered result.
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeSize,
            closeButton.heightAnchor.constraint(equalTo: closeButton.widthAnchor),
            chipHeight,
        ])
        labelBaseline = label.firstBaselineAnchor.constraint(equalTo: centerYAnchor,
                                                             constant: 3.85)
        labelBaseline.isActive = true
        labelMaxWidth = label.widthAnchor.constraint(lessThanOrEqualToConstant: Self.fullLabelMax)
        labelMaxWidth.isActive = true
        setContentHuggingPriority(.required, for: .horizontal)
        apply(metrics: metrics, force: true)
    }

    /// Appearance › Size: scale the chip off ChromeMetrics. The label font
    /// itself is (re)set by configure(); this sizes the pill, the dot/ring,
    /// the ✕, and the baseline tuning that centers the glyph band.
    func apply(metrics: ChromeMetrics, force: Bool = false) {
        guard force || metrics != self.metrics else { return }
        self.metrics = metrics
        let s = CGFloat(metrics.scale)
        chipHeight.constant = CGFloat(metrics.chipHeight)
        // Sidebar: a smaller dot and a thinner, tighter activity ring.
        dotSize.constant = ((spansColumn ? 6 : 8) * s).rounded()
        ringSize.constant = ((spansColumn ? 10 : 14) * s).rounded()
        ring.layer?.borderWidth = spansColumn ? 1 : 1.5
        closeSize.constant = displayMode == .full ? (13 * s).rounded() : 0
        labelBaseline.constant = CGFloat(metrics.chipBaselineOffset)
        layer?.cornerRadius = (5 * s).rounded()
        dot.layer?.cornerRadius = dotSize.constant / 2
        ring.layer?.cornerRadius = ringSize.constant / 2
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill",
                                    accessibilityDescription: "Close Workspace")?
            .withSymbolConfiguration(.init(pointSize: (9 * s).rounded(), weight: .semibold))
        if !name.isEmpty { refreshTitle() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .activeAlways],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        closeButton.animator().alphaValue = 1
    }

    override func mouseExited(with event: NSEvent) {
        closeButton.animator().alphaValue = 0
    }

    @objc private func closeTapped(_ sender: Any?) {
        let id = workspaceId
        if isParked {
            // Forget deletes memory — one confirmation, then gone. A window
            // sheet with destructive styling (council #1), never a screen-
            // centered runModal.
            guard let window else { return }
            let alert = NSAlert()
            alert.messageText = "Forget “\(name)”?"
            alert.informativeText = "Deletes this workspace's memory — layouts, scrollback, session records."
            let forget = alert.addButton(withTitle: "Forget")
            forget.hasDestructiveAction = true
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { [weak app = self.app] response in
                guard response == .alertFirstButtonReturn else { return }
                DispatchQueue.main.async { [weak app] in
                    app?.forgetWorkspace(id)
                }
            }
        } else {
            // Park = close but keep memory (FR-51); reversible from the chip.
            // Deferred: parking hides/closes this chip's own window path.
            DispatchQueue.main.async { [weak app = self.app] in
                app?.parkWorkspace(id)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var workspaceName: String { name }

    /// MEMTERM_UI_PROBE support: the color dot's frame, chip coordinates.
    var probeDotFrame: NSRect { dot.frame }

    /// The chip's color dot, for the overflow menu's items.
    var menuDotImage: NSImage {
        let size = NSSize(width: 10, height: 10)
        let color = dotColor
        return NSImage(size: size, flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
    }

    // MARK: - Compaction (founder bug 2026-10-24)

    /// Fixed chip parts around the label: leading 7, the dot, 5 to the
    /// label, 2 to the ✕, the ✕, trailing 4 (the constraints in init).
    private func chrome(closeWidth: CGFloat) -> CGFloat {
        7 + indent + dotSize.constant + 5 + 2 + closeWidth + 4
    }

    private static let measuringLabel = NSTextField(labelWithString: "")

    private func labelWidth(_ text: NSAttributedString) -> CGFloat {
        Self.measuringLabel.attributedStringValue = text
        return ceil(Self.measuringLabel.intrinsicContentSize.width)
    }

    /// The chip's width when drawn in `mode`, uncapped.
    func naturalWidth(for mode: WorkspaceChipMode) -> CGFloat {
        switch mode {
        case .full:
            return chrome(closeWidth: (13 * CGFloat(metrics.scale)).rounded())
                + min(labelWidth(title(for: .full)), Self.fullLabelMax)
        case .initials:
            return chrome(closeWidth: 0) + labelWidth(title(for: .initials))
        case .dot:
            return chrome(closeWidth: 0)
        }
    }

    /// The narrowest the active chip may get: its dot plus about three
    /// characters of name and an ellipsis.
    static func minimumActiveWidth(_ metrics: ChromeMetrics) -> CGFloat {
        let s = CGFloat(metrics.scale)
        return (7 + 8 * s).rounded() + 5 + 2 + (13 * s).rounded() + 4 + (30 * s).rounded()
    }

    /// Applies a compaction step. `maxWidth` caps the whole chip (only the
    /// active chip gets one); the label truncates with an ellipsis inside it.
    func setDisplay(mode: WorkspaceChipMode, maxWidth: CGFloat?) {
        guard mode != displayMode || maxWidth != self.maxWidth else { return }
        displayMode = mode
        self.maxWidth = maxWidth
        let closeWidth = mode == .full ? (13 * CGFloat(metrics.scale)).rounded() : 0
        closeSize.constant = closeWidth
        closeButton.isHidden = mode != .full
        label.isHidden = mode == .dot && editor == nil
        if let maxWidth {
            labelMaxWidth.constant = max(0, min(Self.fullLabelMax, maxWidth - chrome(closeWidth: closeWidth)))
        } else {
            labelMaxWidth.constant = Self.fullLabelMax
        }
        refreshTitle()
    }

    var probeTitle: String {
        "\(name)\(isActive ? "*" : "")\(isParked ? "(parked)" : "")"
    }

    /// The name label's frame (chip coordinates) — the text region the bug-2
    /// gate samples independently of the dot/background decorations.
    var probeLabelFrame: NSRect { label.frame }

    /// Council #10 hierarchy gate: the chip label's rendered point size
    /// (must sit BELOW the tab pills' size).
    var probeLabelFontSize: CGFloat {
        guard label.attributedStringValue.length > 0,
              let font = label.attributedStringValue.attribute(
                .font, at: 0, effectiveRange: nil) as? NSFont else { return 0 }
        return font.pointSize
    }

    func configure(name: String, color: NSColor, isActive: Bool, isParked: Bool,
                   activity: TabActivityState = .idle) {
        self.name = name
        self.isActive = isActive
        self.isParked = isParked
        let dimmed = isParked && !isActive
        dotColor = dimmed ? color.withAlphaComponent(0.45) : color
        refreshTitle()
        // Resolve the dynamic pill color against THIS window's appearance —
        // the chrome follows the theme (council #2), which may disagree with
        // the app-wide appearance that .cgColor would otherwise snapshot.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            // 0.10 (vs the selected tab pill's 0.16): the active chip reads
            // marked, the pill reads SELECTED — lighter up top (council #10).
            layer?.backgroundColor = isActive
                ? NSColor.labelColor.withAlphaComponent(0.10).cgColor
                : NSColor.clear.cgColor
        }
        // The active workspace's chip never indicates (the user is looking at
        // it) — belt and braces on top of the center's own guard.
        applyActivity(isActive ? .idle : activity)
        refreshAgentBadge()
        toolTip = isParked ? "\(name) — parked. Right-click ▸ Reopen."
            : isActive ? "\(name) — double-click to rename" : "Switch to \(name)"
        closeButton.toolTip = isParked ? "Forget \(name)…" : "Park \(name) (keeps its memory)"
    }

    /// Council #10: chips sit one visual level BELOW the tab pills — chip
    /// size vs the pills' (one point larger; 10 vs 11 at the 13pt reference,
    /// ChromeMetrics scales both), medium at heaviest — so the two rows read
    /// as workspace context over tab content, not two tab bars.
    private func refreshTitle() {
        label.attributedStringValue = title(for: displayMode)
    }

    /// FR-66: unread agent mail in this workspace's panes.
    /// Which sidebar section this chip sits in ("" is This Mac): drags stay inside it.
    var sectionKey = ""

    /// Top bar only: the host this workspace lives on (shown before the name).
    var hostBadge: String? {
        didSet { if hostBadge != oldValue { toolTip = hostBadge.map { "On \($0)" }; refreshTitle() } }
    }

    var mailCount = 0 {
        didSet { if oldValue != mailCount { refreshTitle() } }
    }

    /// The label text for a display mode; a dot chip has none.
    private func title(for mode: WorkspaceChipMode) -> NSAttributedString {
        let dimmed = isParked && !isActive
        let text: String
        switch mode {
        case .full: text = name
        case .initials: text = WorkspaceBarCompaction.initials(for: name)
        case .dot: return NSAttributedString()
        }
        let title = NSMutableAttributedString(string: "")
        if hostBadge != nil, mode == .full {
            title.append(NSAttributedString(string: "⧉ ", attributes: [.foregroundColor: NSColor.tertiaryLabelColor,
                .font: NSFont.systemFont(ofSize: CGFloat(metrics.chipSuffixFontSize))]))
        }
        title.append(NSAttributedString(
            string: text,
            attributes: [.foregroundColor: isActive ? NSColor.labelColor
                            : dimmed ? NSColor.tertiaryLabelColor
                            : NSColor.secondaryLabelColor,
                         .font: NSFont.systemFont(ofSize: CGFloat(metrics.chipFontSize),
                                                  weight: isActive ? .medium : .regular)]))
        if mailCount > 0, mode != .dot {
            title.append(NSAttributedString(
                string: " ✉\(mailCount)",
                attributes: [.foregroundColor: NSColor.controlAccentColor,
                             .font: NSFont.systemFont(ofSize: CGFloat(metrics.chipSuffixFontSize))]))
        }
        if isParked, mode == .full {
            title.append(NSAttributedString(
                string: "  (parked)",
                attributes: [.foregroundColor: NSColor.tertiaryLabelColor,
                             .font: NSFont.systemFont(ofSize: CGFloat(metrics.chipSuffixFontSize))]))
        }
        return title
    }

    /// Founder 2026-09-02: the ring means "output you haven't seen" — which
    /// is true BOTH while it flows (.active) and after it stops (.unseen), so
    /// it stays on for both and never flickers with stream gaps; the dot
    /// pulse rides on top only while output is actually flowing. Cleared by
    /// switching to the workspace.
    /// The output mark alone (the active chip never indicates).
    func showActivity(_ state: TabActivityState) {
        applyActivity(isActive ? .idle : state)
    }

    private func applyActivity(_ state: TabActivityState) {
        activityState = state
        dot.layer?.backgroundColor = dotColor.cgColor
        ring.layer?.borderColor = dotColor.cgColor
        ring.isHidden = state == .idle
        if state == .active {
            if dot.layer?.animation(forKey: Self.pulseKey) == nil {
                let pulse = CABasicAnimation(keyPath: "opacity")
                pulse.fromValue = 1.0
                pulse.toValue = 0.25
                pulse.duration = 0.45
                pulse.autoreverses = true
                pulse.repeatCount = .infinity
                dot.layer?.add(pulse, forKey: Self.pulseKey)
            }
        } else {
            dot.layer?.removeAnimation(forKey: Self.pulseKey)
        }
    }

    /// FR-61: shown on every chip, active included — a waiting agent on
    /// another tab of THIS workspace still needs pointing out.
    func refreshAgentBadge() {
        agentBadge = app.agentStatus.badge(forWorkspace: workspaceId)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            switch agentBadge {
            case .blocked: agentMark.layer?.backgroundColor = NSColor.systemOrange.cgColor
            case .done: agentMark.layer?.backgroundColor = NSColor.systemGreen.cgColor
            default: break
            }
            agentMark.layer?.borderColor = NSColor.windowBackgroundColor.cgColor
        }
        agentMark.isHidden = agentBadge != .blocked && agentBadge != .done
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAgentBadge()
        layer?.backgroundColor = isActive
            ? NSColor.labelColor.withAlphaComponent(0.10).cgColor
            : NSColor.clear.cgColor
        dot.layer?.backgroundColor = dotColor.cgColor
        ring.layer?.borderColor = dotColor.cgColor
    }

    // MARK: - Mouse

    /// In the chrome row, a chip click must be a click (switch / rename),
    /// never the start of a window drag — the bar's background keeps the
    /// drag affordance instead.
    override var mouseDownCanMoveWindow: Bool { false }

    /// Same as tabs (founder bug 2026-11-23): the first click on an
    /// inactive window's chip switches, it is not spent on activation.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The whole chip is one click target: the label must never swallow
    /// clicks or right-clicks (an NSTextField would otherwise receive them
    /// and drop the context-menu path). While the inline editor is up, its
    /// events pass through normally.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if editor != nil { return hit }
        // The hover ✕ keeps its own click; everything else is the chip.
        if let hit, hit === closeButton || hit.isDescendant(of: closeButton) { return hit }
        return hit == nil ? nil : self
    }

    /// Drag to reorder (founder ask 2026-12-07): where the press began, and
    /// whether it has moved far enough to be a drag rather than a click.
    private var pressPoint: NSPoint?
    private var dragging = false

    private var bar: WorkspaceBarView? {
        var view = superview
        while let current = view, !(current is WorkspaceBarView) { view = current.superview }
        return view as? WorkspaceBarView
    }

    override func mouseDown(with event: NSEvent) {
        guard editor == nil else { super.mouseDown(with: event); return }
        if event.clickCount >= 2 {
            // Rename is DOUBLE-CLICK ONLY (founder polish 2026-09-01).
            // (A double-click on an inactive chip switches on click 1, so
            // click 2 arrives with the chip already active — same path.)
            pressPoint = nil
            beginRename()
            return
        }
        // A click switches on release, so a press that turns into a drag
        // reorders instead.
        pressPoint = event.locationInWindow
        dragging = false
        mtdrag("down \(workspaceId.prefix(6)) section=\(sectionKey.prefix(6)) bar=\(bar != nil)")
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = pressPoint, editor == nil else {
            mtdrag("dragged ignored press=\(pressPoint != nil) editor=\(editor != nil)")
            return
        }
        let point = event.locationInWindow
        if !dragging, hypot(point.x - start.x, point.y - start.y) > 4 { dragging = true }
        if dragging { bar?.dragChip(self, toWindowPoint: point) }
    }

    override func mouseUp(with event: NSEvent) {
        mtdrag("up press=\(pressPoint != nil) dragging=\(dragging)")
        guard pressPoint != nil else { return }
        pressPoint = nil
        if dragging {
            dragging = false
            bar?.endChipDrag()
            return
        }
        click()
    }

    private func click() {
        // Single click on the active chip: no-op — it is already active, and
        // a single click must never start a rename.
        if isActive { return }
        // Founder 2026-09-21: a single click must NOT unpark. Parking is a
        // deliberate "put it away" gesture; a stray click on the dimmed chip
        // used to resurrect the whole workspace. Reopen is an explicit
        // right-click ▸ Reopen (or the timeline card) — nothing else.
        if isParked { return }
        // Deferred: switching orders out this chip's own window (the outgoing
        // workspace's, FR-59 hide/show) — never hide the window from inside
        // its own mouseDown.
        let id = workspaceId
        DispatchQueue.main.async { [weak app = self.app] in
            app?.switchToWorkspace(id)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        app.makeWorkspaceChipMenu(for: workspaceId)
    }

    // MARK: - Inline rename (no dialog)

    func beginRename() {
        guard editor == nil else { return }
        let field = NSTextField(string: name)
        field.font = NSFont.systemFont(ofSize: CGFloat(metrics.chipFontSize), weight: .medium)
        field.isBordered = false
        field.focusRingType = .none
        field.drawsBackground = true
        field.backgroundColor = .textBackgroundColor
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false
        renameCancelled = false
        label.isHidden = true
        addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 70),
        ])
        editor = field
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    /// Esc cancels; Enter commits. Both end editing by handing the first
    /// responder STRAIGHT to the pane: makeFirstResponder(pane) resigns the
    /// field editor (running the commit/cancel logic in
    /// controlTextDidEndEditing) and lands the keyboard in the terminal in
    /// one atomic step. The previous two-step dance — makeFirstResponder(nil)
    /// parking focus on the window, an async block re-targeting the pane —
    /// raced AppKit's field-editor teardown and intermittently stranded the
    /// keyboard on the window (probe-reproduced); the async handoff in
    /// controlTextDidEndEditing remains only as the fallback for OTHER
    /// end-editing paths.
    func control(_ control: NSControl, textView: NSTextView,
                 doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            renameCancelled = true
            endEditingReturningFocusToPane()
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            endEditingReturningFocusToPane()
            return true
        }
        return false
    }

    private func endEditingReturningFocusToPane() {
        guard let window else { return }
        if let host = window.delegate as? WindowHostController,
           let pane = host.selectedTab?.currentPane() {
            window.makeFirstResponder(pane)
        } else {
            window.makeFirstResponder(nil)
        }
    }

    /// MEMTERM_UI_PROBE support: whether the inline rename editor is up —
    /// the chip-click-rename-gate leg asserts a synthesized single click on
    /// the active chip leaves this false and a double click flips it true.
    var probeIsEditing: Bool { editor != nil }
    /// MEMTERM_UI_PROBE: the live inline editor field, for click-routing legs.
    var probeEditorField: NSTextField? { editor }

    /// MEMTERM_UI_PROBE diagnostics: the rename-commit focus handoff is the
    /// probe's flakiest contract — log every step of end-editing so a failed
    /// run says WHERE the handoff died (never fired / guard bailed / AppKit
    /// refused the responder change).
    private static let probeLogging =
        ProcessInfo.processInfo.environment["MEMTERM_UI_PROBE"] == "1"

    private func probeLog(_ message: @autoclosure () -> String) {
        if Self.probeLogging { print("UIPROBE-RENAME-TRACE \(message())") }
    }

    /// Single-line responder name for the trace (NSTextView's description is
    /// multi-line and would shred the probe log).
    private static func describeResponder(_ responder: NSResponder?) -> String {
        guard let responder else { return "nil" }
        return "\(type(of: responder))(\(Unmanaged.passUnretained(responder).toOpaque()))"
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        probeLog("endEditing fired editor=\(editor != nil) fr=\(Self.describeResponder(window?.firstResponder))")
        guard let field = editor else { return }
        let newName = field.stringValue.trimmingCharacters(in: .whitespaces)
        field.removeFromSuperview()
        editor = nil
        label.isHidden = displayMode == .dot
        if !renameCancelled, !newName.isEmpty, newName != name {
            app.memory?.store.renameWorkspace(workspaceId, name: newName)
            app.rebuildWorkspaceMenu()
        }
        renameCancelled = false
        (superview?.superview as? WorkspaceBarView)?.editingEnded()
        // Keyboard input must return to the terminal: a focus-loss commit
        // (makeFirstResponder(nil)) parks focus on the window itself — and,
        // probe-reproduced, AppKit can also leave the DYING field's orphaned
        // field editor as first responder past this notification. Hand focus
        // back to the pane in both cases — unless something else already
        // claimed it (a focus-loss commit from clicking another responder:
        // that click wins; its field editor has a different delegate).
        let dyingField = field
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let window = self.window,
                  let host = window.delegate as? WindowHostController,
                  let pane = host.selectedTab?.currentPane() else {
                self.probeLog("handoff bailed window=\(self.window != nil) host=\((self.window?.delegate as? WindowHostController) != nil)")
                return
            }
            let fr = window.firstResponder
            let orphanEditor = (fr as? NSTextView)?.delegate as? NSTextField === dyingField
            guard fr === window || fr == nil || orphanEditor else {
                self.probeLog("handoff skipped: fr already claimed by \(Self.describeResponder(fr))")
                return
            }
            let accepted = window.makeFirstResponder(pane)
            self.probeLog("handoff makeFirstResponder(pane)=\(accepted) fr_now=\(Self.describeResponder(window.firstResponder))")
        }
    }
}


/// A sidebar section header: "This Mac", or a host with its connection
/// state. Clicking a host connects it (and brings back its sessions); its
/// menu offers Connect, New Workspace on the host and Remove Host.
final class HostSectionHeader: NSView {
    private weak var app: MemtermAppDelegate?
    private var enrollment: HostEnrollmentRow?
    /// Founder 2026-12-17: a chevron folds the section's workspaces away.
    private let chevron = NSButton()
    private let titleLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let statusDot = NSView()
    private let warnLabel = NSTextField(labelWithString: "⚠")
    private var onToggle: () -> Void = {}
    private(set) var isCollapsed = false

    /// Codex review 2026-12-27: every view is made once here; `configure`
    /// only changes their values (a header is reconfigured on each status,
    /// headline or fold change, so it must never make new labels).
    init(app: MemtermAppDelegate) {
        self.app = app
        super.init(frame: .zero)
        titleLabel.font = .systemFont(ofSize: 10, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        chevron.isBordered = false
        chevron.setButtonType(.momentaryChange)
        chevron.imagePosition = .imageOnly
        chevron.contentTintColor = .tertiaryLabelColor
        chevron.target = self
        chevron.action = #selector(chevronTapped)
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.widthAnchor.constraint(equalToConstant: 10).isActive = true
        chevron.heightAnchor.constraint(equalToConstant: 10).isActive = true
        countLabel.font = .systemFont(ofSize: 10)
        countLabel.textColor = .tertiaryLabelColor
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3.5
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        statusDot.widthAnchor.constraint(equalToConstant: 7).isActive = true
        statusDot.heightAnchor.constraint(equalToConstant: 7).isActive = true
        warnLabel.font = .systemFont(ofSize: 10)
        warnLabel.textColor = .systemOrange
        // Hidden views drop out of the stack, so the same row serves
        // This Mac (no dot) and hosts with or without a warning.
        let stack = NSStackView(views: [chevron, statusDot, titleLabel, countLabel, warnLabel])
        stack.spacing = 5
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 2, bottom: 2, right: 2)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    func configure(section: WorkspaceSections.Section, enrollment: HostEnrollmentRow?,
                   collapsed: Bool, onToggle: @escaping () -> Void) {
        self.enrollment = enrollment
        self.onToggle = onToggle
        let title = section.title.uppercased()
        if titleLabel.stringValue != title { titleLabel.stringValue = title }
        let count = "\(section.rows.count)"
        if countLabel.stringValue != count { countLabel.stringValue = count }
        var tip: String?
        var headline: String?
        if let enrollment {
            let status = HostConnectCoordinator.shared.status[enrollment.id] ?? .idle
            statusDot.layer?.backgroundColor = (status == .connected ? NSColor.systemGreen
                : status == .connecting ? NSColor.systemOrange : NSColor.tertiaryLabelColor).cgColor
            tip = status == .connected ? "Connected. Click to show its sessions."
                : status == .connecting ? "Connecting…" : "Click to connect and reopen its sessions"
            headline = HostConnectCoordinator.shared.reports[enrollment.id]?.headline
            if let headline { tip = (tip ?? "") + "\n⚠ " + headline }
        }
        statusDot.isHidden = enrollment == nil
        warnLabel.isHidden = headline == nil
        toolTip = tip
        setCollapsed(collapsed)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// MEMTERM_UI_PROBE support: the header's text fields (identity checks).
    var probeLabels: [NSTextField] { [titleLabel, countLabel, warnLabel] }

    func setCollapsed(_ collapsed: Bool) {
        isCollapsed = collapsed
        chevron.image = NSImage(systemSymbolName: collapsed ? "chevron.right" : "chevron.down",
                                accessibilityDescription: collapsed ? "Expand" : "Collapse")?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .semibold))
        // How many workspaces are folded away; nothing to say when open.
        countLabel.isHidden = !collapsed
    }

    @objc private func chevronTapped() { onToggle() }

    /// MEMTERM_UI_PROBE support: press the chevron as a click would.
    func probePressChevron() { chevron.performClick(nil) }

    /// A host's header connects it (as before); This Mac's has nothing else
    /// to do, so a click anywhere on it folds it.
    override func mouseDown(with event: NSEvent) {
        guard let enrollment, let app else {
            onToggle()
            return
        }
        app.connectHost(enrollment)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard enrollment != nil else { return nil }
        let menu = NSMenu()
        menu.addItem(withTitle: "Connect", action: #selector(connect), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Restore Sessions", action: #selector(restoreSessions), keyEquivalent: "").target = self
        menu.addItem(withTitle: "New Workspace on This Host", action: #selector(newWorkspace), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Open in New Window", action: #selector(openInNewWindow), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Storage Report…", action: #selector(storage), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Remove Host…", action: #selector(remove), keyEquivalent: "").target = self
        return menu
    }

    @objc private func connect() { if let enrollment { app?.connectHost(enrollment) } }
    @objc private func openInNewWindow() { if let enrollment { app?.openHostInNewWindow(enrollment) } }
    @objc private func restoreSessions() { if let enrollment { app?.restoreHostSessions(enrollment) } }
    @objc private func newWorkspace() { if let enrollment { app?.newWorkspace(onHost: enrollment) } }
    @objc private func remove() { if let enrollment { app?.removeHost(enrollment) } }
    @objc private func storage() { if let enrollment { app?.showStorageReport(enrollment) } }
}


/// TEMPORARY (founder drag bug 2026-12-07): remove once found.
/// Founder report 2026-12-16 (Codex scaling review): these diagnostics ran
/// in every build, formatting and writing a line per Hosts pane per 2 s poll
/// on the main thread. Off unless MEMTERM_DEBUG_DRAG=1; the message is only
/// built when on.
let mtdragEnabled = ProcessInfo.processInfo.environment["MEMTERM_DEBUG_DRAG"] == "1"

func mtdrag(_ message: @autoclosure () -> String) {
    guard mtdragEnabled else { return }
    FileHandle.standardError.write(Data("mtdrag \(Date().timeIntervalSince1970) \(message())\n".utf8))
}
