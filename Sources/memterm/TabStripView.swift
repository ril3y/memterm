import AppKit
import MemtermCore

// Custom-tab-chrome stage: OUR tab strip. Each tab renders as a rounded body
// FULL-TINTED with its tabColor (the founder's explicit ask, twice — the
// attributed-title pill was the best public-API stand-in under native tabs),
// with a luminance-contrast label, a leading activity mark (spinner → unseen
// dot, driven by the tab's existing TabActivityTracker), a hover ✕ close, a
// trailing "+" (⌘T plumbing), double-click rename, right-click context menu,
// and in-strip drag reorder. Layout math is MemtermCore.TabStripLayout
// (equal widths squeezing to a 72 pt floor, then horizontal scrolling).
// Strip background drags the window; double-click on background zooms.

final class TabStripView: NSVisualEffectView {
    /// Reference-design row height; the live height is ChromeMetrics'
    /// tabStripHeight (the host owns the constraint).
    static let height: CGFloat = CGFloat(ChromeMetrics.reference.tabStripHeight)

    private unowned let app: MemtermAppDelegate
    private weak var host: WindowHostController?
    private let scrollView = NSScrollView()
    private let content = TabStripBackgroundView()
    private let plusButton = NSButton()
    /// Shown only while the workspace row is hidden (workspace_bar=false):
    /// the Settings gear was its own .right titlebar accessory before the
    /// custom chrome, independent of the bar — the affordance must survive
    /// the bar being turned off.
    private let gearButton = ChipButton()
    private let separator = NSView()
    private var items: [TabItemView] = []
    /// FR-67: labels + visible tabs. With no groups this is exactly
    /// TabStripLayout.
    private var layoutModel = TabStripSegments(entries: [], groups: [:], activeTabId: nil,
                                               labelWidth: { _ in 0 }, available: 0)
    private var groupLabels: [String: TabGroupLabelView] = [:]
    /// Spec 2026-12-13: one tinted, bordered box per group, behind its
    /// label and visible tabs.
    private var groupBoxes: [String: TabGroupBoxView] = [:]
    /// FR-67 multi-selection (beside the host's selected tab).
    private var selection = TabSelection()
    /// A plain press inside a multi-selection clears it on mouse-up only if
    /// no drag happened.
    private var clearOnMouseUp = false
    /// Visible tab ids in strip order, from the last layout pass.
    private var visibleOrder: [String] = []
    /// The tabs a drag carries, frozen in order when the drag starts (live
    /// reorder re-sorts the selection mid-drag).
    private var dragTargets: [TerminalWindowController] = []
    /// The strip's order and membership before the drag, restored when the
    /// release lands somewhere that is not a drop (the live preview is not
    /// committed).
    private var dragStartEntries: [TabGroupEntry] = []

    /// Set by the host: the top visible chrome row clears the traffic lights.
    var leadingInset: CGFloat = 8 {
        didSet { needsLayout = true }
    }

    /// Set by the host: true while the workspace row (the gear's usual home)
    /// is hidden, so Settings stays one click away.
    var showsGear = false {
        didSet {
            gearButton.isHidden = !showsGear
            needsLayout = true
        }
    }

    // -- Drag-reorder state --
    private var pressedItem: TabItemView?
    private var pressOffsetInItem: CGFloat = 0
    private var dragActive = false

