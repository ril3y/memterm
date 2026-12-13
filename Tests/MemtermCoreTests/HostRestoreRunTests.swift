import XCTest
@testable import MemtermCore

/// One Restore Sessions run against a fake host (Codex review 2026-12-13).
final class HostRestoreRunTests: XCTestCase {

    private func listing(gone ids: [String], version: Int = 3, inventory: Bool = true) -> HostHolder.Listing? {
        let gone = ids.map {
            #"{"id":"\#($0)","kind":"codex","resume":"codex resume 11111111-2222-3333-4444-555555555555","cwd":"/h/\#($0)","at":1}"#
        }.joined(separator: ",")
        return HostHolder.parseListing(Data(#"{"ok":true,"v":\#(version),"sessions":[],"gone":[\#(gone)],"inventory":\#(inventory)}"#.utf8))
    }

    /// Cancelled while the list call was outstanding (a held response that
    /// then lists a missing agent): zero revives are sent.
    func testACancelDuringTheListSendsNothing() {
        let cancellation = RestoreCancellation()
        var revives: [String] = []
        let report = HostRestoreRun.perform(
            skipping: [], cancellation: cancellation, stillCurrent: { true },
            list: {
                cancellation.cancel()  // arrives while the list is outstanding
                return self.listing(gone: ["a"])
            },
            revive: { revives.append($0); return .started },
            settle: {})
        XCTAssertEqual(revives, [])
        XCTAssertEqual(report.cancelled, ["codex in a"])
        XCTAssertFalse(report.sentAny)
        XCTAssertTrue(report.finished)
    }

    /// Cancelled between A and B: A was sent, B is not.
    func testACancelBetweenSendsSkipsTheRest() {
        let cancellation = RestoreCancellation()
        var revives: [String] = []
        let report = HostRestoreRun.perform(
            skipping: [], cancellation: cancellation, stillCurrent: { true },
            list: { self.listing(gone: ["a", "b"]) },
            revive: { id in
                revives.append(id)
                cancellation.cancel()
                return .shell
            },
            settle: {})
        XCTAssertEqual(revives, ["a"])
        XCTAssertEqual(report.cancelled, ["codex in b"])
        XCTAssertTrue(report.sentAny)
    }

    /// The connection changed between A and B: B is not tried.
    func testAConnectionChangeStopsTheRest() {
        var current = true
        var revives: [String] = []
        let report = HostRestoreRun.perform(
            skipping: [], cancellation: RestoreCancellation(), stillCurrent: { current },
            list: { self.listing(gone: ["a", "b"]) },
            revive: { id in
                revives.append(id)
                current = false
                return .shell
            },
            settle: {})
        XCTAssertEqual(revives, ["a"])
        XCTAssertEqual(report.notTried, ["codex in b"])
    }

    /// A healthy answer with nothing to do finishes the request.
    func testNothingToDoIsFinished() {
        var revives = 0
        let report = HostRestoreRun.perform(
            skipping: ["a"], cancellation: RestoreCancellation(), stillCurrent: { true },
            list: { self.listing(gone: ["a"]) },
            revive: { _ in revives += 1; return .started }, settle: {})
        XCTAssertEqual(revives, 0, "a closed session is skipped")
        XCTAssertTrue(report.finished)
        XCTAssertFalse(report.sentAny)
    }

    func testNoAnswerIsNotFinished() {
        let report = HostRestoreRun.perform(
            skipping: [], cancellation: RestoreCancellation(), stillCurrent: { true },
            list: { nil }, revive: { _ in .started }, settle: {})
        XCTAssertFalse(report.finished)
    }

    func testOlderAndUnreadableKeepersStartNothing() {
        var revives = 0
        let older = HostRestoreRun.perform(
            skipping: [], cancellation: RestoreCancellation(), stillCurrent: { true },
            list: { self.listing(gone: ["a"], version: 2) }, revive: { _ in revives += 1; return .started }, settle: {})
        XCTAssertTrue(older.olderKeeper && older.finished)
        let unreadable = HostRestoreRun.perform(
            skipping: [], cancellation: RestoreCancellation(), stillCurrent: { true },
            list: { self.listing(gone: [], inventory: false) }, revive: { _ in revives += 1; return .started }, settle: {})
        XCTAssertTrue(unreadable.inventoryUnreadable && unreadable.finished)
        XCTAssertEqual(revives, 0)
    }

    /// A revive whose reply is lost is unconfirmed; the request still counts
    /// as sent, so it is never replayed.
    func testALostReplyIsUnconfirmedAndSent() {
        let report = HostRestoreRun.perform(
            skipping: [], cancellation: RestoreCancellation(), stillCurrent: { true },
            list: { self.listing(gone: ["a"]) }, revive: { _ in nil }, settle: {})
        XCTAssertEqual(report.unconfirmed, ["codex in a"])
        XCTAssertTrue(report.sentAny)
    }
}
