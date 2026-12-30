import XCTest
@testable import MemtermCore

/// Founder 2026-12-30: the mouse's back/forward buttons (and ⌘[ / ⌘]) go to
/// the tabs selected before, like a browser's history, across workspaces.
final class TabHistoryTests: XCTestCase {
    func testBackAndForwardRetraceTheSelections() {
        var history = TabHistory()
        for id in ["a", "b", "c"] { history.visit(id) }
        XCTAssertEqual(history.back { _ in true }, "b")
        XCTAssertEqual(history.back { _ in true }, "a")
        XCTAssertNil(history.back { _ in true }, "nothing before the first")
        XCTAssertEqual(history.forward { _ in true }, "b")
        XCTAssertEqual(history.forward { _ in true }, "c")
        XCTAssertNil(history.forward { _ in true }, "nothing after the newest")
    }

    func testANewSelectionAfterGoingBackDropsTheForwardOnes() {
        var history = TabHistory()
        for id in ["a", "b", "c"] { history.visit(id) }
        _ = history.back { _ in true }
        history.visit("d")
        XCTAssertNil(history.forward { _ in true })
        XCTAssertEqual(history.back { _ in true }, "b")
    }

    func testReselectingTheCurrentTabAddsNothing() {
        var history = TabHistory()
        for id in ["a", "b", "b", "b"] { history.visit(id) }
        XCTAssertEqual(history.back { _ in true }, "a")
        XCTAssertNil(history.back { _ in true })
    }

    func testClosedTabsAreSkippedAndMergeTheirNeighbours() {
        var history = TabHistory()
        for id in ["a", "b", "a", "c"] { history.visit(id) }
        let live: (String) -> Bool = { $0 != "x" }
        history.forget("b")
        // a, a, c collapses to a, c: back from c goes straight to a, once.
        XCTAssertEqual(history.back(isLive: live), "a")
        XCTAssertNil(history.back(isLive: live))
        // A tab that is gone but not yet forgotten is stepped over.
        var other = TabHistory()
        for id in ["a", "x", "c"] { other.visit(id) }
        XCTAssertEqual(other.back(isLive: live), "a")
        XCTAssertNil(other.back { $0 == "zzz" }, "no live entry: stays put")
        XCTAssertEqual(other.forward(isLive: live), "c", "and still knows where it was")
    }

    func testTheHistoryIsBounded() {
        var history = TabHistory(limit: 3)
        for id in ["a", "b", "c", "d", "e"] { history.visit(id) }
        XCTAssertEqual(history.back { _ in true }, "d")
        XCTAssertEqual(history.back { _ in true }, "c")
        XCTAssertNil(history.back { _ in true }, "the oldest were dropped")
    }
}
