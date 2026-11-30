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
}
