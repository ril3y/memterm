import XCTest
@testable import MemtermCore

/// A Hosts tab waiting for another tab's login says which tab that is, and a
/// login no tab owns any more (a phantom) can be ended from the waiting tab.
final class HostLoginWaitTests: XCTestCase {
    private let ours: [Int32: String] = [500: "PANE-A"]
    private func owner(_ pid: Int32) -> String? { ours[pid] }

    func testALoginRunByOneOfOurTabsNamesThatTab() {
        let lock = HostLoginWait.LockState(supervisorAlive: true, supervisorParent: 500, childAlive: true)
        XCTAssertEqual(HostLoginWait.classify(lock, paneOwning: owner), .tab(paneId: "PANE-A"))
    }

    func testALoginWhoseSupervisorOrTabIsGoneIsAPhantom() {
        // The supervisor died and its ssh lives on (no tab can answer it).
        XCTAssertEqual(HostLoginWait.classify(.init(supervisorAlive: false, supervisorParent: nil, childAlive: true),
                                              paneOwning: owner), .orphan)
        // The supervisor lives but its tab's shell is gone (reparented to launchd).
        XCTAssertEqual(HostLoginWait.classify(.init(supervisorAlive: true, supervisorParent: 1, childAlive: true),
                                              paneOwning: owner), .orphan)
        XCTAssertEqual(HostLoginWait.classify(.init(supervisorAlive: true, supervisorParent: nil, childAlive: true),
                                              paneOwning: owner), .orphan)
    }

    func testALoginRunByAnotherProcessIsAnotherCopyNeverAPhantom() {
        XCTAssertEqual(HostLoginWait.classify(.init(supervisorAlive: true, supervisorParent: 777, childAlive: true),
                                              paneOwning: owner), .otherCopy)
    }

    func testNoRecordOrNothingLeftRunningIsUnknown() {
        XCTAssertEqual(HostLoginWait.classify(nil, paneOwning: owner), .unknown)
        XCTAssertEqual(HostLoginWait.classify(.init(supervisorAlive: false, supervisorParent: nil, childAlive: false),
                                              paneOwning: owner), .unknown)
    }

    func testEachHolderSaysWhatEnterDoes() {
        XCTAssertEqual(HostLoginWait.describe(.tab(paneId: "PANE-A"), tabName: "zsh", workspaceName: "Zeus"),
                       "in the tab \u{201C}zsh\u{201D} (Zeus). Press Enter to go there.")
        XCTAssertEqual(HostLoginWait.describe(.orphan, tabName: nil, workspaceName: nil),
                       "that no tab owns any more (it may be stuck). Press Enter to end it and log in here.")
        XCTAssertEqual(HostLoginWait.describe(.otherCopy, tabName: nil, workspaceName: nil),
                       "in another copy of memterm. Finish or close it there.")
        XCTAssertEqual(HostLoginWait.describe(.unknown, tabName: nil, workspaceName: nil), "in another tab...")
    }

    /// The text is printed into a terminal: no control characters (C0, DEL,
    /// C1), no line breaks, and a bounded length, whatever a tab is named.
    func testNamesAreCleanedBeforeTheyReachATerminal() {
        let text = HostLoginWait.describe(.tab(paneId: "P"), tabName: "a\u{1b}[31mb\nc\u{9b}d\u{7f}", workspaceName: "W\r")
        XCTAssertEqual(text, "in the tab \u{201C}a[31mbcd\u{201D} (W). Press Enter to go there.")
        let long = HostLoginWait.describe(.tab(paneId: "P"), tabName: String(repeating: "x", count: 500), workspaceName: "W")
        XCTAssertLessThanOrEqual(long.count, 200)
        XCTAssertTrue(long.contains("\u{2026}"), long)
    }
}
