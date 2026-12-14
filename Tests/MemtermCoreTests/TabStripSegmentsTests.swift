import XCTest
@testable import MemtermCore

/// FR-67: the strip lays out group labels and visible tabs; with no groups it
/// must match TabStripLayout exactly.
final class TabStripSegmentsTests: XCTestCase {
    private func e(_ specs: String...) -> [TabGroupEntry] {
        specs.map { spec in
            let parts = spec.split(separator: ":").map(String.init)
            return TabGroupEntry(tabId: parts[0], groupId: parts.count > 1 ? parts[1] : nil)
        }
    }
    private func group(_ id: String, collapsed: Bool = false) -> [String: TabGroup] {
        [id: TabGroup(id: id, workspaceId: "w", name: id, color: "#0a84ff", collapsed: collapsed)]
    }
    private func layout(_ entries: [TabGroupEntry], _ groups: [String: TabGroup] = [:], active: String? = nil,
                        label: Double = 60, available: Double = 1200) -> TabStripSegments {
        TabStripSegments(entries: entries, groups: groups, activeTabId: active,
                         labelWidth: { _ in label }, available: available)
    }

    func testNoGroupsMatchesTabStripLayout() {
        for count in [1, 3, 12, 40] {
            for available in [600.0, 1200, 2400] {
                let entries = (0..<count).map { TabGroupEntry(tabId: "t\($0)", groupId: nil) }
                let seg = layout(entries, available: available)
                let old = TabStripLayout(available: available, count: count)
                XCTAssertEqual(seg.segments, entries.map { .tab(tabId: $0.tabId) })
                XCTAssertEqual(seg.tabWidth, old.tabWidth, accuracy: 1e-9, "\(count)@\(available)")
                XCTAssertEqual(seg.needsScroll, old.needsScroll, "\(count)@\(available)")
                XCTAssertEqual(seg.contentWidth, old.contentWidth, accuracy: 1e-9, "\(count)@\(available)")
                for i in 0..<count {
                    XCTAssertEqual(seg.xOrigin(of: i), old.xOrigin(of: i), accuracy: 1e-9)
                    XCTAssertEqual(seg.hitTest(x: old.xOrigin(of: i) + 1), old.hitTest(x: old.xOrigin(of: i) + 1))
                }
                XCTAssertTrue(seg.groupSpans.isEmpty)
            }
        }
    }

    func testCollapsedGroupShowsOnlyItsLabel() {
        let seg = layout(e("a:g1", "b:g1", "c"), group("g1", collapsed: true), active: "c")
        XCTAssertEqual(seg.segments, [.label(groupId: "g1"), .tab(tabId: "c")])
    }

    func testActiveTabInCollapsedGroupStaysVisible() {
        let seg = layout(e("a:g1", "b:g1", "c"), group("g1", collapsed: true), active: "a")
        XCTAssertEqual(seg.segments, [.label(groupId: "g1"), .tab(tabId: "a"), .tab(tabId: "c")])
        XCTAssertFalse(TabStripSegments.isHidden(TabGroupEntry(tabId: "a", groupId: "g1"),
                                                 groups: group("g1", collapsed: true), activeTabId: "a"))
        XCTAssertTrue(TabStripSegments.isHidden(TabGroupEntry(tabId: "b", groupId: "g1"),
                                                groups: group("g1", collapsed: true), activeTabId: "a"))
    }

    func testExpandedGroupLabelPrecedesItsTabs() {
        let seg = layout(e("x", "a:g1", "b:g1", "c"), group("g1"), active: "x")
        XCTAssertEqual(seg.segments, [.tab(tabId: "x"), .label(groupId: "g1"), .tab(tabId: "a"),
                                      .tab(tabId: "b"), .tab(tabId: "c")])
        // Gap between every pair of segments; the label has its own width;
        // the group's box adds its padding before the label.
        XCTAssertEqual(seg.xOrigin(of: 1), seg.tabWidth + TabStripLayout.tabGap + TabStripSegments.groupPadding, accuracy: 1e-9)
        XCTAssertEqual(seg.xOrigin(of: 2), seg.xOrigin(of: 1) + 60 + TabStripLayout.tabGap, accuracy: 1e-9)
    }

