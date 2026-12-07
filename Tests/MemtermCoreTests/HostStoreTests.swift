import XCTest
import SQLite3
@testable import MemtermCore

/// FR-68/69 Mac-side journal (schema v9): host enrollments, the shared
/// workspace sync state per enrollment, and which local pane holds which
/// remote slot.
final class HostStoreTests: XCTestCase {
    private var tempDir: URL!
    private var dbURL: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("memterm-hosts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        dbURL = tempDir.appendingPathComponent("state.db")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func enrollment(_ id: String = "e1") -> HostEnrollmentRow {
        HostEnrollmentRow(id: id, label: "QNAP", user: "root", hostname: "192.168.1.113", port: 22,
                          sshAlias: nil, storeRoot: "/share/CACHEDEV1_DATA/.memterm",
                          storeId: "6f1c2b9e-0d4a-4a53-9a51-3c1f0a7e9b10", reconnectPaused: false)
    }

    private func tab(_ id: String, panes: [String]) -> TabSnap {
        TabSnap(id: id, title: id, tree: .pane(panes[0]),
                panes: panes.map { PaneSnap(id: $0, shell: "/bin/zsh", cwd: "/tmp", cwdSource: "kernel") })
    }

    func testFreshStoreIsSchemaNine() {
        let store = StateStore(url: dbURL)
        XCTAssertEqual(store.getMeta("schema_version"), "10")
    }

    func testEnrollmentRoundTripsAndUpdatesInPlace() {
        let store = StateStore(url: dbURL)
        store.upsertHostEnrollment(enrollment())
        var changed = enrollment()
        changed.reconnectPaused = true
        changed.label = "NAS"
        store.upsertHostEnrollment(changed)
        store.upsertHostEnrollment(enrollment("e2"))
        XCTAssertEqual(store.hostEnrollments().map(\.id), ["e1", "e2"])
        XCTAssertEqual(store.hostEnrollments().first, changed)
    }

    func testSyncStateRoundTripsIncludingPendingChange() {
        let store = StateStore(url: dbURL)
        store.upsertHostEnrollment(enrollment())
        let row = HostWorkspaceSyncRow(hostWorkspaceId: "w1", enrollmentId: "e1", localWorkspaceId: "local-1",
                                       ackedRevision: 3, ackedDigest: String(repeating: "a", count: 64),
                                       cachedRecord: Data("{\"x\":1}".utf8),
                                       pendingChangeId: "c-9", pendingDigest: String(repeating: "b", count: 64),
                                       pendingRecord: Data("{\"x\":2}".utf8))
        store.upsertHostWorkspaceSync(row)
        XCTAssertEqual(store.hostWorkspaceSyncs(enrollmentId: "e1"), [row])
        var cleared = row
        cleared.pendingChangeId = nil
        cleared.pendingDigest = nil
        cleared.pendingRecord = nil
        cleared.ackedRevision = 4
        store.upsertHostWorkspaceSync(cleared)
        XCTAssertEqual(store.hostWorkspaceSyncs(enrollmentId: "e1"), [cleared])
    }

    func testPaneSlotMappingRoundTrips() {
        let store = StateStore(url: dbURL)
        store.saveTopology([WindowSnap(id: "win", frame: "0,0,800,600", focusedTab: "t1",
                                       tabs: [tab("t1", panes: ["p1", "p2"])],
                                       workspaceId: StateStore.defaultWorkspaceId)])
        store.upsertHostEnrollment(enrollment())
        store.setHostPaneSlot(HostPaneSlotRow(paneId: "p1", enrollmentId: "e1", hostWorkspaceId: "w1", slotId: "s1"))
        store.setHostPaneSlot(HostPaneSlotRow(paneId: "p2", enrollmentId: "e1", hostWorkspaceId: "w1", slotId: "s2"))
        XCTAssertEqual(store.hostPaneSlots(enrollmentId: "e1").map(\.slotId).sorted(), ["s1", "s2"])
    }

