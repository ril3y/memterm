import XCTest
@testable import MemtermCore

/// FR-66 agent mailbox (spec 2026-11-29-agent-messaging-design.md, Codex
/// sign-off): enrollment generations, workspace scope on send and dequeue,
/// limits, dedupe, status, cancel, expiry, pause. memterm never writes into a
/// terminal for this feature; everything here is queue state.
final class AgentMailboxTests: XCTestCase {
    private var now = Date(timeIntervalSince1970: 1_000_000)
    private func mailbox() -> AgentMailbox { AgentMailbox(now: { [unowned self] in self.now }) }

    func testSendQueuesAndRecipientReadsOnce() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "alpha")
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "beta")
        guard case .queued(let id) = box.send(token: a, to: "B", body: "hi", requestId: nil) else {
            return XCTFail("not queued")
        }
        XCTAssertEqual(box.status(token: a, id: id), .queued)
        let read = box.inbox(token: b, peek: false)
        XCTAssertEqual(read?.map(\.body), ["hi"])
        XCTAssertEqual(read?.first?.senderLabel, "alpha")
        XCTAssertEqual(box.status(token: a, id: id), .read)
        XCTAssertEqual(box.inbox(token: b, peek: false)?.count, 0)
    }

    func testPeekDoesNotConsume() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        _ = box.send(token: a, to: "B", body: "x", requestId: nil)
        XCTAssertEqual(box.inbox(token: b, peek: true)?.count, 1)
        XCTAssertEqual(box.inbox(token: b, peek: false)?.count, 1)
    }

    func testUnknownTokenRefused() {
        let box = mailbox()
        _ = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        XCTAssertEqual(box.send(token: "nope", to: "B", body: "x", requestId: nil), .refused(.notEnrolled))
        XCTAssertNil(box.inbox(token: "nope", peek: false))
    }

    func testOtherWorkspaceIsOutOfScope() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w1", label: "a")
        _ = box.enroll(paneId: "B", workspaceId: "w2", label: "b")
        XCTAssertEqual(box.send(token: a, to: "B", body: "x", requestId: nil), .refused(.outOfScope))
        XCTAssertEqual(box.list(token: a)?.map(\.handle), ["A"])
    }

    func testReEnrollRevokesOldTokenAndCancelsItsQueue() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        guard case .queued(let toB) = box.send(token: a, to: "B", body: "for old B", requestId: nil) else {
            return XCTFail()
        }
        let b2 = box.enroll(paneId: "B", workspaceId: "w", label: "b")  // shell replaced
        XCTAssertNotEqual(b, b2)
        XCTAssertNil(box.inbox(token: b, peek: false))            // old token refused
        XCTAssertEqual(box.inbox(token: b2, peek: false)?.count, 0) // old generation's mail cancelled
        XCTAssertEqual(box.status(token: a, id: toB), .cancelled)
    }

    func testSenderRevokedBeforeDequeueDropsMessage() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        _ = box.send(token: a, to: "B", body: "x", requestId: nil)
        box.revoke(paneId: "A")
        XCTAssertEqual(box.inbox(token: b, peek: false)?.count, 0)
    }

    func testRecipientMovedWorkspaceIsUnenrolled() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        _ = box.send(token: a, to: "B", body: "x", requestId: nil)
        box.revoke(paneId: "B")   // a workspace move revokes; a new spawn re-enrolls
        XCTAssertNil(box.inbox(token: b, peek: false))
        XCTAssertEqual(box.send(token: a, to: "B", body: "y", requestId: nil), .refused(.noSuchRecipient))
    }

    func testCopiedTokenActsAsItsIssuingPane() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")
        _ = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        let copied = a  // e.g. inherited by a child process
        XCTAssertEqual(box.send(token: copied, to: "B", body: "x", requestId: nil).isQueued, true)
        box.revoke(paneId: "A")
        XCTAssertEqual(box.send(token: copied, to: "B", body: "x", requestId: nil), .refused(.notEnrolled))
    }

    func testBodyIsSanitizedAndCapped() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        XCTAssertEqual(box.send(token: a, to: "B", body: String(repeating: "x", count: 4097), requestId: nil),
                       .refused(.tooLarge))
        _ = box.send(token: a, to: "B", body: "ok\u{1b}[31m\tline\nnext\u{07}", requestId: nil)
        XCTAssertEqual(box.inbox(token: b, peek: false)?.first?.body, "ok[31m\tline\nnext")
    }

    func testPairRateLimit() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")
        _ = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        XCTAssertTrue(box.send(token: a, to: "B", body: "1", requestId: nil).isQueued)
        XCTAssertEqual(box.send(token: a, to: "B", body: "2", requestId: nil), .refused(.rateLimited))
        now += 5
        XCTAssertTrue(box.send(token: a, to: "B", body: "3", requestId: nil).isQueued)
    }

    func testUnreadCap() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")
        _ = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        for i in 0..<32 { now += 6; XCTAssertTrue(box.send(token: a, to: "B", body: "\(i)", requestId: nil).isQueued) }
        now += 6
        XCTAssertEqual(box.send(token: a, to: "B", body: "x", requestId: nil), .refused(.inboxFull))
    }

    func testDedupeReturnsOriginalBeforeQuotaAndRefusesConflictingReuse() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")
        _ = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        let first = box.send(token: a, to: "B", body: "x", requestId: "r1")
        // Within the pair interval: a retry is not charged and returns the original.
        XCTAssertEqual(box.send(token: a, to: "B", body: "x", requestId: "r1"), first)
        XCTAssertEqual(box.send(token: a, to: "B", body: "different", requestId: "r1"),
                       .refused(.requestIdReused))
    }

    func testExpiryAndCancel() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        guard case .queued(let id1) = box.send(token: a, to: "B", body: "old", requestId: nil) else { return XCTFail() }
        now += 6
        guard case .queued(let id2) = box.send(token: a, to: "B", body: "cancel me", requestId: nil) else { return XCTFail() }
        XCTAssertTrue(box.cancel(token: a, id: id2))
        XCTAssertFalse(box.cancel(token: b, id: id1))  // only the sender cancels
        now += 3601
        XCTAssertEqual(box.inbox(token: b, peek: false)?.count, 0)
        XCTAssertEqual(box.status(token: a, id: id1), .expired)
        XCTAssertEqual(box.status(token: a, id: id2), .cancelled)
    }

    func testPauseDropsEverything() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        _ = box.send(token: a, to: "B", body: "x", requestId: nil)
        box.pause()
        XCTAssertNil(box.inbox(token: b, peek: false))
        XCTAssertEqual(box.send(token: a, to: "B", body: "x", requestId: nil), .refused(.notEnrolled))
    }

    func testUnreadCountForBadges() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")
        _ = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        _ = box.send(token: a, to: "B", body: "x", requestId: nil)
        XCTAssertEqual(box.unreadCount(paneId: "B"), 1)
        XCTAssertEqual(box.unreadCount(paneId: "A"), 0)
    }

    func testTokensAreLongRandomAndDistinct() {
        let box = mailbox()
        let t1 = box.enroll(paneId: "A", workspaceId: "w", label: "a")
        let t2 = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        XCTAssertNotEqual(t1, t2)
        XCTAssertGreaterThanOrEqual(t1.count, 32)
    }
}

final class AgentMessagingConfigTests: XCTestCase {
    func testMessagingDefaultsOffAndRoundTrips() throws {
        XCTAssertFalse(Config().agentsMessaging)
        var c = Config()
        c.agentsMessaging = true
        let parsed = Config.parse(c.serialize())
        XCTAssertTrue(parsed.agentsMessaging)
    }
}