    func testUnknownGroupIdIsDrawnUngrouped() {
        let seg = layout(e("a:gone", "b"), [:], active: "b")
        XCTAssertEqual(seg.segments, [.tab(tabId: "a"), .tab(tabId: "b")])
    }

    func testLabelWidthIsClamped() {
        let wide = layout(e("a:g1"), group("g1"), active: "a", label: 999)
        XCTAssertEqual(wide.width(of: 0), TabStripSegments.labelMaxWidth)
        XCTAssertEqual(TabStripSegments.labelMaxWidth, 160)
        let narrow = layout(e("a:g1"), group("g1"), active: "a", label: 0)
        XCTAssertEqual(narrow.width(of: 0), TabStripSegments.labelMinWidth)
        XCTAssertEqual(TabStripSegments.labelMinWidth, 28)
    }

    func testHitTestFindsLabelsAndTabsAndGaps() {
        let seg = layout(e("a:g1", "b"), group("g1"), active: "b")
        XCTAssertEqual(seg.hitTest(x: seg.xOrigin(of: 0) + 1), 0, "label")
        XCTAssertEqual(seg.hitTest(x: seg.xOrigin(of: 1) + 1), 1, "tab a")
        XCTAssertNil(seg.hitTest(x: seg.xOrigin(of: 1) - TabStripLayout.tabGap / 2), "gap")
        XCTAssertNil(seg.hitTest(x: -1))
        XCTAssertNil(seg.hitTest(x: seg.contentWidth + 10), "trailing space")
    }

    /// Applies a drop the way the strip will: a reorder then the drop rule,
    /// or an append to a collapsed group.
    private func apply(_ drop: TabStripDrop, moving id: String, in entries: [TabGroupEntry]) -> [String] {
        let result: [TabGroupEntry]
        switch drop {
        case .appendToGroup(let g):
            result = TabGroupOrder.adding([id], to: g, in: entries)
        case .reorder(let to):
            let from = entries.firstIndex { $0.tabId == id }!
            result = TabGroupOrder.afterDrop([id], in: TabReorder.move(entries, from: from, to: to))
        }
        return result.map { entry in entry.groupId.map { "\(entry.tabId):\($0)" } ?? entry.tabId }
    }

    func testDropOnACollapsedLabelAppendsToThatGroupFromEitherSide() {
        let g = group("g1", collapsed: true)
        let fromLeft = e("x", "a:g1", "b:g1", "c")
        let left = layout(fromLeft, g, active: "x")
        XCTAssertEqual(left.segments, [.tab(tabId: "x"), .label(groupId: "g1"), .tab(tabId: "c")])
        let overLabel = left.dropTarget(forDragCenterX: left.xOrigin(of: 1) + 5)
        XCTAssertEqual(overLabel, .appendToGroup("g1"))
        XCTAssertEqual(apply(overLabel, moving: "x", in: fromLeft), ["a:g1", "b:g1", "x:g1", "c"])

        let fromRight = e("a:g1", "b:g1", "c", "x")
        let right = layout(fromRight, g, active: "x")
        let overLabel2 = right.dropTarget(forDragCenterX: 5)
        XCTAssertEqual(apply(overLabel2, moving: "x", in: fromRight), ["a:g1", "b:g1", "x:g1", "c"])

        let trailing = e("x", "a:g1", "b:g1")
        let t = layout(trailing, g, active: "x")
        let overLabel3 = t.dropTarget(forDragCenterX: t.xOrigin(of: 1) + 5)
        XCTAssertEqual(apply(overLabel3, moving: "x", in: trailing), ["a:g1", "b:g1", "x:g1"])
    }