    func testForgettingAPaneDropsItsSlotMapping() {
        let store = StateStore(url: dbURL)
        store.saveTopology([WindowSnap(id: "win", frame: "0,0,800,600", focusedTab: "t1",
                                       tabs: [tab("t1", panes: ["p1", "p2"])],
                                       workspaceId: StateStore.defaultWorkspaceId)])
        store.upsertHostEnrollment(enrollment())
        store.setHostPaneSlot(HostPaneSlotRow(paneId: "p1", enrollmentId: "e1", hostWorkspaceId: "w1", slotId: "s1"))
        store.setHostPaneSlot(HostPaneSlotRow(paneId: "p2", enrollmentId: "e1", hostWorkspaceId: "w1", slotId: "s2"))
        store.forgetPanes(["p1"], scrollbackDir: nil)
        store.barrier()
        XCTAssertEqual(store.hostPaneSlots(enrollmentId: "e1").map(\.paneId), ["p2"])
        store.forgetTabs(["t1"], scrollbackDir: nil)
        store.barrier()
        XCTAssertEqual(store.hostPaneSlots(enrollmentId: "e1"), [])
    }

    func testForgettingAWorkspaceDropsItsSlotMappings() {
        let store = StateStore(url: dbURL)
        store.saveTopology([WindowSnap(id: "win", frame: "0,0,800,600", focusedTab: "t1",
                                       tabs: [tab("t1", panes: ["p1"])], workspaceId: "ws2")])
        store.upsertHostEnrollment(enrollment())
        store.setHostPaneSlot(HostPaneSlotRow(paneId: "p1", enrollmentId: "e1", hostWorkspaceId: "w1", slotId: "s1"))
        store.forgetWorkspace("ws2", scrollbackDir: nil)
        store.barrier()
        XCTAssertEqual(store.hostPaneSlots(enrollmentId: "e1"), [])
    }

    func testArchivingAPaneDropsItsSlotMapping() {
        let store = StateStore(url: dbURL)
        store.saveTopology([WindowSnap(id: "win", frame: "0,0,800,600", focusedTab: "t1",
                                       tabs: [tab("t1", panes: ["p1", "p2"])],
                                       workspaceId: StateStore.defaultWorkspaceId)])
        store.upsertHostEnrollment(enrollment())
        store.setHostPaneSlot(HostPaneSlotRow(paneId: "p1", enrollmentId: "e1", hostWorkspaceId: "w1", slotId: "s1"))
        store.archivePanes(["p1"], closeReason: .userClose, scrollbackDir: nil, historyDir: nil,
                           archiveDir: tempDir.appendingPathComponent("archive"))
        store.barrier()
        XCTAssertEqual(store.hostPaneSlots(enrollmentId: "e1"), [])
    }

    func testRemovingAnEnrollmentDropsOnlyItsRows() {
        let store = StateStore(url: dbURL)
        store.saveTopology([WindowSnap(id: "win", frame: "0,0,800,600", focusedTab: "t1",
                                       tabs: [tab("t1", panes: ["p1", "p2"])],
                                       workspaceId: StateStore.defaultWorkspaceId)])
        store.upsertHostEnrollment(enrollment("e1"))
        store.upsertHostEnrollment(enrollment("e2"))
        for (e, p) in [("e1", "p1"), ("e2", "p2")] {
            store.upsertHostWorkspaceSync(HostWorkspaceSyncRow(hostWorkspaceId: "w-\(e)", enrollmentId: e,
                                                               localWorkspaceId: nil, ackedRevision: nil,
                                                               ackedDigest: nil, cachedRecord: nil,
                                                               pendingChangeId: nil, pendingDigest: nil,
                                                               pendingRecord: nil))
            store.setHostPaneSlot(HostPaneSlotRow(paneId: p, enrollmentId: e, hostWorkspaceId: "w-\(e)", slotId: "s"))
        }
        store.removeHostEnrollment("e1")
        store.barrier()
        XCTAssertEqual(store.hostEnrollments().map(\.id), ["e2"])
        XCTAssertEqual(store.hostWorkspaceSyncs(enrollmentId: "e1"), [])
        XCTAssertEqual(store.hostPaneSlots(enrollmentId: "e1"), [])
        XCTAssertEqual(store.hostWorkspaceSyncs(enrollmentId: "e2").count, 1)
        XCTAssertEqual(store.hostPaneSlots(enrollmentId: "e2").count, 1)
        // The panes themselves (local memory) are untouched.
        XCTAssertEqual(store.loadState().first?.tabs.first?.panes.count, 2)
    }

