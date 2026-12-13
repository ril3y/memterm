import XCTest
@testable import MemtermCore

/// Restore Sessions request lifecycle (Codex review 2026-12-13).
final class HostRestoreQueueTests: XCTestCase {

    /// The host answered "nothing to restore": the request is finished and
    /// reported; a session that goes missing later is not restored by a
    /// plain poll (nothing to take).
    func testAnEmptyAnswerFinishesTheRequest() {
        var queue = HostRestoreQueue()
        queue.request("zeus")
        let taken = queue.take("zeus")
        XCTAssertNotNil(taken)
        XCTAssertTrue(queue.complete("zeus", taken!, outcome: .finished(sentAny: false), attemptStillCurrent: true), "reported")
        XCTAssertFalse(queue.isQueued("zeus"))
        XCTAssertNil(queue.take("zeus"), "a later poll has no request to act on")
    }

    /// Nothing was asked of the host: the request waits for the next try.
    func testAnUnansweredRequestIsRetried() {
        var queue = HostRestoreQueue()
        queue.request("zeus")
        let taken = queue.take("zeus")!
        XCTAssertFalse(queue.complete("zeus", taken, outcome: .notAsked, attemptStillCurrent: true))
        XCTAssertEqual(queue.take("zeus")?.id, taken.id)
    }

    /// Cancelled while its list call was outstanding: never re-queued.
    func testACancelDuringTheListIsFinal() {
        var queue = HostRestoreQueue()
        queue.request("zeus")
        let taken = queue.take("zeus")!
        queue.cancel("zeus")
        XCTAssertFalse(queue.complete("zeus", taken, outcome: .notAsked, attemptStillCurrent: true))
        XCTAssertNil(queue.take("zeus"))
        XCTAssertTrue(taken.cancellation.isCancelled, "the run sees the cancel before its next send")
        // ...and a late answer for it is not reported either, unless it had
        // already sent something.
        queue.request("zeus")
        let second = queue.take("zeus")!
        queue.cancel("zeus")
        XCTAssertFalse(queue.complete("zeus", second, outcome: .finished(sentAny: false), attemptStillCurrent: true))
        queue.request("zeus")
        let third = queue.take("zeus")!
        queue.cancel("zeus")
        XCTAssertTrue(queue.complete("zeus", third, outcome: .finished(sentAny: true), attemptStillCurrent: true),
                      "what was already sent is reported")
    }

    /// An attempt on a connection that has since changed is not re-queued.
    func testAStaleAttemptIsNotRequeued() {
        var queue = HostRestoreQueue()
        queue.request("zeus")
        let taken = queue.take("zeus")!
        XCTAssertFalse(queue.complete("zeus", taken, outcome: .notAsked, attemptStillCurrent: false))
        XCTAssertNil(queue.take("zeus"))
    }

    /// An older run finishing never touches a newer request.
    func testAnOlderRunLeavesANewerRequestAlone() {
        var queue = HostRestoreQueue()
        queue.request("zeus")
        let old = queue.take("zeus")!
        queue.request("zeus")
        XCTAssertFalse(queue.complete("zeus", old, outcome: .notAsked, attemptStillCurrent: true))
        let newer = queue.take("zeus")
        XCTAssertNotNil(newer)
        XCTAssertNotEqual(newer?.id, old.id, "the newer request stands, not the old one")
        XCTAssertTrue(queue.complete("zeus", old, outcome: .finished(sentAny: false), attemptStillCurrent: true),
                      "the old run's own answer is still reported")
        XCTAssertTrue(queue.complete("zeus", newer!, outcome: .finished(sentAny: false), attemptStillCurrent: true))
    }

    func testAnExpiredRequestIsDropped() {
        var queue = HostRestoreQueue()
        let then = Date(timeIntervalSince1970: 1_000)
        queue.request("zeus", now: then)
        XCTAssertNil(queue.take("zeus", now: then.addingTimeInterval(301)))
        XCTAssertFalse(queue.isQueued("zeus"))
    }

    func testHostsAreIndependent() {
        var queue = HostRestoreQueue()
        queue.request("zeus")
        queue.request("g2")
        let zeus = queue.take("zeus")!
        queue.cancel("zeus")
        XCTAssertFalse(queue.complete("zeus", zeus, outcome: .finished(sentAny: false), attemptStillCurrent: true))
        XCTAssertNotNil(queue.take("g2"))
    }
}