    func testOrdinaryDropsStillReorderAndSkipHiddenTabs() {
        let entries = e("a:g1", "b:g1", "c", "d")
        let seg = layout(entries, group("g1", collapsed: true), active: "d")
        XCTAssertEqual(seg.segments, [.label(groupId: "g1"), .tab(tabId: "c"), .tab(tabId: "d")])
        XCTAssertEqual(seg.dropTarget(forDragCenterX: seg.xOrigin(of: 1) + 5), .reorder(to: 2), "over c")
        XCTAssertEqual(apply(seg.dropTarget(forDragCenterX: seg.xOrigin(of: 1) + 5), moving: "d", in: entries),
                       ["a:g1", "b:g1", "d", "c"])
        XCTAssertEqual(seg.dropTarget(forDragCenterX: -50), .reorder(to: 0), "clamped")
        let open = layout(entries, group("g1"), active: "d")
        XCTAssertEqual(open.dropTarget(forDragCenterX: 5), .reorder(to: 0), "over an expanded label: its first member")
        // No groups: identical to TabStripLayout.dropIndex.
        let plain = (0..<6).map { TabGroupEntry(tabId: "t\($0)", groupId: nil) }
        let p = layout(plain)
        let old = TabStripLayout(available: 1200, count: 6)
        for x in stride(from: 0.0, through: p.contentWidth, by: 37) {
            XCTAssertEqual(p.dropTarget(forDragCenterX: x), .reorder(to: old.dropIndex(forDragCenterX: x)), "x=\(x)")
        }
    }

    func testEqualityCoversHiddenMembers() {
        let g = group("g1", collapsed: true)
        let one = layout(e("a:g1", "x"), g, active: "x")
        let two = layout(e("a:g1", "b:g1", "x"), g, active: "x")
        XCTAssertEqual(one.segments, two.segments, "same visible strip")
        XCTAssertNotEqual(one, two, "different hidden members are different layouts")
    }

    func testCollapsedBadgeIsStrongest() {
        XCTAssertEqual(TabStripSegments.collapsedBadge([.working, .blocked, .done]), .blocked)
        XCTAssertEqual(TabStripSegments.collapsedBadge([]), AgentBadge.none)
    }

    // MARK: - Group box (enclosure): padding at group boundaries and spans

    private let pad = TabStripSegments.groupPadding
    private let gap = TabStripLayout.tabGap

    func testGroupSpanWrapsLabelAndMembersWithPadding() {
        let seg = layout(e("x", "a:g1", "b:g1"), group("g1"), active: "x")
        guard let span = seg.groupSpans["g1"] else { return XCTFail("no span for g1") }
        XCTAssertEqual(seg.xOrigin(of: 1), seg.xOrigin(of: 0) + seg.tabWidth + gap + pad, accuracy: 1e-9)
        XCTAssertEqual(span.x0, seg.xOrigin(of: 1) - pad, accuracy: 1e-9)
        XCTAssertEqual(span.x1, seg.xOrigin(of: 3) + seg.width(of: 3) + pad, accuracy: 1e-9)
        XCTAssertEqual(seg.contentWidth, span.x1, accuracy: 1e-9)
    }

    func testCollapsedSpanWrapsOnlyThePill() {
        let seg = layout(e("a:g1", "b:g1", "c"), group("g1", collapsed: true), active: "c")
        guard let span = seg.groupSpans["g1"] else { return XCTFail("no span for g1") }
        XCTAssertEqual(span.x0, seg.xOrigin(of: 0) - pad, accuracy: 1e-9)
        XCTAssertEqual(span.x1, seg.xOrigin(of: 0) + seg.width(of: 0) + pad, accuracy: 1e-9)
        XCTAssertEqual(seg.xOrigin(of: 1), span.x1 + gap, accuracy: 1e-9)
    }

    func testCollapsedSpanIncludesTheVisibleActiveTab() {
        let seg = layout(e("a:g1", "b:g1", "c"), group("g1", collapsed: true), active: "a")
        guard let span = seg.groupSpans["g1"] else { return XCTFail("no span for g1") }
        XCTAssertEqual(seg.segments[1], .tab(tabId: "a"))
        XCTAssertEqual(span.x1, seg.xOrigin(of: 1) + seg.tabWidth + pad, accuracy: 1e-9)
    }

    func testAdjacentGroupsDoNotOverlap() {
        let groups = group("A").merging(group("B")) { a, _ in a }
        let seg = layout(e("a:A", "b:A", "c:B", "d:B"), groups, active: "a")
        guard let a = seg.groupSpans["A"], let b = seg.groupSpans["B"] else { return XCTFail("missing spans") }
        XCTAssertLessThanOrEqual(a.x1 + gap, b.x0 + 1e-9)
        XCTAssertGreaterThanOrEqual(a.x0, -1e-9)
    }