    init(app: MemtermAppDelegate, host: WindowHostController) {
        self.app = app
        self.host = host
        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: Self.height))
        material = .headerView
        blendingMode = .withinWindow
        state = .followsWindowActiveState

        separator.wantsLayer = true
        separator.layer?.backgroundColor = NSColor.separatorColor.cgColor
        addSubview(separator)

        // Founder bug 2026-11-23 ("dragging on the tabs made scrolling a
        // thing"; tab clicks only sometimes landing): when the strip is the
        // window's TOP row (sidebar position, or workspace bar hidden) it
        // sits under the transparent titlebar, and NSScrollView's default
        // automaticallyAdjustsContentInsets pushed the tabs down by the
        // titlebar overlap — clipped, vertically scrollable by a drag, and
        // the upper part of each visible tab hit empty strip. The strip
        // never insets and never scrolls vertically (TabStripClipView); it
        // scrolls sideways only when more tabs exist than fit.
        scrollView.contentView = TabStripClipView()
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsetsZero
        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.horizontalScrollElasticity = .none
        scrollView.verticalScrollElasticity = .none
        scrollView.documentView = content
        addSubview(scrollView)

        plusButton.title = ""
        plusButton.image = NSImage(systemSymbolName: "plus",
                                   accessibilityDescription: "New Tab")
        plusButton.isBordered = false
        plusButton.setButtonType(.momentaryChange)
        plusButton.contentTintColor = .secondaryLabelColor
        plusButton.toolTip = "New Tab (⌘T)"
        plusButton.target = app
        plusButton.action = #selector(MemtermAppDelegate.newWindowForTab(_:))
        addSubview(plusButton)

        gearButton.configureAsSettingsGear(app: app)
        gearButton.isHidden = true
        addSubview(gearButton)

        setAccessibilityElement(true)
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel("Tabs")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        separator.layer?.backgroundColor = NSColor.separatorColor.cgColor
        for item in items { item.repaint() }
    }

    /// Empty strip space is chrome: dragging it moves the window.
    override var mouseDownCanMoveWindow: Bool { true }

    // MARK: - Model sync

    /// Full rebuild from host.tabs (item views reused by identity so hover /
    /// drag state survives unrelated refreshes).
    func reload() {
        guard let host else { return }
        var byTab: [ObjectIdentifier: TabItemView] = [:]
        for item in items {
            if let tab = item.tab { byTab[ObjectIdentifier(tab)] = item }
        }
        var next: [TabItemView] = []
        for tab in host.tabs {
            let item = byTab.removeValue(forKey: ObjectIdentifier(tab))
                ?? TabItemView(app: app, strip: self, tab: tab)
            item.configure(selected: tab === host.selectedTab)
            if item.superview !== content { content.addSubview(item) }
            next.append(item)
        }
        for orphan in byTab.values { orphan.removeFromSuperview() }
        items = next
        syncGroupLabels()
        needsLayout = true
        layoutItems()
    }

    /// One label (and underline) per group present in this strip.
    private func syncGroupLabels() {
        guard let host else { return }
        var counts: [String: Int] = [:]
        var badges: [String: [AgentBadge]] = [:]
        for tab in host.tabs {
            guard let g = tab.tabGroupId, app.tabGroups[g] != nil else { continue }
            counts[g, default: 0] += 1
            badges[g, default: []].append(app.agentStatus.badge(forTab: tab))
        }
        for (id, view) in groupLabels where counts[id] == nil {
            view.removeFromSuperview()
            groupLabels[id] = nil
            groupBoxes[id]?.removeFromSuperview()
            groupBoxes[id] = nil
        }
        for (id, count) in counts {
            guard let group = app.tabGroups[id] else { continue }
            let view = groupLabels[id] ?? TabGroupLabelView(app: app, groupId: id)
            view.strip = self
            if view.superview !== content { content.addSubview(view) }
            view.configure(group: group, memberCount: count,
                           badge: TabStripSegments.collapsedBadge(badges[id] ?? []))
            groupLabels[id] = view
            let box = groupBoxes[id] ?? TabGroupBoxView()
            box.configure(color: MemtermAppDelegate.nsColor(hex: group.color),
                          scale: CGFloat(app.chromeMetrics.scale))
            if box.superview !== content { content.addSubview(box, positioned: .below, relativeTo: nil) }
            groupBoxes[id] = box
        }
    }

    /// Reorders the item array to match host.tabs without rebuilding views
    /// (used mid-drag: the dragged item keeps tracking the mouse).
    func syncOrder() {
        guard let host else { return }
        var byTab: [ObjectIdentifier: TabItemView] = [:]
        for item in items {
            if let tab = item.tab { byTab[ObjectIdentifier(tab)] = item }
        }
        items = host.tabs.compactMap { byTab[ObjectIdentifier($0)] }
        layoutItems(except: dragActive ? pressedItem : nil)
    }

    func refreshItem(for tab: TerminalWindowController) {
        guard let item = items.first(where: { $0.tab === tab }) else { return }
        item.configure(selected: tab === host?.selectedTab)
        // FR-61/67: a grouped tab's agent state also shows on its group's
        // collapsed label.
        if tab.tabGroupId != nil {
            syncGroupLabels()
            layoutItems()
        }
    }

    // MARK: - Layout

    override func layout() {
        super.layout()
        separator.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
        let plusSize: CGFloat = 24
        // Council #10: the strip's "+" aligns with the bar row's gear above
        // it (both 24pt wide, both trailing at -8) — one trailing cluster,
        // not two slightly-off columns.
        var trailingX = bounds.width - 8
        if showsGear {
            gearButton.frame = NSRect(x: trailingX - plusSize,
                                      y: (bounds.height - plusSize) / 2 + 0.5,
                                      width: plusSize, height: plusSize)
            trailingX = gearButton.frame.minX - 2
        }
        plusButton.frame = NSRect(x: trailingX - plusSize,
                                  y: (bounds.height - plusSize) / 2 + 0.5,
                                  width: plusSize, height: plusSize)
        scrollView.frame = NSRect(x: leadingInset, y: 1,
                                  width: max(0, plusButton.frame.minX - leadingInset - 4),
                                  height: bounds.height - 1)
        layoutItems()
    }

    private func layoutItems(except explicitFloating: TabItemView? = nil) {
        // A refresh mid-drag (agent activity, titles) must not snap the
        // dragged tab or label back to its slot.
        let floating = explicitFloating ?? (dragActive ? pressedItem : nil)
        let labels = groupLabels
        layoutModel = TabStripSegments(entries: host?.entries() ?? [], groups: app.tabGroups,
                                       activeTabId: host?.selectedTab?.tabId,
                                       labelWidth: { Double(labels[$0]?.fittingWidth ?? 0) },
                                       available: Double(scrollView.frame.width))
        let contentWidth = max(CGFloat(layoutModel.contentWidth), scrollView.frame.width)
        content.frame = NSRect(x: 0, y: 0, width: contentWidth,
                               height: scrollView.frame.height)
        // Reference: 3pt above/below the pill inside the 29pt band (the
        // strip minus its 1pt hairline) → scale the inset with the chrome.
        let inset = (3 * CGFloat(app.chromeMetrics.scale)).rounded()
        let height = max(0, content.frame.height - 2 * inset - 1)
        var visible = Set<String>()
        // One lookup pass per layout (resize and drag call this often).
        var itemByTab: [String: TabItemView] = [:]
        for item in items {
            guard let tab = item.tab else { continue }
            itemByTab[tab.tabId] = item
        }
        for (index, segment) in layoutModel.segments.enumerated() {
            let frame = NSRect(x: CGFloat(layoutModel.xOrigin(of: index)), y: inset,
                               width: CGFloat(layoutModel.width(of: index)), height: height)
            switch segment {
            case .label(let id):
                if !(labelDragged && draggedLabelId == id) { groupLabels[id]?.frame = frame }
            case .tab(let id):
                visible.insert(id)
                if let item = itemByTab[id], item !== floating { item.frame = frame }
            }
        }
        // Hidden tabs keep their views (and processes); they just aren't
        // drawn or hit-tested.
        for item in items { item.isHidden = !visible.contains(item.tab?.tabId ?? "") }
        visibleOrder = layoutModel.segments.compactMap { if case .tab(let id) = $0 { return id } else { return nil } }
        // The selection follows order and visibility changes (closed, moved
        // or folded tabs drop out).
        selection.refresh(visibleOrder: visibleOrder)
        let marked = Set(selection.ids)
        for item in items { item.setInSelection(marked.contains(item.tab?.tabId ?? "")) }
        // Each group's box wraps its label and visible tabs (only the pill,
        // plus a still-visible active tab, when collapsed), 2pt above and
        // below the items, inside the band.
        let boxY = max(0, inset - 2)
        let boxTop = min(content.frame.height - 1, inset + height + 2)
        for (id, box) in groupBoxes {
            guard let span = layoutModel.groupSpans[id] else {
                box.isHidden = true
                continue
            }
            box.isHidden = false
            box.frame = NSRect(x: CGFloat(span.x0), y: boxY,
                               width: CGFloat(span.x1 - span.x0), height: max(0, boxTop - boxY))
        }
    }

    // MARK: - Interaction (called by TabItemView)

    func itemPressed(_ item: TabItemView, event: NSEvent) {
        pressedItem = item
        dragActive = false
        clearBarDrop()
        let inContent = content.convert(event.locationInWindow, from: nil)
        pressOffsetInItem = inContent.x - item.frame.minX
        guard let tab = item.tab else { return }
        // FR-67: ⌘ toggles, ⇧ ranges, a plain press selects (and clears the
        // multi-selection, after mouse-up when it may start a group drag).
        let flags = event.modifierFlags
        let kind: TabPress = flags.contains(.command) ? .command : flags.contains(.shift) ? .shift : .plain
        clearOnMouseUp = selection.press(tab.tabId, kind: kind, activeTabId: host?.selectedTab?.tabId,
                                         visibleOrder: visibleOrder)
        // Like native tabs, a plain mouse-down selects.
        if kind == .plain { host?.select(tab) } else { layoutItems() }
    }

    func clearSelection() {
        guard !selection.ids.isEmpty else { return }
        selection.clear()
        layoutItems()
    }

    var hasSelection: Bool { !selection.ids.isEmpty }

    /// Collapsing a group that holds selected tabs clears the selection.
    func clearSelection(ifItIncludesGroups groupIds: Set<String>) {
        guard let host, !selection.ids.isEmpty else { return }
        let selected = Set(selection.ids)
        if host.tabs.contains(where: { selected.contains($0.tabId) && ($0.tabGroupId.map(groupIds.contains) ?? false) }) {
            clearSelection()
        }
    }

    /// The tabs the menu or a drag acts on for `item` (Finder's rule).
    private func targets(for item: TabItemView) -> [TerminalWindowController] {
        guard let host, let tab = item.tab else { return [] }
        let ids = selection.targets(forContextClickOn: tab.tabId)
        let byId = Dictionary(host.tabs.map { ($0.tabId, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byId[$0] }
    }

    /// Where a dragged tab would land on the workspace bar (nil = not over
    /// it). Founder ask: drag a tab onto a workspace chip to move it there.
    private var barDropTarget: WorkspaceBarDrop.Target?

    /// Tracks the workspace bar under a dragged tab and highlights the target.
    /// Returns true while the cursor is over the bar (in-strip reorder pauses).
    private func trackBarDrop(_ item: TabItemView, event: NSEvent) -> Bool {
        guard let bar = host?.workspaceBar, let tab = item.tab else { return false }
        let target = bar.tabDropTarget(atWindowPoint: event.locationInWindow,
                                       ownWorkspaceId: tab.workspaceId)
        if case .outside = target {
            if barDropTarget != nil { bar.showTabDropTarget(nil) }
            barDropTarget = nil
            return !bar.isHiddenOrHasHiddenAncestor
                && bar.bounds.contains(bar.convert(event.locationInWindow, from: nil))
        }
        barDropTarget = target
        bar.showTabDropTarget(target)
        return true
    }

    func itemDragged(_ item: TabItemView, event: NSEvent) {
        guard item === pressedItem, let host else { return }
        if !dragActive {
            dragTargets = targets(for: item)
            dragStartEntries = host.entries()
        }
        dragActive = true
        if trackBarDrop(item, event: event) || items.count < 2 { return }
        let inContent = content.convert(event.locationInWindow, from: nil)
        let maxX = content.frame.width - item.frame.width
        let newX = min(max(0, inContent.x - pressOffsetInItem), max(0, maxX))
        item.frame.origin.x = newX
        // Autoscroll while dragging near the clipped edges.
        item.autoscroll(with: event)
        guard let fromIndex = items.firstIndex(where: { $0 === item }) else { return }
        if case .reorder(let target) = dropTarget(for: item, pointerX: inContent.x, draggedIndex: fromIndex),
           target != fromIndex {
            host.reorderTab(from: fromIndex, to: target)
        }
    }

    /// The pointer over a collapsed label targets that group (a dragged tab
    /// is clamped inside the strip, so its center can never reach a label at
    /// the trailing end); otherwise the tab's center picks the reorder slot.
    private func dropTarget(for item: TabItemView, pointerX: CGFloat, draggedIndex: Int? = nil) -> TabStripDrop {
        if let index = layoutModel.hitTest(x: Double(pointerX)),
           case .label(let groupId) = layoutModel.segments[index],
           app.tabGroups[groupId]?.collapsed == true {
            return .appendToGroup(groupId)
        }
        return layoutModel.dropTarget(forDragCenterX: Double(item.frame.midX),
                                      draggedIndex: draggedIndex ?? items.firstIndex { $0 === item })
    }

    private func clearBarDrop() {
        if barDropTarget != nil { host?.workspaceBar?.showTabDropTarget(nil) }
        barDropTarget = nil
    }

    func itemMouseUp(_ item: TabItemView, event: NSEvent) {
        guard item === pressedItem else { return }
        pressedItem = nil
        let moving = dragActive ? dragTargets : targets(for: item)
        let startEntries = dragStartEntries
        dragTargets = []
        dragStartEntries = []
        // The drop is resolved again where the button came up, against the
        // bar as it is now (it may have moved, reflowed or gone since the
        // last drag event); the hover highlight is only a preview.
        var drop: WorkspaceBarDrop.Target?
        var overBar = false
        if dragActive, let bar = host?.workspaceBar, let tab = item.tab {
            drop = bar.tabDropTarget(atWindowPoint: event.locationInWindow,
                                     ownWorkspaceId: tab.workspaceId)
            overBar = !bar.isHiddenOrHasHiddenAncestor
                && bar.bounds.contains(bar.convert(event.locationInWindow, from: nil))
        }
        let overStrip = bounds.contains(convert(event.locationInWindow, from: nil))
        // FR-67: where the dragged tab sits in the strip (before snapping).
        let stripDrop = dragActive
            ? dropTarget(for: item, pointerX: content.convert(event.locationInWindow, from: nil).x) : nil
        clearBarDrop()
        if dragActive {
            dragActive = false
            // Only a release over the strip applies the strip's drop rules.
            // Over the bar (its own chip, a control) or outside both surfaces
            // the selection is not gathered; the order is only repaired.
            if let host, let tab = item.tab {
                if overStrip, !overBar, let stripDrop {
                    applyStripDrop(stripDrop, dragged: tab, moving: moving, in: host)
                } else {
                    // Not a strip drop: undo the live preview, then let a
                    // bar drop (below) move tabs from the original order.
                    host.applyGroupOrder(startEntries)
                    app.tabGroupsChanged(in: host)
                }
            }
            layoutItems()  // snap the dragged tab into its slot
            host?.reorderCommitted()
        } else if clearOnMouseUp, let tab = item.tab {
            selection.mouseUpWithoutDrag(tab.tabId)
            layoutItems()
        }
        clearOnMouseUp = false
        guard let drop else { return }
        switch drop {
        case .workspace(let id):
            // All or none: a host's workspace only takes that host's tabs.
            guard app.canMoveTabs(moving, toWorkspace: id) else { NSSound.beep(); return }
            for tab in moving { app.moveTab(tab, toWorkspace: id) }
        case .newWorkspace: app.newWorkspace(fromTabs: moving)
        case .outside: break
        }
    }

    /// FR-67 drop rules after an in-strip drag: onto a collapsed label adds
    /// the tabs to that group; otherwise a multi-selection lands as one block
    /// around the dragged tab and the drop rule decides membership.
    private func applyStripDrop(_ drop: TabStripDrop, dragged: TerminalWindowController,
                                moving: [TerminalWindowController], in host: WindowHostController) {
        let ids = moving.map(\.tabId)
        let entries: [TabGroupEntry]
        switch drop {
        case .appendToGroup(let groupId):
            // The frozen drag order, not the live preview's.
            entries = TabGroupOrder.appending(ids, to: groupId, in: host.entries())
        case .reorder:
            entries = ids.count > 1
                ? TabGroupOrder.movingSelection(ids, anchor: dragged.tabId, in: host.entries())
                : TabGroupOrder.afterDrop([dragged.tabId], in: host.entries())
        }
        host.applyGroupOrder(entries)
        app.tabGroupsChanged(in: host)
    }

    // MARK: - Group label gestures (called by TabGroupLabelView)

    private var labelPressOffset: CGFloat = 0
    private var labelDragged = false
    private var draggedLabelId: String?
    /// The dragged label's x, kept apart from its frame (a relayout must not
    /// cancel the move).
    private var draggedLabelX: CGFloat = 0

    func labelPressed(_ label: TabGroupLabelView, event: NSEvent) {
        labelDragged = false
        draggedLabelId = label.groupId
        labelPressOffset = content.convert(event.locationInWindow, from: nil).x - label.frame.minX
    }

    /// Drags the label (the whole group follows on release).
    func labelDraggedTo(_ label: TabGroupLabelView, event: NSEvent) {
        let x = content.convert(event.locationInWindow, from: nil).x - labelPressOffset
        if !labelDragged, abs(x - label.frame.minX) < 3 { return }
        labelDragged = true
        draggedLabelX = min(max(0, x), max(0, content.frame.width - label.frame.width))
        label.frame.origin.x = draggedLabelX
        label.autoscroll(with: event)
    }

    /// Returns true when the release ended a drag (so it is not a click).
    func labelReleased(_ label: TabGroupLabelView) -> Bool {
        defer { draggedLabelId = nil }
        guard labelDragged, let host else { return false }
        labelDragged = false
        let entries = host.entries()
        let index: Int
        switch layoutModel.dropTarget(forDragCenterX: Double(draggedLabelX + label.frame.width / 2)) {
        case .reorder(let to): index = to
        case .appendToGroup(let other):
            index = entries.lastIndex { $0.groupId == other } ?? entries.count - 1
        }
        host.applyGroupOrder(TabGroupOrder.movingGroup(label.groupId, toEntryIndex: index, in: entries))
        app.tabGroupsChanged(in: host)
        return true
    }

    func labelMenu(_ label: TabGroupLabelView) -> NSMenu? {
        app.makeGroupLabelMenu(groupId: label.groupId)
    }

    func closeItem(_ item: TabItemView) {
        // FR-56: the hover ✕ is a user gesture; close() infers user intent
        // from the live flags (active workspace, not quitting/switching).
        // confirm_close_tab (founder 2026-09-09): the gesture asks first.
        item.tab?.requestUserClose()
    }

    func renameItem(_ item: TabItemView) {
        item.tab?.promptRenameTab()
    }

    func contextMenu(for item: TabItemView) -> NSMenu? {
        let targets = targets(for: item)
        return targets.isEmpty ? nil : app.makeTabContextMenu(for: targets)
    }

    // MARK: - Background gestures

    override func mouseDown(with event: NSEvent) {
        // The strip row sits BELOW the system titlebar region, so background
        // drags need the explicit drag API (the native tab bar got titlebar
        // dragging for free). Double-click on empty chrome keeps zoom.
        Self.backgroundMouseDown(window, with: event)
    }

    /// Both background handlers (this view's margins and the scrolling
    /// content) land here. performDrag moves a window even when it is not
    /// movable; the drop-down panel (isMovable = false) must stay put
    /// (founder bug 2026-11-30: it could be dragged, then snapped back on a
    /// workspace switch) and never zoom.
    static func backgroundMouseDown(_ window: NSWindow?, with event: NSEvent) {
        guard let window, window.isMovable else { return }
        if ProbeSupport.isUIProbe {
            // Recorded where AppKit would be called: a synthetic event must
            // not start a real drag loop.
            probeWindowMoveCalls += 1
            return
        }
        if event.clickCount == 2 { window.performZoom(nil) } else { window.performDrag(with: event) }
    }

    /// MEMTERM_UI_PROBE: how many times a background handler reached the
    /// AppKit drag/zoom call.
    static var probeWindowMoveCalls = 0

    /// MEMTERM_UI_PROBE: the scrolling content view (the second background
    /// handler).
    var probeBackgroundContent: NSView { content }

    // MARK: - Probe support (MEMTERM_UI_PROBE): direct hit-test assertions
    // replace the old synthesized-event monitor BAND leg.

    /// The tabId under a point in the strip's CONTENT coordinates, or nil for
    /// background/gap space.
    func probeTabId(atContentX x: CGFloat) -> String? {
        guard let index = layoutModel.hitTest(x: Double(x)),
              case .tab(let id) = layoutModel.segments[index] else { return nil }
        return id
    }

    /// MEMTERM_UI_PROBE: drags a tab to a window point through the real
    /// press / drag / release path (released at `releasePoint`, default the
    /// drag point); returns what the workspace bar highlighted mid-drag.
    func probeDragTab(_ tabId: String, to windowPoint: NSPoint,
                      releaseAt releasePoint: NSPoint? = nil,
                      via waypoints: [NSPoint] = []) -> (chips: [String], newWorkspace: Bool)? {
        guard let item = items.first(where: { $0.tab?.tabId == tabId }), let window else { return nil }
        let start = item.convert(NSPoint(x: item.bounds.midX, y: item.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil,
                               eventNumber: 0, clickCount: 1, pressure: 1)
        }
        guard let down = event(.leftMouseDown, start),
              let drag = event(.leftMouseDragged, windowPoint),
              let up = event(.leftMouseUp, releasePoint ?? windowPoint) else { return nil }
        itemPressed(item, event: down)
        // Intermediate drag events (a live preview reorder on the way).
        for point in waypoints {
            if let step = event(.leftMouseDragged, point) { itemDragged(item, event: step) }
        }
        itemDragged(item, event: drag)
        let seen = (chips: host?.workspaceBar?.probeDropTargetChipIds() ?? [],
                    newWorkspace: host?.workspaceBar?.isNewWorkspaceDropTarget ?? false)
        itemMouseUp(item, event: up)
        return seen
    }

    func probeItemFrame(of tabId: String) -> NSRect? {
        items.first { $0.tab?.tabId == tabId }?.frame
    }

    /// The rendered text color of a tab's label (tint-contrast probe).
    func probeLabelColor(of tabId: String) -> NSColor? {
        items.first { $0.tab?.tabId == tabId }?.probeLabelColor
    }

    /// A tab label's frame in strip coordinates (council #2 coherence gate:
    /// the label text region is sampled on the rendered strip bitmap).
    func probeLabelFrame(of tabId: String) -> NSRect? {
        guard let item = items.first(where: { $0.tab?.tabId == tabId }),
              item.probeLabelFrame.width >= 1 else { return nil }
        return item.convert(item.probeLabelFrame, to: self)
    }

    /// FR-61: what a tab's indicator shows for agents, and the indicator
    /// view itself (for the rendered-pixel check).
    func probeAgentBadge(of tabId: String) -> AgentBadge? {
        items.first { $0.tab?.tabId == tabId }?.probeAgentBadge
    }

    func probeActivityView(of tabId: String) -> NSView? {
        items.first { $0.tab?.tabId == tabId }?.probeActivityView
    }

    /// MEMTERM_UI_PROBE: the strip's scroll offset and content insets —
    /// both must stay zero while every tab fits (founder bug 2026-11-23).
    var probeScrollState: (origin: NSPoint, insetTop: CGFloat) {
        (scrollView.contentView.bounds.origin, scrollView.contentInsets.top)
    }

    /// MEMTERM_UI_PROBE: document vs viewport width (overflow diagnostics).
    var probeWidths: (document: CGFloat, viewport: CGFloat, strip: CGFloat) {
        (content.frame.width, scrollView.contentView.bounds.width, bounds.width)
    }

    /// MEMTERM_UI_PROBE: tries to scroll the strip the way a drag or wheel
    /// would, returning where it ended up.
    func probeTryScroll(to point: NSPoint) -> NSPoint {
        scrollView.contentView.scroll(to: point)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        return scrollView.contentView.bounds.origin
    }

    /// MEMTERM_UI_PROBE: a tab item's frame in WINDOW coordinates.
    func probeItemFrameInWindow(of tabId: String) -> NSRect? {
        guard let item = items.first(where: { $0.tab?.tabId == tabId }) else { return nil }
        return item.convert(item.bounds, to: nil)
    }

    // FR-67 probe helpers.
    func probeSegments() -> [TabStripSegment] { layoutModel.segments }
    var probeSelection: [String] { selection.ids }
    func probeIsMarked(_ tabId: String) -> Bool {
        items.first { $0.tab?.tabId == tabId }?.probeInSelection == true
    }
    /// Clicks a tab through window.sendEvent with modifier flags.
    func probeClickTab(_ tabId: String, modifiers: NSEvent.ModifierFlags) {
        guard let item = items.first(where: { $0.tab?.tabId == tabId }), let window else { return }
        let point = item.convert(NSPoint(x: item.bounds.midX, y: item.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 1,
                                                 pressure: type == .leftMouseDown ? 1 : 0) else { continue }
            window.sendEvent(event)
        }
    }
    /// The tab context menu as a right-click on `tabId` would build it.
    func probeContextMenu(for tabId: String) -> NSMenu? {
        guard let item = items.first(where: { $0.tab?.tabId == tabId }) else { return nil }
        return contextMenu(for: item)
    }
    /// A group label's center in window coordinates (drop target for drags).
    func probeLabelCenterInWindow(_ groupId: String) -> NSPoint? {
        guard let view = groupLabels[groupId], !view.isHidden else { return nil }
        return view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    }
    /// Drags a group label to a window point through its real mouse path.
    func probeDragLabel(_ groupId: String, to point: NSPoint) {
        guard let view = groupLabels[groupId], let window else { return }
        let start = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType, _ at: NSPoint) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: at, modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil,
                               eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
        }
        if let down = event(.leftMouseDown, start) { view.mouseDown(with: down) }
        for step in 1...8 {
            let t = CGFloat(step) / 8
            let at = NSPoint(x: start.x + (point.x - start.x) * t, y: start.y)
            if let drag = event(.leftMouseDragged, at) { view.mouseDragged(with: drag) }
        }
        if let up = event(.leftMouseUp, NSPoint(x: point.x, y: start.y)) { view.mouseUp(with: up) }
    }
    var probeAvailableWidth: CGFloat { scrollView.frame.width }
    func probeGroupLabelText(of groupId: String) -> String? { groupLabels[groupId]?.text }
    func probeGroupLabelView(_ groupId: String) -> TabGroupLabelView? { groupLabels[groupId] }
    /// A group label's frame in this strip's coordinates.
    /// Border off and back on, so the probe can prove the border (not the
    /// pill or a tab) is what paints the box's edge.
    func probeSetGroupBoxBorder(_ groupId: String, on: Bool) {
        groupBoxes[groupId]?.layer?.borderWidth = on ? TabGroupBoxView.borderWidth : 0
    }
    /// The box's view frame and its layer's frame (content coordinates),
    /// to tell a layer that has not caught up with its view.
    func probeGroupBoxGeometry(of groupId: String) -> String {
        guard let box = groupBoxes[groupId] else { return "none" }
        let l = box.layer?.frame ?? .zero
        return "view=\(Int(box.frame.minX)),\(Int(box.frame.width)) layer=\(Int(l.minX)),\(Int(l.width)) super=\(box.layer?.superlayer != nil)"
    }
    func probeGroupBoxFrame(of groupId: String) -> NSRect? {
        guard let box = groupBoxes[groupId], !box.isHidden else { return nil }
        return box.convert(box.bounds, to: self)
    }
    /// The group's box contains its label and every visible member tab
    /// (all in content coordinates), and it has at least the label.
    func probeGroupBoxEncloses(_ groupId: String) -> (encloses: Bool, parts: Int) {
        guard let box = groupBoxes[groupId], !box.isHidden, let label = groupLabels[groupId] else { return (false, 0) }
        let members = items.filter { $0.tab?.tabGroupId == groupId && !$0.isHidden }.map(\.frame)
        let parts = [label.frame] + members
        let room = box.frame.insetBy(dx: -0.5, dy: -0.5)
        return (parts.allSatisfy { room.contains($0) }, parts.count)
    }
    func probeGroupLabelFrame(of groupId: String) -> NSRect? {
        guard let view = groupLabels[groupId], !view.isHidden else { return nil }
        return view.convert(view.bounds, to: self)
    }
    /// Clicks a group label over its text, through window.sendEvent (real
    /// hit-testing and first-click routing). Returns what the window's hit
    /// test found at that point.
    @discardableResult
    func probeClickLabel(_ groupId: String) -> NSView? {
        guard let view = groupLabels[groupId], let window, let frameView = window.contentView?.superview else { return nil }
        let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        let hit = frameView.hitTest(point)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 1,
                                                 pressure: type == .leftMouseDown ? 1 : 0) else { continue }
            window.sendEvent(event)
        }
        return hit
    }

    /// Every tab item in the strip, shown or folded inside a collapsed group
    /// (counts and journal/live membership).
    func probeTabIds() -> [String] {
        items.compactMap { $0.tab?.tabId }
    }

    /// Only the tabs SHOWN in the strip (what can be hit-tested or clicked).
    func probeVisibleTabIds() -> [String] {
        items.filter { !$0.isHidden }.compactMap { $0.tab?.tabId }
    }

    /// Council #10 alignment gate: the strip "+" frame in WINDOW coordinates
    /// (compared against the bar row's gear).
    func probePlusFrameInWindow() -> NSRect? {
        guard plusButton.window != nil else { return nil }
        return plusButton.convert(plusButton.bounds, to: nil)
    }

    /// Council #10 hierarchy gate: the rendered point size of a tab label.
    func probeLabelFontSize(of tabId: String) -> CGFloat? {
        items.first { $0.tab?.tabId == tabId }?.probeLabelFontSize
    }

    /// Council #4: how a too-long title truncates (middle, keeping the leaf).
    func probeLabelLineBreak(of tabId: String) -> NSLineBreakMode? {
        items.first { $0.tab?.tabId == tabId }?.probeLabelLineBreak
    }

    /// The rendered BODY fill of a tab (whole-tab tint probe — the founder's
    /// ask is the tab body tinted, not a text attribute).
    func probeBodyColor(of tabId: String) -> CGColor? {
        items.first { $0.tab?.tabId == tabId }?.layer?.backgroundColor
    }

    /// Clicks a tab's hover ✕ through the real button action (FR-56 probe:
    /// the gesture chain closeTapped → closeItem → tab.close()).
    func probeClickClose(of tabId: String) -> Bool {
        guard let item = items.first(where: { $0.tab?.tabId == tabId }) else { return false }
        item.probeClickClose()
        return true
    }

    /// Delivers a double-click to a tab body — the rename gesture — through
    /// the item's real mouseDown path.
    func probeDoubleClickTab(_ tabId: String) -> Bool {
        guard let item = items.first(where: { $0.tab?.tabId == tabId }),
              let window = item.window else { return false }
        let center = item.convert(NSPoint(x: item.bounds.midX, y: item.bounds.midY), to: nil)
        guard let event = NSEvent.mouseEvent(
            with: .leftMouseDown, location: center, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 2, pressure: 1) else { return false }
        item.mouseDown(with: event)
        return true
    }
}

