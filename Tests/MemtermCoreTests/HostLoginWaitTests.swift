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
    }

    /// Codex review 2026-12-27 §5: no parent (the sysctl lookup failed, or
    /// the supervisor exited between the checks) is not evidence that no
    /// tab owns the login, so Enter never offers to end it.
    func testAnUnknownParentIsUnknownNeverAPhantom() {
        XCTAssertEqual(HostLoginWait.classify(.init(supervisorAlive: true, supervisorParent: nil, childAlive: true),
                                              paneOwning: owner), .unknown)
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

    // MARK: - Ending a phantom acts on the record it was classified from
    // (Codex review 2026-12-27 §5)

    private final class Signals { var sent: [String] = [] }

    private let phantomA = HostLoginWait.LockRecord(supervisor: .init(pid: 100, start: 1000),
                                                    child: .init(pid: 101, start: 1001))
    private let replacementB = HostLoginWait.LockRecord(supervisor: .init(pid: 200, start: 2000),
                                                        child: .init(pid: 201, start: 2001))

    /// A system where every process the record names is ours and running,
    /// the supervisor is gone (A's phantom), and `records` are what the lock
    /// file says on each successive read (the last one repeats).
    private func system(records: [HostLoginWait.LockRecord?], live: Set<Int32> = [101, 201],
                        stillLiveAfterPause: Set<Int32> = [],
                        signals: Signals) -> HostLoginWait.OrphanEndSystem {
        var reads = records
        var paused = false
        return HostLoginWait.OrphanEndSystem(
            readRecord: { reads.count > 1 ? reads.removeFirst() : reads.first ?? nil },
            lockState: { record in
                .init(supervisorAlive: live.contains(record.supervisor.pid), supervisorParent: nil,
                      childAlive: record.child.map { live.contains($0.pid) } ?? false)
            },
            isLive: { identity in paused ? stillLiveAfterPause.contains(identity.pid) : live.contains(identity.pid) },
            isLoginChild: { _ in true },
            isLoginSupervisor: { _ in true },
            signal: { pid, sig in signals.sent.append("\(sig == SIGKILL ? "KILL" : sig == SIGTERM ? "TERM" : "\(sig)") \(pid)") },
            pause: { _ in paused = true })
    }

    func testEndingAPhantomSignalsOnlyTheProcessesItObserved() {
        let signals = Signals()
        HostLoginWait.endOrphan(observed: phantomA, system(records: [phantomA], signals: signals))
        XCTAssertEqual(signals.sent, ["TERM 101"])
    }

    func testAPhantomStillThereAfterTheGraceIsKilledByTheSameIdentity() {
        let signals = Signals()
        HostLoginWait.endOrphan(observed: phantomA,
                                system(records: [phantomA], stillLiveAfterPause: [101], signals: signals))
        XCTAssertEqual(signals.sent, ["TERM 101", "KILL 101"])
    }

    /// A exits and a replacement login B starts before the request is acted
    /// on: B's processes are ours, live and for this host, yet never signalled.
    func testAReplacementLoginIsNeverSignalled() {
        let signals = Signals()
        HostLoginWait.endOrphan(observed: phantomA, system(records: [replacementB], signals: signals))
        XCTAssertEqual(signals.sent, [])
    }

    /// The record still says A when re-checked, then B by the time of the
    /// signal: nothing is sent.
    func testARecordReplacedJustBeforeTheSignalAbortsIt() {
        let signals = Signals()
        HostLoginWait.endOrphan(observed: phantomA,
                                system(records: [phantomA, replacementB], signals: signals))
        XCTAssertEqual(signals.sent, [])
    }

    /// The pid the record names is now another process (a different start
    /// time: isLive false), or the record vanished: nothing is sent.
    func testAReusedPidOrAMissingRecordIsNeverSignalled() {
        let signals = Signals()
        HostLoginWait.endOrphan(observed: phantomA, system(records: [phantomA], live: [], signals: signals))
        HostLoginWait.endOrphan(observed: phantomA, system(records: [nil], signals: signals))
        XCTAssertEqual(signals.sent, [])
    }

    /// The observed record no longer classifies as a phantom (its supervisor
    /// is alive under some other process): never ended from here.
    func testARecordThatIsNoLongerAPhantomIsLeftAlone() {
        let signals = Signals()
        var sys = system(records: [phantomA], live: [100, 101], signals: signals)
        sys.lockState = { _ in .init(supervisorAlive: true, supervisorParent: 777, childAlive: true) }
        HostLoginWait.endOrphan(observed: phantomA, sys)
        XCTAssertEqual(signals.sent, [])
    }
}
