import XCTest
@testable import MemtermCore

/// FR-69: what a Mac does with its copy vs the host's copy on reconnect
/// (spec table "The two copies and concurrent writers").
final class HostSyncTests: XCTestCase {
    private let d1 = String(repeating: "1", count: 64)
    private let d2 = String(repeating: "2", count: 64)
    private let d3 = String(repeating: "3", count: 64)

    private func pending(change: String = "c-1", digest: String? = nil) -> HostSyncPending {
        HostSyncPending(changeId: change, digest: digest ?? String(repeating: "9", count: 64))
    }

    func testIdenticalRevisionNeedsNothing() {
        let local = HostSyncLocal(acked: .init(revision: 3, digest: d1), pending: nil)
        XCTAssertEqual(HostSync.reconcile(local: local, host: .latest(.init(revision: 3, digest: d1, changeId: "x", deleted: false))),
                       .upToDate)
    }

    func testCleanMacFetchesANewerHostRevision() {
        let local = HostSyncLocal(acked: .init(revision: 3, digest: d1), pending: nil)
        XCTAssertEqual(HostSync.reconcile(local: local, host: .latest(.init(revision: 5, digest: d2, changeId: "x", deleted: false))),
                       .fetch(revision: 5))
    }

    func testDirtyMacPublishesOnTopOfItsBase() {
        let local = HostSyncLocal(acked: .init(revision: 3, digest: d1), pending: pending())
        XCTAssertEqual(HostSync.reconcile(local: local, host: .latest(.init(revision: 3, digest: d1, changeId: "x", deleted: false))),
                       .publish(revision: 4, parentDigest: d1))
    }

    func testFirstPublishToAnEmptyStore() {
        let local = HostSyncLocal(acked: nil, pending: pending())
        XCTAssertEqual(HostSync.reconcile(local: local, host: .missing), .publish(revision: 1, parentDigest: nil))
    }

    func testARetryOfAnAlreadyPublishedChangeIsAcknowledgedNotRepublished() {
        // The publish landed but the acknowledgement was lost.
        let local = HostSyncLocal(acked: .init(revision: 3, digest: d1), pending: pending(change: "c-7", digest: d2))
        XCTAssertEqual(HostSync.reconcile(local: local, host: .latest(.init(revision: 4, digest: d2, changeId: "c-7", deleted: false))),
                       .acknowledge(revision: 4, digest: d2))
    }

    func testBothChangedIsAConflict() {
        let local = HostSyncLocal(acked: .init(revision: 3, digest: d1), pending: pending(change: "mine"))
        XCTAssertEqual(HostSync.reconcile(local: local, host: .latest(.init(revision: 4, digest: d3, changeId: "theirs", deleted: false))),
                       .conflict(.bothChanged))
    }

    func testSameRevisionDifferentDigestIsDivergence() {
        let local = HostSyncLocal(acked: .init(revision: 3, digest: d1), pending: nil)
        XCTAssertEqual(HostSync.reconcile(local: local, host: .latest(.init(revision: 3, digest: d2, changeId: "x", deleted: false))),
                       .conflict(.divergent))
    }

    func testAHostThatRolledBackIsAConflictNotAFetch() {
        let local = HostSyncLocal(acked: .init(revision: 6, digest: d1), pending: nil)
        XCTAssertEqual(HostSync.reconcile(local: local, host: .latest(.init(revision: 4, digest: d2, changeId: "x", deleted: false))),
                       .conflict(.rolledBack))
    }

    func testAMissingRecordAfterAcknowledgementIsAConflict() {
        let local = HostSyncLocal(acked: .init(revision: 2, digest: d1), pending: nil)
        XCTAssertEqual(HostSync.reconcile(local: local, host: .missing), .conflict(.missingOnHost))
    }

    func testANewerForeignTombstoneAgainstLocalEditsIsAConflict() {
        let local = HostSyncLocal(acked: .init(revision: 2, digest: d1), pending: pending())
        XCTAssertEqual(HostSync.reconcile(local: local, host: .latest(.init(revision: 3, digest: d2, changeId: "x", deleted: true))),
                       .conflict(.deletedWhileEditing))
        let neverAcked = HostSyncLocal(acked: nil, pending: pending())
        XCTAssertEqual(HostSync.reconcile(local: neverAcked, host: .latest(.init(revision: 3, digest: d2, changeId: "x", deleted: true))),
                       .conflict(.deletedWhileEditing))
    }

    func testACleanMacSeesADeletionAsDeleted() {
        let clean = HostSyncLocal(acked: .init(revision: 2, digest: d1), pending: nil)
        XCTAssertEqual(HostSync.reconcile(local: clean, host: .latest(.init(revision: 3, digest: d2, changeId: "x", deleted: true))),
                       .deletedOnHost)
    }

