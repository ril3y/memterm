import XCTest
@testable import MemtermCore

/// FR-25/FR-27: a restored pane keeps what it was restored from (the
/// "was running" snapshot and a saved cwd that wasn't available) until the
/// user does something that replaces it. Restoring and then quitting without
/// touching the pane must not erase the offer or the folder.
final class RestoredCarryTests: XCTestCase {
    private let claude = SnapshotRow(exe: "claude", argv: ["claude"], adapter: "claude",
                                     adapterState: ["sessionId": "c680bbe1"])

    func testIdleShellKeepsRestoredOffer() {
        var carry = RestoredCarry(snapshot: claude)
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: nil), .journalCarried(claude))
        // Still carried on every later poll, so a second relaunch offers it again.
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: nil), .journalCarried(claude))
    }

    func testNonAgentCommandKeepsRestoredOffer() {
        var carry = RestoredCarry(snapshot: claude)
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: ""), .journalCarried(claude))
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: nil), .journalCarried(claude))
    }

    func testRunningAnAgentReplacesTheOffer() {
        var carry = RestoredCarry(snapshot: claude)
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
                                                        adapterState: [:]))
        XCTAssertEqual(carry.snapshotDecision(liveAdapter: nil), .clear)
    }

    func testFallbackCwdJournalsSavedFolderUntilUserMoves() {
        let saved = "/Volumes/External/projects/binextool/chargerconnect"
        var carry = RestoredCarry(savedCwd: saved, fallbackCwd: "/Volumes")
        XCTAssertEqual(carry.journalCwd(observed: "/Volumes"), saved)
        carry.observe(cwd: "/Volumes")
        XCTAssertEqual(carry.journalCwd(observed: "/Volumes"), saved)
        // The user cd's somewhere: that is the new memory.
        carry.observe(cwd: "/Users/me")
        XCTAssertEqual(carry.journalCwd(observed: "/Users/me"), "/Users/me")
        carry.observe(cwd: "/Volumes")
        XCTAssertEqual(carry.journalCwd(observed: "/Volumes"), "/Volumes")
    }

    func testFallbackThroughSymlinkStillMatchesKernelPath() {
        // The kernel reports /private/tmp for a shell started in /tmp.
        var carry = RestoredCarry(savedCwd: "/tmp/unmounted/project", fallbackCwd: "/tmp")
        carry.observe(cwd: "/private/tmp")
        XCTAssertEqual(carry.journalCwd(observed: "/private/tmp"), "/tmp/unmounted/project")
    }

    func testNoFallbackJournalsObservedCwd() {
        var carry = RestoredCarry()
        carry.observe(cwd: "/tmp")
        XCTAssertEqual(carry.journalCwd(observed: "/tmp"), "/tmp")
        XCTAssertNil(carry.journalCwd(observed: nil))
    }
}