    func testPaddingCountsInContentWidthAndScroll() {
        // Room for exactly the old (unpadded) content: tabs shrink to fit the padding.
        let entries = e("x", "a:g1", "b:g1")
        let roomy = layout(entries, group("g1"), active: "x", available: 600)
        XCTAssertFalse(roomy.needsScroll)
        XCTAssertLessThanOrEqual(roomy.contentWidth, 600 + 1e-9)
        // At the minimum tab width the padding pushes the strip into scrolling.
        let tight = 3 * TabStripLayout.minTabWidth + 60 + 3 * gap
        let squeezed = layout(entries, group("g1"), active: "x", available: tight)
        XCTAssertEqual(squeezed.tabWidth, TabStripLayout.minTabWidth, accuracy: 1e-9)
        XCTAssertEqual(squeezed.contentWidth, tight + 2 * pad, accuracy: 1e-9)
        XCTAssertTrue(squeezed.needsScroll)
    }

    /// Codex review: mid-drag a group can be split (B dragged past group H's
    /// tabs before release). G's box keeps to its label's run and never
    /// reaches over H; the stray member gets no padding and no box.
    func testASplitGroupMidDragKeepsItsBoxToTheLabelsRun() {
        let groups = group("G").merging(group("H")) { a, _ in a }
        let seg = layout(e("A:G", "X:H", "Y:H", "B:G"), groups, active: "A")
        XCTAssertEqual(seg.segments, [.label(groupId: "G"), .tab(tabId: "A"), .label(groupId: "H"),
                                      .tab(tabId: "X"), .tab(tabId: "Y"), .tab(tabId: "B")])
        guard let g = seg.groupSpans["G"], let h = seg.groupSpans["H"] else { return XCTFail("missing spans") }
        XCTAssertEqual(g.x1, seg.xOrigin(of: 1) + seg.tabWidth + pad, accuracy: 1e-9)
        XCTAssertLessThanOrEqual(g.x1 + gap, h.x0 + 1e-9)
        XCTAssertEqual(h.x1, seg.xOrigin(of: 4) + seg.tabWidth + pad, accuracy: 1e-9)
        XCTAssertEqual(seg.xOrigin(of: 5), h.x1 + gap, accuracy: 1e-9, "the stray member gets no padding")
        XCTAssertEqual(seg.contentWidth, seg.xOrigin(of: 5) + seg.tabWidth, accuracy: 1e-9)
    }

    func testPaddingIsAGapForHitsAndDrops() {
        let seg = layout(e("x", "a:g1", "b:g1", "y"), group("g1"), active: "x")
        guard let span = seg.groupSpans["g1"] else { return XCTFail("no span for g1") }
        XCTAssertNil(seg.hitTest(x: span.x0 + 1))
        XCTAssertNil(seg.hitTest(x: span.x1 - 1))
        XCTAssertEqual(seg.dropTarget(forDragCenterX: span.x0 + 1), seg.dropTarget(forDragCenterX: span.x0 - 1))
        XCTAssertEqual(seg.dropTarget(forDragCenterX: span.x1 - 1), seg.dropTarget(forDragCenterX: seg.xOrigin(of: 3) + 1))
    }
}

/// Final review #1: a drag over an expanded label must reach a fixed point,
/// not flip the tab in and out of the group on every event.
final class TabStripDropStabilityTests: XCTestCase {
    func testDragOverAnExpandedLabelIsAFixedPoint() {
        let groups = ["g": TabGroup(id: "g", workspaceId: "w", name: "g", color: "#888888")]
        var entries = [TabGroupEntry(tabId: "x", groupId: nil), TabGroupEntry(tabId: "a", groupId: "g"),
                       TabGroupEntry(tabId: "b", groupId: "g")]
        let x = 180.0   // the label's span while x sits first
        for event in 0..<4 {
            let seg = TabStripSegments(entries: entries, groups: groups, activeTabId: "x",
                                       labelWidth: { _ in 60 }, available: 452)
            let from = entries.firstIndex { $0.tabId == "x" }!
            if case .reorder(let to) = seg.dropTarget(forDragCenterX: x, draggedIndex: from), to != from {
                entries = TabReorder.move(entries, from: from, to: to)
            }
            // Every event, not just the last: the old rule oscillated and
            // came back to the start after an even number of events.
            XCTAssertEqual(entries.map(\.tabId), ["x", "a", "b"], "event \(event): just before the group, stable")
        }
    }
}