/// The strip's clip view: vertical origin pinned at 0, horizontal origin
/// clamped to the overflow range (0 when every tab fits), so no drag,
/// autoscroll, wheel or inset can ever leave the tabs shifted.
/// Spec 2026-12-13 (tab group enclosure, look A): the group color at low
/// opacity with a border in the full color. Its corners nest around the
/// tabs' (tab radius + the box padding). Never takes clicks: the padding is a
/// gap, and the label and tabs above it handle their own.
final class TabGroupBoxView: NSView {
    static let fillAlpha = CGFloat(GroupedTabBody.boxFillAlpha)
    static let borderWidth: CGFloat = 1.5

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(color: NSColor, scale: CGFloat) {
        layer?.backgroundColor = color.withAlphaComponent(Self.fillAlpha).cgColor
        layer?.borderColor = color.cgColor
        layer?.borderWidth = Self.borderWidth
        layer?.cornerRadius = (6 * scale).rounded() + CGFloat(TabStripSegments.groupPadding)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class TabStripClipView: NSClipView {
    /// y always 0; x within the overflow range for a viewport `width` wide
    /// (0 when every tab fits).
    private func clamped(_ origin: NSPoint, width: CGFloat) -> NSPoint {
        let docWidth = documentView?.frame.width ?? 0
        return NSPoint(x: min(max(0, origin.x), max(0, docWidth - width)), y: 0)
    }

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        // The PROPOSED viewport's width: during a resize the current bounds
        // are stale and would clamp x too early.
        rect.origin = clamped(rect.origin, width: rect.width)
        return rect
    }

    // scroll(to:) and setBoundsOrigin do not go through constrainBoundsRect.
    override func scroll(to newOrigin: NSPoint) {
        super.scroll(to: clamped(newOrigin, width: bounds.width))
    }

    override func setBoundsOrigin(_ newOrigin: NSPoint) {
        super.setBoundsOrigin(clamped(newOrigin, width: bounds.width))
    }
}

/// Scrollable strip content: background drags the window.
final class TabStripBackgroundView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override var isFlipped: Bool { false }

