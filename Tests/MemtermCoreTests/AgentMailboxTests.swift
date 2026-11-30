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
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "alpha")!
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "beta")!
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
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")!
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
        let a = box.enroll(paneId: "A", workspaceId: "w1", label: "a")!
        _ = box.enroll(paneId: "B", workspaceId: "w2", label: "b")
        XCTAssertEqual(box.send(token: a, to: "B", body: "x", requestId: nil), .refused(.outOfScope))
        XCTAssertEqual(box.list(token: a)?.map(\.handle), ["A"])
    }

    func testReEnrollRevokesOldTokenAndCancelsItsQueue() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")!
        guard case .queued(let toB) = box.send(token: a, to: "B", body: "for old B", requestId: nil) else {
            return XCTFail()
        }
        let b2 = box.enroll(paneId: "B", workspaceId: "w", label: "b")!  // shell replaced
        XCTAssertNotEqual(b, b2)
        XCTAssertNil(box.inbox(token: b, peek: false))            // old token refused
        XCTAssertEqual(box.inbox(token: b2, peek: false)?.count, 0) // old generation's mail cancelled
        XCTAssertEqual(box.status(token: a, id: toB), .cancelled)
    }

    func testSenderRevokedBeforeDequeueDropsMessage() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")!
        _ = box.send(token: a, to: "B", body: "x", requestId: nil)
        box.revoke(paneId: "A")
        XCTAssertEqual(box.inbox(token: b, peek: false)?.count, 0)
    }

    func testRecipientMovedWorkspaceIsUnenrolled() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")!
        _ = box.send(token: a, to: "B", body: "x", requestId: nil)
        box.revoke(paneId: "B")   // a workspace move revokes; a new spawn re-enrolls
        XCTAssertNil(box.inbox(token: b, peek: false))
        XCTAssertEqual(box.send(token: a, to: "B", body: "y", requestId: nil), .refused(.noSuchRecipient))
    }

    func testCopiedTokenActsAsItsIssuingPane() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        _ = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        let copied = a  // e.g. inherited by a child process
        XCTAssertEqual(box.send(token: copied, to: "B", body: "x", requestId: nil).isQueued, true)
        box.revoke(paneId: "A")
        XCTAssertEqual(box.send(token: copied, to: "B", body: "x", requestId: nil), .refused(.notEnrolled))
    }

    func testBodyIsSanitizedAndCapped() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")!
        XCTAssertEqual(box.send(token: a, to: "B", body: String(repeating: "x", count: 4097), requestId: nil),
                       .refused(.tooLarge))
        _ = box.send(token: a, to: "B", body: "ok\u{1b}[31m\tline\nnext\u{07}", requestId: nil)
        XCTAssertEqual(box.inbox(token: b, peek: false)?.first?.body, "ok[31m\tline\nnext")
    }

    func testPairRateLimit() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        _ = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        XCTAssertTrue(box.send(token: a, to: "B", body: "1", requestId: nil).isQueued)
        XCTAssertEqual(box.send(token: a, to: "B", body: "2", requestId: nil), .refused(.rateLimited))
        now += 5
        XCTAssertTrue(box.send(token: a, to: "B", body: "3", requestId: nil).isQueued)
    }

    func testUnreadCap() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        _ = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        for i in 0..<32 { now += 6; XCTAssertTrue(box.send(token: a, to: "B", body: "\(i)", requestId: nil).isQueued) }
        now += 6
        XCTAssertEqual(box.send(token: a, to: "B", body: "x", requestId: nil), .refused(.inboxFull))
    }

    func testDedupeReturnsOriginalBeforeQuotaAndRefusesConflictingReuse() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        _ = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        let first = box.send(token: a, to: "B", body: "x", requestId: "r1")
        // Within the pair interval: a retry is not charged and returns the original.
        XCTAssertEqual(box.send(token: a, to: "B", body: "x", requestId: "r1"), first)
        XCTAssertEqual(box.send(token: a, to: "B", body: "different", requestId: "r1"),
                       .refused(.requestIdReused))
    }

    func testExpiryAndCancel() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")!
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
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")!
        _ = box.send(token: a, to: "B", body: "x", requestId: nil)
        box.pause()
        XCTAssertNil(box.inbox(token: b, peek: false))
        XCTAssertEqual(box.send(token: a, to: "B", body: "x", requestId: nil), .refused(.notEnrolled))
    }

    func testUnreadCountForBadges() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        _ = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        _ = box.send(token: a, to: "B", body: "x", requestId: nil)
        XCTAssertEqual(box.unreadCount(paneId: "B"), 1)
        XCTAssertEqual(box.unreadCount(paneId: "A"), 0)
    }

    // Codex review 4bd64fb: delivery is reserved until the reply is written.
    func testReleasedReservationReturnsMessagesInOrder() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        let c = box.enroll(paneId: "C", workspaceId: "w", label: "c")!
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")!
        _ = box.send(token: a, to: "B", body: "one", requestId: nil)
        _ = box.send(token: c, to: "B", body: "two", requestId: nil)
        guard let r = box.reserveInbox(token: b, peek: false) else { return XCTFail() }
        XCTAssertEqual(r.messages.map(\.body), ["one", "two"])
        XCTAssertEqual(box.reserveInbox(token: b, peek: false)?.messages.count, 0)  // reserved: not double-claimed
        box.release(r.id)                                                           // the reply never arrived
        XCTAssertEqual(box.inbox(token: b, peek: false)?.map(\.body), ["one", "two"])
    }

    func testCommittedPeekDoesNotConsume() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")!
        _ = box.send(token: a, to: "B", body: "x", requestId: nil)
        guard let peek = box.reserveInbox(token: b, peek: true) else { return XCTFail() }
        box.commit(peek.id)
        XCTAssertEqual(box.inbox(token: b, peek: false)?.count, 1)
    }

    func testDedupedRetryIsNotNewlyQueued() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        _ = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        XCTAssertTrue(box.sendDetailed(token: a, to: "B", body: "x", requestId: "r").newlyQueued)
        XCTAssertFalse(box.sendDetailed(token: a, to: "B", body: "x", requestId: "r").newlyQueued)
    }

    func testStatusAndCancelBelongToTheSendingGeneration() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        _ = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        guard case .queued(let id) = box.send(token: a, to: "B", body: "x", requestId: nil) else { return XCTFail() }
        let a2 = box.enroll(paneId: "A", workspaceId: "w", label: "a")!  // A's shell respawned
        XCTAssertEqual(box.status(token: a2, id: id), .unknown)
        XCTAssertFalse(box.cancel(token: a2, id: id))
    }

    func testSenderRevocationRemovesItsOutgoingMail() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        _ = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        _ = box.send(token: a, to: "B", body: "x", requestId: nil)
        XCTAssertEqual(box.unreadCount(paneId: "B"), 1)
        box.revoke(paneId: "A")
        XCTAssertEqual(box.unreadCount(paneId: "B"), 0)
    }

    func testRefusalDedupeIsBoundedAndIdsAreLengthChecked() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        for i in 0..<2000 { _ = box.send(token: a, to: "nobody", body: "x", requestId: "id-\(i)") }
        XCTAssertLessThanOrEqual(box.dedupeRecordCount, AgentMailbox.maxRefusalRecords)
        XCTAssertEqual(box.send(token: a, to: "nobody", body: "x", requestId: String(repeating: "i", count: 200)),
                       .refused(.badRequestId))
    }

    func testExpireNowReportsChangeForBadges() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        _ = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        _ = box.send(token: a, to: "B", body: "x", requestId: nil)
        XCTAssertFalse(box.expireNow())
        now += 3601
        XCTAssertTrue(box.expireNow())
        XCTAssertEqual(box.unreadCount(paneId: "B"), 0)
    }

    func testActivityLogHasMetadataOnly() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")!
        _ = box.send(token: a, to: "B", body: "secret body", requestId: nil)
        _ = box.inbox(token: b, peek: false)
        let log = box.activity.map { "\($0)" }.joined()
        XCTAssertTrue(box.activity.contains { $0.event == "queued" && $0.bytes == 11 })
        XCTAssertTrue(box.activity.contains { $0.event == "read" })
        XCTAssertFalse(log.contains("secret"))
        XCTAssertFalse(log.contains(a))
    }

    func testEnrollmentFailsClosedWithoutSecureRandom() {
        let box = AgentMailbox(random: { _ in false })
        XCTAssertNil(box.enroll(paneId: "A", workspaceId: "w", label: "a"))
        XCTAssertFalse(box.isEnrolled(paneId: "A"))
    }

    func testTokensAreLongRandomAndDistinct() {
        let box = mailbox()
        let t1 = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        let t2 = box.enroll(paneId: "B", workspaceId: "w", label: "b")!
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

/// Codex review of 61f0f15: reservation transitions and connection identity.
final class AgentMailboxReservationTests: XCTestCase {
    private var now = Date(timeIntervalSince1970: 1_000_000)
    private func mailbox() -> AgentMailbox { AgentMailbox(now: { [unowned self] in self.now }) }

    func testReserveWaitReleaseRestoresDeliverableMail() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")!
        _ = box.send(token: a, to: "B", body: "x", requestId: nil)
        guard let r = box.reserveInbox(token: b, peek: false) else { return XCTFail() }
        XCTAssertEqual(box.deliverableCount(paneId: "B"), 0)     // a waiter must wait, not return empty
        XCTAssertEqual(box.unreadCount(paneId: "B"), 1)          // badges still count it
        XCTAssertTrue(box.hasConsumingReservation(paneId: "B"))
        XCTAssertEqual(box.release(r.id), "B")                   // the server wakes B's waiters
        XCTAssertEqual(box.deliverableCount(paneId: "B"), 1)
    }

    func testConsumingReservationsAreSerializedPerPane() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        let c = box.enroll(paneId: "C", workspaceId: "w", label: "c")!
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")!
        _ = box.send(token: a, to: "B", body: "one", requestId: nil)
        guard let first = box.reserveInbox(token: b, peek: false) else { return XCTFail() }
        _ = box.send(token: c, to: "B", body: "two", requestId: nil)
        XCTAssertEqual(box.reserveInbox(token: b, peek: false)?.messages.count, 0)  // one taker at a time
        box.release(first.id)
        XCTAssertEqual(box.inbox(token: b, peek: false)?.map(\.body), ["one", "two"])  // order kept
    }

    func testRecipientRevokedMidDeliveryCancelsSenderStatus() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")!
        guard case .queued(let id) = box.send(token: a, to: "B", body: "x", requestId: nil),
              let r = box.reserveInbox(token: b, peek: false) else { return XCTFail() }
        let revoked = box.revoke(paneId: "B")
        XCTAssertEqual(revoked, [r.id])                          // the server aborts that delivery
        XCTAssertEqual(box.status(token: a, id: id), .cancelled)
    }

    func testExpiryIsNoticedWhoeverExpiresFirst() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        _ = box.enroll(paneId: "B", workspaceId: "w", label: "b")
        _ = box.send(token: a, to: "B", body: "x", requestId: nil)
        let before = box.expiredCount
        now += 3601
        _ = box.status(token: a, id: "anything")                 // some other call expires it first
        XCTAssertEqual(box.expiredCount, before + 1)
        XCTAssertFalse(box.expireNow())                          // nothing left, but the counter moved
    }

    // Codex review of b0a9d0f: an empty read must not leave a reservation
    // behind that blocks every later read.
    func testEmptyInboxLeavesNoReservation() {
        let box = mailbox()
        let a = box.enroll(paneId: "A", workspaceId: "w", label: "a")!
        let b = box.enroll(paneId: "B", workspaceId: "w", label: "b")!
        XCTAssertEqual(box.reserveInbox(token: b, peek: false)?.messages.count, 0)
        XCTAssertFalse(box.hasConsumingReservation(paneId: "B"))
        guard case .queued(let id) = box.send(token: a, to: "B", body: "x", requestId: nil) else { return XCTFail() }
        XCTAssertEqual(box.inbox(token: b, peek: false)?.map(\.body), ["x"])
        XCTAssertEqual(box.status(token: a, id: id), .read)
    }

    func testLabelsHaveNoTabs() {
        XCTAssertEqual(AgentMailbox.sanitizedLabel("a\tb\nc"), "a b c")
    }

    func testConnectionTableNeverHandsAnOldReplyToAReusedDescriptor() {
        var table = AgentConnectionTable()
        let old = table.open(fd: 7)
        table.close(old)
        let reused = table.open(fd: 7)
        XCTAssertNotEqual(old, reused)
        XCTAssertNil(table.fd(for: old))                         // the old reply finds no connection
        XCTAssertEqual(table.fd(for: reused), 7)
    }
}
