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
        // Gap between every pair of segments; the label has its own width.
        XCTAssertEqual(seg.xOrigin(of: 1), seg.tabWidth + TabStripLayout.tabGap, accuracy: 1e-9)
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
        XCTAssertEqual(seg.hitTest(x: 1), 0, "label")
        XCTAssertEqual(seg.hitTest(x: seg.xOrigin(of: 1) + 1), 1, "tab a")
        XCTAssertNil(seg.hitTest(x: seg.xOrigin(of: 1) - TabStripLayout.tabGap / 2), "gap")
        XCTAssertNil(seg.hitTest(x: -1))
        XCTAssertNil(seg.hitTest(x: seg.contentWidth + 10), "trailing space")
    }

    func testDropIndexMapsBackToEntriesSkippingHiddenTabs() {
        let entries = e("a:g1", "b:g1", "c", "d")
        let seg = layout(entries, group("g1", collapsed: true), active: "d")
        XCTAssertEqual(seg.segments, [.label(groupId: "g1"), .tab(tabId: "c"), .tab(tabId: "d")])
        XCTAssertEqual(seg.dropEntryIndex(forDragCenterX: 5), 2, "over a collapsed label: just after its last member")
        XCTAssertEqual(seg.dropEntryIndex(forDragCenterX: seg.xOrigin(of: 2) + 5), 3, "over tab d")
        XCTAssertEqual(seg.dropEntryIndex(forDragCenterX: -50), 0, "clamped")
        let open = layout(entries, group("g1"), active: "d")
        XCTAssertEqual(open.dropEntryIndex(forDragCenterX: 5), 0, "over an expanded label: its first member")
    }

    func testCollapsedBadgeIsStrongest() {
        XCTAssertEqual(TabStripSegments.collapsedBadge([.working, .blocked, .done]), .blocked)
        XCTAssertEqual(TabStripSegments.collapsedBadge([]), AgentBadge.none)
    }
}
