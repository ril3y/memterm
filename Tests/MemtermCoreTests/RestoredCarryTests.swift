import XCTest
@testable import MemtermCore

/// FR-25/FR-27: a restored pane keeps what it was restored from (the
/// "was running" snapshot and a saved cwd that wasn't available) until the
/// user does something that replaces it. Restoring and then quitting without
/// touching the pane must not erase the offer or the folder.
final class RestoredCarryTests: XCTestCase {
    private let claude = SnapshotRow(exe: "claude", argv: ["claude"], adapter: "claude",
                                     adapterState: ["sessionId": "c680bbe1-0d06-412b-8adb-2525964d8075"])
    private let claudeNoId = SnapshotRow(exe: "claude", argv: ["claude"], adapter: "claude",
                                         adapterState: [:])
    private let watcher = SnapshotRow(exe: "tail", argv: ["tail", "-f", "build.log"],
                                      adapter: "watcher", adapterState: [:])
    private let ssh = SnapshotRow(exe: "ssh", argv: ["ssh", "host"], adapter: "ssh",
                                  adapterState: [:])

    func testIdleShellKeepsRestoredOffer() {
        var carry = RestoredCarry(snapshot: claude, startedCwd: "/tmp")
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: nil), .journalCarried(claude))
        // Still carried on every later poll, so a second relaunch offers it again.
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: nil), .journalCarried(claude))
    }

    func testNonAgentCommandKeepsRestoredOffer() {
        var carry = RestoredCarry(snapshot: claude, startedCwd: "/tmp")
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: ""), .journalCarried(claude))
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: nil), .journalCarried(claude))
    }

    func testRunningAnAgentReplacesTheOffer() {
        var carry = RestoredCarry(snapshot: claude, startedCwd: "/tmp")
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: "claude"), .journalLive)
        // Once replaced, the pane behaves like any other: exit clears.
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: nil), .clear)
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: ""), .journalLive)
    }

    func testNoCarryBehavesAsBefore() {
        var carry = RestoredCarry()
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: nil), .clear)
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: ""), .journalLive)
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: "codex"), .journalLive)
    }

    func testEmptyAdapterSnapshotIsNotCarried() {
        var carry = RestoredCarry(snapshot: SnapshotRow(exe: "vim", argv: ["vim"], adapter: "",
                                                        adapterState: [:]),
                                  startedCwd: "/tmp")
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: nil), .clear)
    }

    // Codex review: a cwd-dependent offer must not migrate to another folder
    // (restore `tail -f build.log` in A, cd B, relaunch → B/build.log).
    func testCwdDependentOfferDropsWhenUserLeavesTheFolder() {
        var carry = RestoredCarry(snapshot: watcher, startedCwd: "/tmp")
        carry.observe(cwd: "/tmp")
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: nil), .journalCarried(watcher))
        carry.observe(cwd: "/usr")
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: nil), .clear)
        // Coming back does not resurrect it.
        carry.observe(cwd: "/tmp")
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: nil), .clear)
    }

    func testClaudeContinueWithoutIdIsCwdDependent() {
        var carry = RestoredCarry(snapshot: claudeNoId, startedCwd: "/tmp")
        carry.observe(cwd: "/usr")
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: nil), .clear)
    }

    func testCwdIndependentOffersSurviveACd() {
        for snap in [claude, ssh] {
            var carry = RestoredCarry(snapshot: snap, startedCwd: "/tmp")
            carry.observe(cwd: "/usr")
            XCTAssertEqual(carry.snapshotDecision(liveAdapter: nil), .journalCarried(snap),
                           snap.adapter)
        }
    }

    func testCwdDependentOfferDropsWhenLeavingAFallbackFolder() {
        var carry = RestoredCarry(snapshot: watcher, startedCwd: "/tmp",
                                  savedCwd: "/tmp/unmounted/project")
        carry.observe(cwd: "/usr")
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: nil), .clear)
    }

    func testFallbackCwdJournalsSavedFolderUntilUserMoves() {
        let saved = "/Volumes/External/projects/binextool/chargerconnect-missing"
        var carry = RestoredCarry(startedCwd: "/tmp", savedCwd: saved)
        XCTAssertEqual(carry.journalCwd(observed: "/tmp"), saved)
        carry.observe(cwd: "/tmp")
        XCTAssertEqual(carry.journalCwd(observed: "/tmp"), saved)
        // The user cd's somewhere: that is the new memory.
        carry.observe(cwd: "/usr")
        XCTAssertEqual(carry.journalCwd(observed: "/usr"), "/usr")
        carry.observe(cwd: "/tmp")
        XCTAssertEqual(carry.journalCwd(observed: "/tmp"), "/tmp")
    }

    func testFallbackThroughSymlinkStillMatchesKernelPath() {
        // The kernel reports /private/tmp for a shell started in /tmp.
        var carry = RestoredCarry(snapshot: watcher, startedCwd: "/tmp",
                                  savedCwd: "/tmp/unmounted/project")
        carry.observe(cwd: "/private/tmp")
        XCTAssertEqual(carry.journalCwd(observed: "/private/tmp"), "/tmp/unmounted/project")
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: nil), .journalCarried(watcher))
    }

    func testNoFallbackJournalsObservedCwd() {
        var carry = RestoredCarry()
        carry.observe(cwd: "/tmp")
        XCTAssertEqual(carry.journalCwd(observed: "/tmp"), "/tmp")
        XCTAssertNil(carry.journalCwd(observed: nil))
    }

    func testCwdIndependenceComesFromTheAdapters() {
        XCTAssertTrue(Adapters.offerIsCwdIndependent(claude))
        XCTAssertTrue(Adapters.offerIsCwdIndependent(ssh))
        XCTAssertFalse(Adapters.offerIsCwdIndependent(claudeNoId))
        XCTAssertFalse(Adapters.offerIsCwdIndependent(watcher))
        XCTAssertFalse(Adapters.offerIsCwdIndependent(
            SnapshotRow(exe: "codex", argv: ["codex"], adapter: "codex",
                        adapterState: ["sessionId": "019a0000-0000-7000-8000-000000000000"])))
    }
}