    func testOurOwnTombstoneIsAcknowledged() {
        let local = HostSyncLocal(acked: .init(revision: 2, digest: d1), pending: pending(change: "del", digest: d2))
        XCTAssertEqual(HostSync.reconcile(local: local, host: .latest(.init(revision: 3, digest: d2, changeId: "del", deleted: true))),
                       .acknowledge(revision: 3, digest: d2))
    }

    func testAnOlderTombstoneIsARollbackNotADelete() {
        let local = HostSyncLocal(acked: .init(revision: 6, digest: d1), pending: nil)
        XCTAssertEqual(HostSync.reconcile(local: local, host: .latest(.init(revision: 4, digest: d2, changeId: "x", deleted: true))),
                       .conflict(.rolledBack))
    }

    func testATombstoneAtTheAckedRevisionWithOtherBytesIsDivergence() {
        let local = HostSyncLocal(acked: .init(revision: 6, digest: d1), pending: nil)
        XCTAssertEqual(HostSync.reconcile(local: local, host: .latest(.init(revision: 6, digest: d2, changeId: "x", deleted: true))),
                       .conflict(.divergent))
    }

    func testPublishingPastTheLastRevisionIsReportedNotTrapped() {
        let local = HostSyncLocal(acked: .init(revision: HostRecord.maxRevision, digest: d1), pending: pending())
        XCTAssertEqual(HostSync.reconcile(local: local, host: .latest(.init(revision: HostRecord.maxRevision, digest: d1,
                                                                              changeId: "x", deleted: false))),
                       .revisionsExhausted)
    }

    // MARK: Keep local as copy

    func testKeepLocalAsCopyGetsFreshWorkspaceAndSlotIds() throws {
        let slotA = "a1a1a1a1-0000-4000-8000-000000000001"
        let slotB = "b2b2b2b2-0000-4000-8000-000000000002"
        let original = HostRecord(
            storeId: "6f1c2b9e-0d4a-4a53-9a51-3c1f0a7e9b10", workspaceId: "0c7d9a42-5b1e-4f3a-8d2c-9e6b1a4f7c33",
            revision: 4, parentDigest: d1, writerId: "11111111-2222-4333-8444-555555555555",
            changeId: "99999999-8888-4777-8666-555555555555", savedAt: 5, state: .active,
            workspace: HostWorkspace(name: "QNAP", tabs: [
                HostTab(id: "d4d4d4d4-0000-4000-8000-000000000004", name: "a",
                        groupId: "f6f6f6f6-0000-4000-8000-000000000006",
                        root: .split(vertical: true, fraction: 0.4, first: .slot(slotA), second: .slot(slotB))),
            ], selectedSlot: slotB, groups: [HostTabGroup(id: "f6f6f6f6-0000-4000-8000-000000000006", name: "G",
                                                          color: "#336699", collapsed: true)]),
            slots: [HostPaneSlot(id: slotA, cwd: "/a", programName: nil, agent: nil, observedAt: 1, evidence: .shellCwd),
                    HostPaneSlot(id: slotB, cwd: "/b", programName: nil, agent: nil, observedAt: 1, evidence: .shellCwd)])
        var counter = 0
        let copy = original.independentCopy(
            nameSuffix: " (copy)", writerId: "11111111-2222-4333-8444-555555555555",
            changeId: "44444444-8888-4777-8666-555555555555", savedAt: 9,
            newId: { counter += 1; return String(format: "eeeeeeee-0000-4000-8000-%012d", counter) })
        XCTAssertNoThrow(try copy.validate())
        XCTAssertNotEqual(copy.workspaceId, original.workspaceId)
        XCTAssertEqual(copy.revision, 1)
        XCTAssertNil(copy.parentDigest)
        XCTAssertEqual(copy.workspace.name, "QNAP (copy)")
        XCTAssertTrue(Set(copy.slots.map(\.id)).isDisjoint(with: [slotA, slotB]))
        // Layout, folders and selection follow the remap.
        guard case .split(true, 0.4, .slot(let first), .slot(let second)) = copy.workspace.tabs[0].root else {
            return XCTFail("layout shape changed")
        }
        XCTAssertEqual(copy.slots.first { $0.id == first }?.cwd, "/a")
        XCTAssertEqual(copy.slots.first { $0.id == second }?.cwd, "/b")
        XCTAssertEqual(copy.workspace.selectedSlot, second)
        // Tab and group ids are fresh too, and membership follows.
        XCTAssertNotEqual(copy.workspace.tabs[0].id, original.workspace.tabs[0].id)
        XCTAssertNotEqual(copy.workspace.groups[0].id, original.workspace.groups[0].id)
        XCTAssertEqual(copy.workspace.tabs[0].groupId, copy.workspace.groups[0].id)
        XCTAssertEqual(copy.workspace.groups[0].collapsed, true)
    }
}
