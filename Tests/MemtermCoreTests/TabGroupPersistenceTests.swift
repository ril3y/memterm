import XCTest
import SQLite3
@testable import MemtermCore

/// FR-67 persistence (schema v8): tab_groups + tabs.group_id, written in the
/// same scoped topology transaction as tabs.
final class TabGroupPersistenceTests: XCTestCase {
    private var tempDir: URL!
    private var dbURL: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("memterm-tabgroups-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        dbURL = tempDir.appendingPathComponent("state.db")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func tab(_ id: String, group: String? = nil) -> TabSnap {
        TabSnap(id: id, title: id, tree: .pane("\(id)-p"),
                panes: [PaneSnap(id: "\(id)-p", shell: "/bin/zsh", cwd: "/tmp", cwdSource: "kernel")],
                groupId: group)
    }

    private func window(_ id: String, _ tabs: [TabSnap], workspace: String = StateStore.defaultWorkspaceId) -> WindowSnap {
        WindowSnap(id: id, frame: "0,0,800,600", focusedTab: tabs.first?.id, tabs: tabs, workspaceId: workspace)
    }

    private func group(_ id: String, workspace: String = StateStore.defaultWorkspaceId,
                       collapsed: Bool = false) -> TabGroup {
        TabGroup(id: id, workspaceId: workspace, name: "Name \(id)", color: "#ff9f0a", collapsed: collapsed)
    }

    func testGroupsRoundTripWithMembershipAndCollapsed() {
        let store = StateStore(url: dbURL)
        store.saveTopology([window("w1", [tab("a", group: "g1"), tab("b", group: "g1"), tab("c")])],
                           groups: [group("g1", collapsed: true)], forWorkspaces: nil)
        store.barrier()
        let tabs = store.loadState()[0].tabs
        XCTAssertEqual(tabs.map(\.groupId), ["g1", "g1", nil])
        XCTAssertEqual(store.loadTabGroups(), [group("g1", collapsed: true)])
    }

    func testScopedSaveLeavesOtherWorkspacesGroups() {
        let store = StateStore(url: dbURL)
        store.saveTopology([window("w1", [tab("a", group: "g1")]),
                            window("w2", [tab("b", group: "g2")], workspace: "ws2")],
                           groups: [group("g1"), group("g2", workspace: "ws2")], forWorkspaces: nil)
        // A capture of the default workspace only, with g1 now gone.
        store.saveTopology([window("w1", [tab("a")])], groups: [],
                           forWorkspaces: [StateStore.defaultWorkspaceId])
        store.barrier()
        XCTAssertEqual(store.loadTabGroups().map(\.id), ["g2"], "the other workspace's group survives")
        XCTAssertEqual(store.loadTabGroups(workspaceId: "ws2").map(\.id), ["g2"])
        XCTAssertEqual(store.loadTabGroups(workspaceId: StateStore.defaultWorkspaceId), [])
    }

    func testScopedSaveCannotOverwriteAnotherWorkspacesGroup() {
        let store = StateStore(url: dbURL)
        let a = StateStore.defaultWorkspaceId
        store.saveTopology([window("w1", [tab("a", group: "gA")]),
                            window("w2", [tab("b", group: "G")], workspace: "ws2")],
                           groups: [group("gA"), group("G", workspace: "ws2")], forWorkspaces: nil)
        // A stale capture of A claims G for itself: an A tab naming G and a
        // G owned by A. It must neither rename B's G nor let an A tab
        // authorize writing it.
        var stale = group("G", workspace: a)
        stale.name = "stale"
        store.saveTopology([window("w1", [tab("a2", group: "G")])], groups: [stale], forWorkspaces: [a])
        store.barrier()
        XCTAssertEqual(store.loadTabGroups(workspaceId: "ws2"), [group("G", workspace: "ws2")],
                       "B's group metadata is untouched")
        XCTAssertEqual(store.loadState(workspaceId: "ws2").first?.tabs.map(\.groupId), ["G"], "B's membership kept")
        // The colliding write rolled back as a whole: A's previous topology stands.
        XCTAssertEqual(store.loadState(workspaceId: a).first?.tabs.map(\.title), ["a"])
        XCTAssertEqual(store.loadTabGroups(workspaceId: a).map(\.id), ["gA"])
    }

    func testAGroupIsWrittenOnlyForItsOwnWorkspacesTabs() {
        let store = StateStore(url: dbURL)
        // ws2's tab names g1, but g1 belongs to the default workspace, which
        // has no tab in it: g1 is not referenced by its owner, so not written.
        store.saveTopology([window("w2", [tab("b", group: "g1")], workspace: "ws2")],
                           groups: [group("g1")], forWorkspaces: nil)
        store.barrier()
        XCTAssertEqual(store.loadTabGroups(), [])
    }

