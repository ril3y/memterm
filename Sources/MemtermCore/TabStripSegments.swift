/// FR-67: the tab strip as segments: a label before each group's tabs, then
/// the tabs that are visible. A tab is hidden when its group is collapsed and
/// it is not the selected tab. With no groups this is exactly
/// `TabStripLayout`: the view is only a renderer.

public enum TabStripSegment: Equatable, Sendable {
    case label(groupId: String)
    case tab(tabId: String)
}

/// Where a dragged tab lands: an ordinary reorder to an index in the
/// pre-move entries (`TabReorder.move` semantics, followed by
/// `TabGroupOrder.afterDrop`), or onto a collapsed group's label, which adds
/// it to the end of that group.
public enum TabStripDrop: Equatable, Sendable {
    case reorder(to: Int)
    case appendToGroup(String)
}

/// A group's box: its outer left and right edges in content coordinates,
/// padding included.
public struct TabGroupSpan: Equatable, Sendable {
    public let x0: Double
    public let x1: Double
}

public struct TabStripSegments: Equatable {
    public static let labelMaxWidth: Double = 160
    public static let labelMinWidth: Double = 28
    /// Room inside a group's box on its left and right. Only group
    /// boundaries get it, so a strip with no groups is unchanged.
    public static let groupPadding: Double = 3

    public let segments: [TabStripSegment]
    public let tabWidth: Double
    public let needsScroll: Bool
    public let contentWidth: Double
    /// One box per group drawn in this strip: its label and visible members.
    public let groupSpans: [String: TabGroupSpan]

    private let entries: [TabGroupEntry]
    private let groups: [String: TabGroup]
    private let origins: [Double]
    private let widths: [Double]

    public static func isHidden(_ entry: TabGroupEntry, groups: [String: TabGroup], activeTabId: String?) -> Bool {
        guard let g = entry.groupId, let group = groups[g] else { return false }
        return group.collapsed && entry.tabId != activeTabId
    }

    public static func collapsedBadge(_ memberBadges: [AgentBadge]) -> AgentBadge {
        AgentBadge.strongest(memberBadges)
    }

    public init(entries: [TabGroupEntry], groups: [String: TabGroup], activeTabId: String?,
                labelWidth: (String) -> Double, available: Double) {
        self.entries = entries
        self.groups = groups
        var segments: [TabStripSegment] = []
        // The group each segment belongs to (nil: ungrouped), recorded here
        // so layout never searches the entries again.
        var owner: [String?] = []
        var labeled = Set<String>()
        for entry in entries {
            let g = entry.groupId.flatMap { groups[$0] != nil ? $0 : nil }
            if let g, labeled.insert(g).inserted {
                segments.append(.label(groupId: g))
                owner.append(g)
            }
            if !Self.isHidden(entry, groups: groups, activeTabId: activeTabId) {
                segments.append(.tab(tabId: entry.tabId))
                owner.append(g)
            }
        }
        // Only a group's run that starts at its label gets the box. Mid-drag a
        // member can sit past another group before release; it is drawn as
        // an ordinary tab until the drop settles membership.
        for i in owner.indices where owner[i] != nil {
            let isLabel: Bool
            if case .label = segments[i] { isLabel = true } else { isLabel = false }
            if !isLabel, i == 0 || owner[i - 1] != owner[i] { owner[i] = nil }
        }
        self.segments = segments
        let labelWidths: [String: Double] = Dictionary(uniqueKeysWithValues: labeled.map {
            ($0, min(Self.labelMaxWidth, max(Self.labelMinWidth, labelWidth($0))))
        })
        let tabCount = segments.filter { if case .tab = $0 { return true } else { return false } }.count
        let labelTotal = labelWidths.values.reduce(0, +)
        let gaps = Double(max(0, segments.count - 1)) * TabStripLayout.tabGap
        let padBefore = owner.indices.map { i in owner[i] != nil && (i == 0 || owner[i - 1] != owner[i]) }
        let padAfter = owner.indices.map { i in owner[i] != nil && (i == owner.count - 1 || owner[i + 1] != owner[i]) }
        let padding = Double(padBefore.filter { $0 }.count + padAfter.filter { $0 }.count) * Self.groupPadding
        var tabWidth = 0.0
        var belowMin = false
        if tabCount > 0, available > 0 {
            let equal = (available - labelTotal - gaps - padding) / Double(tabCount)
            let width = min(TabStripLayout.maxTabWidth, equal)
            if width < TabStripLayout.minTabWidth {
                tabWidth = TabStripLayout.minTabWidth
                belowMin = true
            } else {
                tabWidth = width
            }
        }
        self.tabWidth = tabWidth
        var origins: [Double] = []
        var widths: [Double] = []
        var spans: [String: TabGroupSpan] = [:]
        var x = 0.0
        for (i, segment) in segments.enumerated() {
            let w: Double
            switch segment {
            case .label(let g): w = labelWidths[g] ?? Self.labelMinWidth
            case .tab: w = tabWidth
            }
            if padBefore[i] { x += Self.groupPadding }
            origins.append(x)
            widths.append(w)
            if let g = owner[i] {
                let x0 = spans[g]?.x0 ?? x - Self.groupPadding
                spans[g] = TabGroupSpan(x0: x0, x1: x + w + Self.groupPadding)
            }
            x += w
            if padAfter[i] { x += Self.groupPadding }
            x += TabStripLayout.tabGap
        }
        self.origins = origins
        self.widths = widths
        self.groupSpans = spans
        let content = segments.isEmpty || (tabCount > 0 && available <= 0) ? 0 : x - TabStripLayout.tabGap
        self.contentWidth = content
        self.needsScroll = belowMin || (available > 0 && content > available + 1e-9)
    }

    public func xOrigin(of segmentIndex: Int) -> Double { origins[segmentIndex] }
    public func width(of segmentIndex: Int) -> Double { widths[segmentIndex] }

    /// The segment under content-coordinate `x`, or nil for a gap or the
    /// trailing space.
    public func hitTest(x: Double) -> Int? {
        guard x >= 0 else { return nil }
        for i in origins.indices where x >= origins[i] && x <= origins[i] + widths[i] { return i }
        return nil
    }

    /// Drag-reorder target while the dragged tab's center sits at `x`. Over
    /// a tab: that tab's index. Over an expanded label: the group's first
    /// member. Over a collapsed label: append to that group. Left of the
    /// strip clamps to 0. With no groups this is `TabStripLayout.dropIndex`.
    public func dropTarget(forDragCenterX x: Double) -> TabStripDrop {
        dropTarget(forDragCenterX: x, draggedIndex: nil)
    }

    /// `draggedIndex` (the dragged tab's current entry index) makes the
    /// expanded-label slot stable: it means "just before the group", so a tab
    /// coming from the left stays left of the first member instead of
    /// swapping with it on every drag event.
    public func dropTarget(forDragCenterX x: Double, draggedIndex: Int?) -> TabStripDrop {
        guard !entries.isEmpty, !segments.isEmpty, x >= origins[0] else { return .reorder(to: 0) }
        var slot = 0
        for i in origins.indices where origins[i] <= x { slot = i }
        switch segments[slot] {
        case .tab(let id):
            return .reorder(to: entries.firstIndex { $0.tabId == id } ?? 0)
        case .label(let g):
            if groups[g]?.collapsed == true { return .appendToGroup(g) }
            let first = entries.firstIndex { $0.groupId == g } ?? 0
            if let from = draggedIndex, from < first { return .reorder(to: first - 1) }
            return .reorder(to: first)
        }
    }
}