    func testAV8DatabaseMigratesWithNoHostRows() throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        let v8 = """
            CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
            CREATE TABLE workspaces (id TEXT PRIMARY KEY, name TEXT, color TEXT, ord INTEGER, is_parked INTEGER DEFAULT 0);
            CREATE TABLE windows (id TEXT PRIMARY KEY, frame TEXT, ord INTEGER, focused_tab TEXT, workspace_id TEXT, updated_at INTEGER, role TEXT);
            CREATE TABLE tabs (id TEXT PRIMARY KEY, window_id TEXT, ord INTEGER, title TEXT, split_tree TEXT, workspace_id TEXT, updated_at INTEGER, color TEXT, group_id TEXT);
            CREATE TABLE panes (id TEXT PRIMARY KEY, tab_id TEXT, shell TEXT, cwd TEXT, cwd_source TEXT, updated_at INTEGER);
            CREATE TABLE tab_groups (id TEXT PRIMARY KEY, workspace_id TEXT, name TEXT, color TEXT, collapsed INTEGER, updated_at INTEGER);
            INSERT INTO meta VALUES ('schema_version', '8');
            INSERT INTO workspaces VALUES ('\(StateStore.defaultWorkspaceId)', 'Default', '#888888', 0, 0);
            INSERT INTO windows VALUES ('w1', '0,0,800,600', 0, 't1', '\(StateStore.defaultWorkspaceId)', 0, NULL);
            INSERT INTO tabs VALUES ('t1', 'w1', 0, 'old', '{"pane":"p1"}', '\(StateStore.defaultWorkspaceId)', 0, NULL, NULL);
            INSERT INTO panes VALUES ('p1', 't1', '/bin/zsh', '/tmp', 'kernel', 0);
            """
        XCTAssertEqual(sqlite3_exec(db, v8, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let store = StateStore(url: dbURL)
        XCTAssertEqual(store.getMeta("schema_version"), "10")
        XCTAssertEqual(store.loadState().first?.tabs.first?.panes.keys.sorted(), ["p1"])
        XCTAssertEqual(store.hostEnrollments(), [])
        XCTAssertEqual(store.hostPaneSlots(enrollmentId: "e1"), [])
    }

    // MARK: Codex review: isolation, late writes, forget, one transaction

    private func sync(_ e: String, _ w: String, local: String? = nil, cached: String = "c", pending: String? = "p") -> HostWorkspaceSyncRow {
        HostWorkspaceSyncRow(hostWorkspaceId: w, enrollmentId: e, localWorkspaceId: local, ackedRevision: 2,
                             ackedDigest: String(repeating: "a", count: 64), cachedRecord: Data(cached.utf8),
                             pendingChangeId: pending.map { "chg-\($0)" }, pendingDigest: pending.map { _ in String(repeating: "b", count: 64) },
                             pendingRecord: pending.map { Data($0.utf8) })
    }

    func testTheSameWorkspaceIdUnderTwoEnrollmentsKeepsBothCopies() {
        let store = StateStore(url: dbURL)
        store.upsertHostEnrollment(enrollment("e1"))
        store.upsertHostEnrollment(enrollment("e2"))
        store.upsertHostWorkspaceSync(sync("e1", "w-same", cached: "one", pending: "edit-one"))
        store.upsertHostWorkspaceSync(sync("e2", "w-same", cached: "two", pending: "edit-two"))
        XCTAssertEqual(store.hostWorkspaceSyncs(enrollmentId: "e1").first?.cachedRecord, Data("one".utf8))
        XCTAssertEqual(store.hostWorkspaceSyncs(enrollmentId: "e1").first?.pendingRecord, Data("edit-one".utf8))
        XCTAssertEqual(store.hostWorkspaceSyncs(enrollmentId: "e2").first?.cachedRecord, Data("two".utf8))
        // Remove one, then a late callback for it arrives.
        store.removeHostEnrollment("e1")
        store.upsertHostWorkspaceSync(sync("e1", "w-same", cached: "late"))
        store.setHostPaneSlot(HostPaneSlotRow(paneId: "p9", enrollmentId: "e1", hostWorkspaceId: "w-same", slotId: "s"))
        store.barrier()
        XCTAssertEqual(store.hostWorkspaceSyncs(enrollmentId: "e1"), [], "a late write can't recreate removed data")
        XCTAssertEqual(store.hostPaneSlots(enrollmentId: "e1"), [])
        XCTAssertEqual(store.hostWorkspaceSyncs(enrollmentId: "e2").first?.cachedRecord, Data("two".utf8))
        XCTAssertEqual(store.hostWorkspaceSyncs(enrollmentId: "e2").first?.pendingRecord, Data("edit-two".utf8))
    }

    func testForgettingTheLocalWorkspaceClearsItsHostCopyAndStopsReimport() {
        let store = StateStore(url: dbURL)
        store.upsertHostEnrollment(enrollment())
        store.saveTopology([WindowSnap(id: "win", frame: "0,0,800,600", focusedTab: "t1",
                                       tabs: [tab("t1", panes: ["p1"])], workspaceId: "ws2")])
        store.upsertHostWorkspaceSync(sync("e1", "w1", local: "ws2"))
        store.upsertHostWorkspaceSync(sync("e1", "w-other", local: StateStore.defaultWorkspaceId))
        store.setHostPaneSlot(HostPaneSlotRow(paneId: "p1", enrollmentId: "e1", hostWorkspaceId: "w1", slotId: "s1"))
        store.forgetWorkspace("ws2", scrollbackDir: nil)
        store.barrier()
        let rows = store.hostWorkspaceSyncs(enrollmentId: "e1")
        let forgotten = rows.first { $0.hostWorkspaceId == "w1" }
        XCTAssertEqual(forgotten?.forgotten, true)
        XCTAssertNil(forgotten?.cachedRecord)
        XCTAssertNil(forgotten?.pendingRecord)
        XCTAssertNil(forgotten?.ackedRevision)
        XCTAssertNil(forgotten?.localWorkspaceId)
        XCTAssertEqual(rows.first { $0.hostWorkspaceId == "w-other" }?.cachedRecord, Data("c".utf8), "others untouched")
        // A late refresh from the host doesn't bring it back...
        store.upsertHostWorkspaceSync(sync("e1", "w1", local: "ws3", cached: "refetched"))
        store.setHostPaneSlot(HostPaneSlotRow(paneId: "p1", enrollmentId: "e1", hostWorkspaceId: "w1", slotId: "s1"))
        store.barrier()
        XCTAssertEqual(store.hostWorkspaceSyncs(enrollmentId: "e1").first { $0.hostWorkspaceId == "w1" }?.forgotten, true)
        XCTAssertNil(store.hostWorkspaceSyncs(enrollmentId: "e1").first { $0.hostWorkspaceId == "w1" }?.cachedRecord)
        XCTAssertEqual(store.hostPaneSlots(enrollmentId: "e1"), [])
        // ...only an explicit reopen does.
        store.unforgetHostWorkspace(enrollmentId: "e1", hostWorkspaceId: "w1")
        store.upsertHostWorkspaceSync(sync("e1", "w1", local: "ws3", cached: "refetched"))
        store.barrier()
        XCTAssertEqual(store.hostWorkspaceSyncs(enrollmentId: "e1").first { $0.hostWorkspaceId == "w1" }?.cachedRecord,
                       Data("refetched".utf8))
    }

    func testForgetOnThisMacForOneHostWorkspace() {
        let store = StateStore(url: dbURL)
        store.upsertHostEnrollment(enrollment())
        store.saveTopology([WindowSnap(id: "win", frame: "0,0,800,600", focusedTab: "t1",
                                       tabs: [tab("t1", panes: ["p1"])], workspaceId: StateStore.defaultWorkspaceId)])
        store.upsertHostWorkspaceSync(sync("e1", "w1"))
        store.setHostPaneSlot(HostPaneSlotRow(paneId: "p1", enrollmentId: "e1", hostWorkspaceId: "w1", slotId: "s1"))
        store.forgetHostWorkspaceLocally(enrollmentId: "e1", hostWorkspaceId: "w1")
        store.barrier()
        XCTAssertEqual(store.hostWorkspaceSyncs(enrollmentId: "e1").first?.forgotten, true)
        XCTAssertNil(store.hostWorkspaceSyncs(enrollmentId: "e1").first?.pendingRecord)
        XCTAssertEqual(store.hostPaneSlots(enrollmentId: "e1"), [])
    }

    private func managedSave(_ store: StateStore, panes: [String], slots: [HostPaneSlotRow], sync rows: [HostWorkspaceSyncRow],
                             groups: [TabGroup] = [], groupId: String? = nil) {
        let t = TabSnap(id: "t1", title: "t1", tree: .pane(panes[0]),
                        panes: panes.map { PaneSnap(id: $0, shell: "/bin/zsh", cwd: "/tmp", cwdSource: "kernel") },
                        groupId: groupId)
        store.saveTopology([WindowSnap(id: "win", frame: "0,0,800,600", focusedTab: "t1", tabs: [t],
                                       workspaceId: StateStore.defaultWorkspaceId)],
                           groups: groups, forWorkspaces: [StateStore.defaultWorkspaceId],
                           hosts: HostTopologyUpdate(slots: slots, syncRows: rows))
    }

    func testAScopedManagedSaveWritesPanesMappingsAndPendingTogether() {
        let store = StateStore(url: dbURL)
        store.upsertHostEnrollment(enrollment())
        // A parked workspace's mapped pane must survive a scoped save.
        store.saveTopology([WindowSnap(id: "parked", frame: "0,0,800,600", focusedTab: "tp",
                                       tabs: [tab("tp", panes: ["pp"])], workspaceId: "parked-ws")],
                           forWorkspaces: ["parked-ws"])
        store.setHostPaneSlot(HostPaneSlotRow(paneId: "pp", enrollmentId: "e1", hostWorkspaceId: "wp", slotId: "sp"))
        managedSave(store, panes: ["p1", "p2"],
                    slots: [HostPaneSlotRow(paneId: "p1", enrollmentId: "e1", hostWorkspaceId: "w1", slotId: "s1"),
                            HostPaneSlotRow(paneId: "p2", enrollmentId: "e1", hostWorkspaceId: "w1", slotId: "s2")],
                    sync: [sync("e1", "w1", local: StateStore.defaultWorkspaceId, pending: "first")])
        store.barrier()
        XCTAssertEqual(store.hostPaneSlots(enrollmentId: "e1").map(\.paneId), ["p1", "p2", "pp"])
        // p2 closes: the next save drops its mapping; the parked one stays.
        managedSave(store, panes: ["p1"],
                    slots: [HostPaneSlotRow(paneId: "p1", enrollmentId: "e1", hostWorkspaceId: "w1", slotId: "s1")],
                    sync: [sync("e1", "w1", local: StateStore.defaultWorkspaceId, pending: "second")])
        store.barrier()
        XCTAssertEqual(store.hostPaneSlots(enrollmentId: "e1").map(\.paneId), ["p1", "pp"])
        XCTAssertEqual(store.hostWorkspaceSyncs(enrollmentId: "e1").first?.pendingRecord, Data("second".utf8))
    }

    func testAFailedManagedSaveRollsBackEveryPartAndSurvivesReopen() {
        var store: StateStore? = StateStore(url: dbURL)
        store!.upsertHostEnrollment(enrollment())
        managedSave(store!, panes: ["p1"],
                    slots: [HostPaneSlotRow(paneId: "p1", enrollmentId: "e1", hostWorkspaceId: "w1", slotId: "s1")],
                    sync: [sync("e1", "w1", local: StateStore.defaultWorkspaceId, pending: "good")])
        store!.barrier()
        StateStore.probeFailHostTopologyWrite = true
        managedSave(store!, panes: ["p2"],
                    slots: [HostPaneSlotRow(paneId: "p2", enrollmentId: "e1", hostWorkspaceId: "w1", slotId: "s2")],
                    sync: [sync("e1", "w1", local: StateStore.defaultWorkspaceId, pending: "bad")])
        store!.barrier()
        StateStore.probeFailHostTopologyWrite = nil
        store = nil
        let reopened = StateStore(url: dbURL)
        XCTAssertEqual(reopened.loadState().first?.tabs.first?.panes.keys.sorted(), ["p1"])
        XCTAssertEqual(reopened.hostPaneSlots(enrollmentId: "e1").map(\.paneId), ["p1"])
        XCTAssertEqual(reopened.hostWorkspaceSyncs(enrollmentId: "e1").first?.pendingRecord, Data("good".utf8))
    }

    func testForgettingBeforeTheFirstFetchStillBlocksALateImport() {
        let store = StateStore(url: dbURL)
        store.upsertHostEnrollment(enrollment())
        store.saveTopology([WindowSnap(id: "win", frame: "0,0,800,600", focusedTab: "t1",
                                       tabs: [tab("t1", panes: ["p1"])], workspaceId: StateStore.defaultWorkspaceId)])
        store.forgetHostWorkspaceLocally(enrollmentId: "e1", hostWorkspaceId: "w-new")
        store.upsertHostWorkspaceSync(sync("e1", "w-new", cached: "late"))
        store.setHostPaneSlot(HostPaneSlotRow(paneId: "p1", enrollmentId: "e1", hostWorkspaceId: "w-new", slotId: "s1"))
        store.barrier()
        let row = store.hostWorkspaceSyncs(enrollmentId: "e1").first
        XCTAssertEqual(row?.forgotten, true)
        XCTAssertNil(row?.cachedRecord)
        XCTAssertEqual(store.hostPaneSlots(enrollmentId: "e1"), [])
        store.unforgetHostWorkspace(enrollmentId: "e1", hostWorkspaceId: "w-new")
        store.upsertHostWorkspaceSync(sync("e1", "w-new", cached: "reopened"))
        store.barrier()
        XCTAssertEqual(store.hostWorkspaceSyncs(enrollmentId: "e1").first?.cachedRecord, Data("reopened".utf8))
        // Forgetting for a removed enrollment leaves nothing behind.
        store.forgetHostWorkspaceLocally(enrollmentId: "gone", hostWorkspaceId: "w-x")
        store.barrier()
        XCTAssertEqual(store.hostWorkspaceSyncs(enrollmentId: "gone"), [])
    }

    func testAScopedCaptureCannotOverwriteAParkedWorkspacesSyncRow() {
        let store = StateStore(url: dbURL)
        store.upsertHostEnrollment(enrollment())
        // B (parked) journaled its own pending edit earlier.
        store.upsertHostWorkspaceSync(sync("e1", "wB", local: "ws-B", pending: "B-edit"))
        store.barrier()
        // A's capture carries a stale B row, one that claims to be A's, and
        // A's own row.
        var claimsA = sync("e1", "wB", local: StateStore.defaultWorkspaceId, pending: "hijack")
        claimsA.cachedRecord = Data("hijack".utf8)
        managedSave(store, panes: ["p1"],
                    slots: [HostPaneSlotRow(paneId: "p1", enrollmentId: "e1", hostWorkspaceId: "wA", slotId: "s1")],
                    sync: [sync("e1", "wB", local: "ws-B", pending: "stale"), claimsA,
                           sync("e1", "wA", local: StateStore.defaultWorkspaceId, pending: "A-edit")])
        store.barrier()
        let rows = store.hostWorkspaceSyncs(enrollmentId: "e1")
        XCTAssertEqual(rows.first { $0.hostWorkspaceId == "wB" }?.pendingRecord, Data("B-edit".utf8))
        XCTAssertEqual(rows.first { $0.hostWorkspaceId == "wB" }?.localWorkspaceId, "ws-B")
        XCTAssertEqual(rows.first { $0.hostWorkspaceId == "wA" }?.pendingRecord, Data("A-edit".utf8))
        // Independent fetches still use the standalone path.
        store.upsertHostWorkspaceSync(sync("e1", "wB", local: "ws-B", cached: "fetched", pending: "B-edit"))
        store.barrier()
        XCTAssertEqual(store.hostWorkspaceSyncs(enrollmentId: "e1").first { $0.hostWorkspaceId == "wB" }?.cachedRecord,
                       Data("fetched".utf8))
    }
}
