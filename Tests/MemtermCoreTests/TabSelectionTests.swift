import XCTest
@testable import MemtermCore

/// FR-67: multi-select in the tab strip (⌘ toggles, ⇧ ranges over visible
/// tabs, Finder's right-click rule).
final class TabSelectionTests: XCTestCase {
    private let order = ["a", "b", "c", "d", "e"]

    func testPlainClickClears() {
        var s = TabSelection()
        _ = s.press("b", kind: .command, activeTabId: "a", visibleOrder: order)
        XCTAssertEqual(s.ids, ["a", "b"])
        let deferred = s.press("d", kind: .plain, activeTabId: "a", visibleOrder: order)
        XCTAssertFalse(deferred, "a tab outside the selection clears at once")
        XCTAssertEqual(s.ids, [])
    }

    func testCommandTogglesAndSeedsActive() {
        var s = TabSelection()
        _ = s.press("c", kind: .command, activeTabId: "a", visibleOrder: order)
        XCTAssertEqual(s.ids, ["a", "c"], "the first ⌘-click also takes the active tab")
        _ = s.press("b", kind: .command, activeTabId: "a", visibleOrder: order)
        XCTAssertEqual(s.ids, ["a", "b", "c"], "kept in strip order")
        _ = s.press("c", kind: .command, activeTabId: "a", visibleOrder: order)
        XCTAssertEqual(s.ids, ["a", "b"], "toggles off")
    }

    func testShiftRangeUsesVisibleOrderOnly() {
        var s = TabSelection()
        let visible = ["a", "b", "e"]   // c, d are hidden in a collapsed group
        _ = s.press("e", kind: .shift, activeTabId: "a", visibleOrder: visible)
        XCTAssertEqual(s.ids, ["a", "b", "e"])
        _ = s.press("a", kind: .shift, activeTabId: "e", visibleOrder: visible)
        XCTAssertEqual(s.ids, ["a", "b", "e"], "either direction")
    }

    func testPlainPressInsideMultiDefersClear() {
        var s = TabSelection()
        _ = s.press("c", kind: .command, activeTabId: "a", visibleOrder: order)
        let deferred = s.press("c", kind: .plain, activeTabId: "a", visibleOrder: order)
        XCTAssertTrue(deferred, "the press may start a drag of the whole selection")
        XCTAssertEqual(s.ids, ["a", "c"], "not cleared yet")
        s.mouseUpWithoutDrag("c")
        XCTAssertEqual(s.ids, [], "a click with no drag clears it")
    }

    func testContextTargetsFollowFinderRule() {
        var s = TabSelection()
        _ = s.press("c", kind: .command, activeTabId: "a", visibleOrder: order)
        XCTAssertEqual(s.targets(forContextClickOn: "c"), ["a", "c"])
        XCTAssertEqual(s.targets(forContextClickOn: "d"), ["d"])
        XCTAssertEqual(TabSelection().targets(forContextClickOn: "b"), ["b"])
    }

    func testRefreshDropsClosedAndHidden() {
        var s = TabSelection()
        _ = s.press("e", kind: .shift, activeTabId: "a", visibleOrder: order)
        s.refresh(visibleOrder: ["a", "e"])
        XCTAssertEqual(s.ids, ["a", "e"])
        s.clear()
        XCTAssertEqual(s.ids, [])
    }

    func testRefreshFollowsAReorderAndDropsAClosedTabTogether() {
        var s = TabSelection()
        _ = s.press("c", kind: .command, activeTabId: "a", visibleOrder: ["a", "b", "c"])
        XCTAssertEqual(s.ids, ["a", "c"])
        // Add d, then reverse the strip and close d in the same refresh.
        _ = s.press("d", kind: .command, activeTabId: "a", visibleOrder: ["a", "b", "c", "d"])
        XCTAssertEqual(s.ids, ["a", "c", "d"])
        s.refresh(visibleOrder: ["c", "b", "a"])  // d closed, order reversed
        XCTAssertEqual(s.ids, ["c", "a"], "strip order, closed tab gone")
        XCTAssertEqual(s.targets(forContextClickOn: "a"), ["c", "a"])
    }
}