    override func mouseDown(with event: NSEvent) {
        TabStripView.backgroundMouseDown(window, with: event)
    }
}

/// One tab body in the strip.
final class TabItemView: NSView {
    private unowned let app: MemtermAppDelegate
    private weak var strip: TabStripView?
    private(set) weak var tab: TerminalWindowController?

    private let label = NSTextField(labelWithString: "")
    private let activityView = TabActivityIndicatorView()
    private let closeButton = NSButton()
    private var selected = false
    private var hovered = false
    /// Appearance › Size: pill font + decorations scale off ChromeMetrics
    /// (reference design: 11pt label, 16pt activity mark, 14pt ✕).
    private var metrics = ChromeMetrics.reference
    private var activitySize: NSLayoutConstraint!
    private var closeSize: NSLayoutConstraint!

    init(app: MemtermAppDelegate, strip: TabStripView, tab: TerminalWindowController) {
        self.app = app
        self.strip = strip
        self.tab = tab
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6

        label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        // Council #4: titles are host:path shaped — the interesting parts are
        // the ends, so a too-long title loses its MIDDLE, never its leaf.
        label.lineBreakMode = .byTruncatingMiddle
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        activityView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(activityView)

        closeButton.isBordered = false
        closeButton.setButtonType(.momentaryChange)
        closeButton.image = NSImage(systemSymbolName: "xmark",
                                    accessibilityDescription: "Close Tab")?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .bold))
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.alphaValue = 0  // revealed on hover
        closeButton.target = self
        closeButton.action = #selector(closeTapped(_:))
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(closeButton)

        activitySize = activityView.widthAnchor.constraint(equalToConstant: 16)
        closeSize = closeButton.widthAnchor.constraint(equalToConstant: 14)
        NSLayoutConstraint.activate([
            activityView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            activityView.centerYAnchor.constraint(equalTo: centerYAnchor),
            activitySize,
            activityView.heightAnchor.constraint(equalTo: activityView.widthAnchor),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeSize,
            closeButton.heightAnchor.constraint(equalTo: closeButton.widthAnchor),
            label.leadingAnchor.constraint(equalTo: activityView.trailingAnchor, constant: 1),
            label.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -1),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// A tab body handles its own clicks — never a window drag.
    override var mouseDownCanMoveWindow: Bool { false }

    /// Founder bug 2026-11-23: a click on a tab of an inactive window (the
    /// drop-down over another app, most of all) selects it on the FIRST
    /// click, like browser tabs — AppKit otherwise spends it on activation.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var probeLabelColor: NSColor? { label.textColor }
    var probeAgentBadge: AgentBadge { activityView.agentBadge }
    var probeActivityView: NSView { activityView }
    var probeLabelFrame: NSRect { label.frame }
    var probeLabelFontSize: CGFloat { label.font?.pointSize ?? 0 }
    var probeLabelLineBreak: NSLineBreakMode { label.lineBreakMode }

    private var inSelection = false

    /// FR-67: part of the strip's multi-selection (an accent ring).
    func setInSelection(_ on: Bool) {
        guard on != inSelection else { return }
        inSelection = on
        layer?.borderWidth = on ? 1.5 : 0
        layer?.borderColor = on ? NSColor.controlAccentColor.cgColor : nil
    }

    var probeInSelection: Bool { inSelection }

    func configure(selected: Bool) {
        self.selected = selected
        apply(metrics: app.chromeMetrics)
        guard let tab else { return }
        label.stringValue = tab.displayTitle
        toolTip = tab.displayTitle
        setAccessibilityLabel(tab.displayTitle)
        setAccessibilityValue(selected)
        activityView.apply(state: selected ? .idle : tab.activityStateForProbe(),
                           agent: app.agentStatus.badge(forTab: tab).shownOnTab(selected: selected))
        repaint()
    }

    /// Full-tab tint (founder's screenshot): the selected tab gets the full-
    /// saturation fill with a luminance-contrast label; unselected tabs are
    /// tinted at reduced alpha; nil color falls back to system materials.
    func repaint() {
        guard let tab else { return }
        // Chrome follows the theme (council #2): dynamic colors resolve
        // against this window's theme-derived appearance, not the app's.
        effectiveAppearance.performAsCurrentDrawingAppearance { repaintResolved(tab) }
    }

    private func repaintResolved(_ tab: TerminalWindowController) {
        let tint = tab.tabColor.map { MemtermAppDelegate.nsColor(hex: $0) }
        // Founder 2026-12-16: inside a group's box the body is opaque
        // (GroupedTabBody), so the box tint frames each tab instead of
        // showing through it.
        if let groupId = tab.tabGroupId, app.tabGroups[groupId] != nil {
            let tintRGB = tab.tabColor.flatMap { ConfigRGB(hex: $0) }
            let body = GroupedTabBody.fill(ground: app.config.themeBackground, tint: tintRGB,
                                           selected: selected, hovered: hovered)
            layer?.backgroundColor = body.nsColor.cgColor
            if let tintRGB, selected {
                label.textColor = TabTint.useDarkText(red: Double(tintRGB.red) / 255, green: Double(tintRGB.green) / 255,
                                                      blue: Double(tintRGB.blue) / 255) ? .black : .white
            } else {
                label.textColor = selected || tintRGB != nil ? .labelColor : .secondaryLabelColor
            }
        } else if let tint {
            let srgb = tint.usingColorSpace(.sRGB) ?? tint
            let darkText = TabTint.useDarkText(red: Double(srgb.redComponent),
                                               green: Double(srgb.greenComponent),
                                               blue: Double(srgb.blueComponent))
            if selected {
                layer?.backgroundColor = tint.cgColor
                label.textColor = darkText ? .black : .white
            } else {
                layer?.backgroundColor = tint.withAlphaComponent(hovered ? 0.45 : 0.32).cgColor
                label.textColor = .labelColor
            }
        } else if selected {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.16).cgColor
            label.textColor = .labelColor
        } else {
            layer?.backgroundColor = NSColor.labelColor
                .withAlphaComponent(hovered ? 0.08 : 0.04).cgColor
            label.textColor = .secondaryLabelColor
        }
        label.font = NSFont.systemFont(ofSize: CGFloat(metrics.pillFontSize),
                                       weight: selected ? .semibold : .medium)
    }

    /// Appearance › Size: scale the pill's decorations off ChromeMetrics
    /// (the label font is set in repaint, which every configure runs).
    private func apply(metrics: ChromeMetrics) {
        guard metrics != self.metrics else { return }
        self.metrics = metrics
        let s = CGFloat(metrics.scale)
        activitySize.constant = (16 * s).rounded()
        closeSize.constant = (14 * s).rounded()
        layer?.cornerRadius = (6 * s).rounded()
        closeButton.image = NSImage(systemSymbolName: "xmark",
                                    accessibilityDescription: "Close Tab")?
            .withSymbolConfiguration(.init(pointSize: (8 * s).rounded(), weight: .bold))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        repaint()
    }

    // MARK: - Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .activeAlways],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        closeButton.animator().alphaValue = 1
        repaint()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        closeButton.animator().alphaValue = 0
        repaint()
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            strip?.renameItem(self)
            return
        }
        strip?.itemPressed(self, event: event)
    }

    override func mouseDragged(with event: NSEvent) {
        strip?.itemDragged(self, event: event)
    }

    override func mouseUp(with event: NSEvent) {
        strip?.itemMouseUp(self, event: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        strip?.contextMenu(for: self)
    }

    @objc private func closeTapped(_ sender: Any?) {
        strip?.closeItem(self)
    }

    /// MEMTERM_UI_PROBE: presses the hover ✕ through its real target/action.
    func probeClickClose() {
        closeButton.performClick(nil)
    }
}