    func testGroupWithNoSavedTabsIsDropped() {
        let store = StateStore(url: dbURL)
        store.saveTopology([window("w1", [tab("a")])], groups: [group("empty")], forWorkspaces: nil)
        store.barrier()
        XCTAssertEqual(store.loadTabGroups(), [])
    }

    func testV7DatabaseMigratesAndRestoresUngrouped() throws {
        // A v7 file: the pre-v8 tabs table (no group_id) and no tab_groups.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        let v7 = """
            CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
            CREATE TABLE workspaces (id TEXT PRIMARY KEY, name TEXT, color TEXT, ord INTEGER, is_parked INTEGER DEFAULT 0);
            CREATE TABLE windows (id TEXT PRIMARY KEY, frame TEXT, ord INTEGER, focused_tab TEXT, workspace_id TEXT, updated_at INTEGER, role TEXT);
            CREATE TABLE tabs (id TEXT PRIMARY KEY, window_id TEXT, ord INTEGER, title TEXT, split_tree TEXT, workspace_id TEXT, updated_at INTEGER, color TEXT);
            CREATE TABLE panes (id TEXT PRIMARY KEY, tab_id TEXT, shell TEXT, cwd TEXT, cwd_source TEXT, updated_at INTEGER);
            INSERT INTO meta VALUES ('schema_version', '7');
            INSERT INTO workspaces VALUES ('\(StateStore.defaultWorkspaceId)', 'Default', '#888888', 0, 0);
            INSERT INTO windows VALUES ('w1', '0,0,800,600', 0, 't1', '\(StateStore.defaultWorkspaceId)', 0, NULL);
            INSERT INTO tabs VALUES ('t1', 'w1', 0, 'old', '{"pane":"p1"}', '\(StateStore.defaultWorkspaceId)', 0, NULL);
            INSERT INTO panes VALUES ('p1', 't1', '/bin/zsh', '/tmp', 'kernel', 0);
            """
        XCTAssertEqual(sqlite3_exec(db, v7, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let store = StateStore(url: dbURL)
        let restored = store.loadState()
        XCTAssertEqual(restored.first?.tabs.map(\.groupId), [nil])
        XCTAssertEqual(store.loadTabGroups(), [])
        var version: String?
        store.barrier()
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'schema_version'", -1, &stmt, nil)
        if sqlite3_step(stmt) == SQLITE_ROW { version = String(cString: sqlite3_column_text(stmt, 0)) }
        sqlite3_finalize(stmt)
        sqlite3_close(db)
        XCTAssertEqual(version, "10")
    }

    func testForgetWorkspaceDeletesItsGroups() {
        let store = StateStore(url: dbURL)
        store.saveTopology([window("w1", [tab("a", group: "g1")]),
                            window("w2", [tab("b", group: "g2")], workspace: "ws2")],
                           groups: [group("g1"), group("g2", workspace: "ws2")], forWorkspaces: nil)
        store.forgetWorkspace("ws2", scrollbackDir: nil)
        store.barrier()
        XCTAssertEqual(store.loadTabGroups().map(\.id), ["g1"])
    }

    func testForgetTabsDropsGroupsLeftEmpty() {
        let store = StateStore(url: dbURL)
        store.saveTopology([window("w1", [tab("a", group: "g1"), tab("b", group: "g2"), tab("c", group: "g2")])],
                           groups: [group("g1"), group("g2")], forWorkspaces: nil)
        store.forgetTabs(["a", "b"], scrollbackDir: nil)
        store.barrier()
        XCTAssertEqual(store.loadTabGroups().map(\.id), ["g2"], "g1 lost its only tab; g2 still has c")
    }

    func testForgetEverythingEmptiesTabGroups() {
        var store: StateStore? = StateStore(url: dbURL)
        store!.saveTopology([window("w1", [tab("a", group: "g1")])], groups: [group("g1")], forWorkspaces: nil)
        store!.barrier()
        store = nil
        StateStore.purgeAll(dbURL: dbURL, scrollbackDir: tempDir.appendingPathComponent("sb"))
        XCTAssertEqual(StateStore(url: dbURL).loadTabGroups(), [])
    }
}

extension TabGroupPersistenceTests {
    /// Task 5 review: the restore pipeline maps the saved focused tab by its
    /// saved id, so TabRestore must carry it.
    func testRestoredTabsCarryTheirSavedIds() {
        let store = StateStore(url: dbURL)
        store.saveTopology([WindowSnap(id: "w1", frame: "0,0,800,600", focusedTab: "c",
                                       tabs: [tab("a"), tab("b", group: "g1"), tab("c", group: "g1")])],
                           groups: [group("g1", collapsed: true)], forWorkspaces: nil)
        store.barrier()
        let win = store.loadState()[0]
        XCTAssertEqual(win.tabs.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(win.focusedTab, "c")
    }
}
