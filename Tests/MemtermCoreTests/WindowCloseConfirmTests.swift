import XCTest
@testable import MemtermCore

/// Founder bug 2026-11-30: one red-button click closed (archived) all 13 tabs
/// of a window with no confirm. A user close of a window with tabs asks first
/// under confirm_close_tab, like closing a tab does.
final class WindowCloseConfirmTests: XCTestCase {
    func testAUserCloseOfAWindowWithTabsAsks() {
        XCTAssertTrue(WindowCloseConfirm.shouldAsk(tabCount: 13, confirmCloseTab: true, terminating: false, switching: false))
        XCTAssertTrue(WindowCloseConfirm.shouldAsk(tabCount: 1, confirmCloseTab: true, terminating: false, switching: false))
    }

    func testNoAskWhenTurnedOffQuittingSwitchingOrEmpty() {
        XCTAssertFalse(WindowCloseConfirm.shouldAsk(tabCount: 13, confirmCloseTab: false, terminating: false, switching: false))
        XCTAssertFalse(WindowCloseConfirm.shouldAsk(tabCount: 13, confirmCloseTab: true, terminating: true, switching: false))
        XCTAssertFalse(WindowCloseConfirm.shouldAsk(tabCount: 13, confirmCloseTab: true, terminating: false, switching: true))
        XCTAssertFalse(WindowCloseConfirm.shouldAsk(tabCount: 0, confirmCloseTab: true, terminating: false, switching: false))
    }

    func testTheMessageNamesHowManyTabs() {
        XCTAssertEqual(WindowCloseConfirm.message(tabCount: 13), "Close this window and its 13 tabs?")
        XCTAssertEqual(WindowCloseConfirm.message(tabCount: 1), "Close this window and its tab?")
    }

    /// Codex hold 2026-11-30: the sheet approves the tabs it named; a
    /// workspace swap (or any tab change) under the sheet voids it.
    func testApprovalCoversOnlyTheTabsItNamed() {
        let shown = WindowCloseConfirm.Approval(workspaceId: "A", tabIds: ["t1", "t2"])
        XCTAssertTrue(shown.stillCovers(workspaceId: "A", tabIds: ["t1", "t2"]))
        XCTAssertFalse(shown.stillCovers(workspaceId: "B", tabIds: ["t1", "t2"]), "workspace swapped")
        XCTAssertFalse(shown.stillCovers(workspaceId: "A", tabIds: ["t3", "t4"]), "same count, different tabs")
        XCTAssertFalse(shown.stillCovers(workspaceId: "A", tabIds: ["t1", "t2", "t5"]), "a tab arrived")
        XCTAssertTrue(shown.stillCovers(workspaceId: "A", tabIds: ["t2", "t1"]), "reordering is the same set")
    }
}

