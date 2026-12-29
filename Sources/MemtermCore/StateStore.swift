import Foundation
import SQLite3

// FR-12/17: the durable description of the workspace. SQLite WAL (default
// location: ~/Library/Application Support/memterm/state.db — the base
// directory is injectable so tests run in temp dirs), one serial queue as the
// single writer, whole-topology transactional rewrites (the topology is tiny;
// rewriting it beats diffing it for correctness).

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// MARK: - Model

public indirect enum SplitNode: Equatable {
    case pane(String)
    case split(vertical: Bool, ratio: Double, first: SplitNode, second: SplitNode)

    public var paneIds: [String] {
        switch self {
        case .pane(let id): return [id]
        case .split(_, _, let a, let b): return a.paneIds + b.paneIds
        }
    }

    public func toJSONObject() -> Any {
        switch self {
        case .pane(let id):
            return ["pane": id]
        case .split(let vertical, let ratio, let a, let b):
            return ["vertical": vertical, "ratio": ratio,
                    "children": [a.toJSONObject(), b.toJSONObject()]]
        }
    }

    public static func from(jsonObject: Any) -> SplitNode? {
        guard let dict = jsonObject as? [String: Any] else { return nil }
        if let id = dict["pane"] as? String { return .pane(id) }
        guard let vertical = dict["vertical"] as? Bool,
              let ratio = dict["ratio"] as? Double,
              let children = dict["children"] as? [Any], children.count == 2,
              let a = from(jsonObject: children[0]),
              let b = from(jsonObject: children[1]) else { return nil }
        return .split(vertical: vertical, ratio: ratio, first: a, second: b)
    }
}

// FR-49: workspace entity — a named, colored group of tabs. `isParked` means
// closed-but-kept: the journal rows stay, the windows don't restore on launch.
// A non-parked workspace is "open" whether or not it is on screen right now.
public struct WorkspaceRow: Equatable {
    public var id: String
    public var name: String
    public var color: String  // "#rrggbb"
    public var ord: Int
    public var isParked: Bool
    /// The host this workspace lives on (nil: this Mac). Hosts sidebar 2026-12-07.
    public var hostEnrollmentId: String?

    public init(id: String, name: String, color: String, ord: Int, isParked: Bool, hostEnrollmentId: String? = nil) {
        self.id = id
        self.name = name
        self.color = color
        self.ord = ord
        self.isParked = isParked
        self.hostEnrollmentId = hostEnrollmentId
    }
}

public struct PaneSnap {
    public var id: String
    public var shell: String?
    public var cwd: String?
    public var cwdSource: String?

    public init(id: String, shell: String?, cwd: String?, cwdSource: String?) {
        self.id = id
        self.shell = shell
        self.cwd = cwd
        self.cwdSource = cwdSource
    }
}

public struct TabSnap {
    public var id: String
    public var title: String
    public var tree: SplitNode
    public var panes: [PaneSnap]
    /// Founder 2026-08-31: user-set tab color (hex like "#0a84ff"), nil = none.
    public var color: String?
    /// FR-67: the tab's group (schema v8), nil = ungrouped.
    public var groupId: String?

    public init(id: String, title: String, tree: SplitNode, panes: [PaneSnap],
                color: String? = nil, groupId: String? = nil) {
        self.id = id
        self.title = title
        self.tree = tree
        self.panes = panes
        self.color = color
        self.groupId = groupId
    }
}

public struct WindowSnap {
    public var id: String
    public var frame: String  // "x,y,w,h"
    public var focusedTab: String?
    public var tabs: [TabSnap]
    /// FR-49: every tab belongs to exactly one workspace; a window (tab
    /// group) is homogeneous, so the workspace hangs off the window snap.
    public var workspaceId: String
    /// Window role (schema v7): nil = a normal window, "dropdown" = the
    /// workspace's Quake-style panel (restored hidden; its frame comes from
    /// the [dropdown] config, not the journal).
    public var role: String?

    public init(id: String, frame: String, focusedTab: String?, tabs: [TabSnap],
                workspaceId: String = StateStore.defaultWorkspaceId, role: String? = nil) {
        self.id = id
        self.frame = frame
        self.focusedTab = focusedTab
        self.tabs = tabs
        self.workspaceId = workspaceId
        self.role = role
    }
}

public struct SnapshotRow: Equatable {
    public var exe: String
    public var argv: [String]
    public var adapter: String
    public var adapterState: [String: String]

    public init(exe: String, argv: [String], adapter: String, adapterState: [String: String]) {
        self.exe = exe
        self.argv = argv
        self.adapter = adapter
        self.adapterState = adapterState
    }
}

public struct PaneRestore {
    public var cwd: String?
    public var shell: String?
    public var snapshot: SnapshotRow?

    public init(cwd: String?, shell: String?, snapshot: SnapshotRow?) {
        self.cwd = cwd
        self.shell = shell
        self.snapshot = snapshot
    }
}

public struct TabRestore {
    public var title: String
    public var tree: SplitNode
    public var panes: [String: PaneRestore]
    public var color: String?
    /// FR-67: see TabSnap.groupId.
    public var groupId: String?
    /// The tab's journaled id. Live tabs get fresh ids each launch; this maps
    /// the window's saved focused tab onto the restored one.
    public var id: String?

    public init(title: String, tree: SplitNode, panes: [String: PaneRestore],
                color: String? = nil, groupId: String? = nil, id: String? = nil) {
        self.id = id
        self.title = title
        self.tree = tree
        self.panes = panes
        self.color = color
        self.groupId = groupId
    }
}

/// Per-device serial line settings (feature/serial UX): remembered at connect
/// time keyed by the port's stable identity, so replugging the same board
/// pre-fills the sheet with what worked last time.
public struct SerialProfileRow: Equatable {
    public var identity: String
    public var settings: String       // SerialSettings.compactString
    public var txLineEnding: String   // SerialLineEnding.rawValue
    public var localEcho: Bool
    public var lastPath: String
    public var label: String

    public init(identity: String, settings: String, txLineEnding: String,
                localEcho: Bool, lastPath: String, label: String) {
        self.identity = identity
        self.settings = settings
        self.txLineEnding = txLineEnding
        self.localEcho = localEcho
        self.lastPath = lastPath
        self.label = label
    }
}

public struct WindowRestore {
    public var frame: String?
    public var focusedTab: String?
    public var tabs: [TabRestore]
    /// See WindowSnap.role.
    public var role: String?

    public init(frame: String?, focusedTab: String?, tabs: [TabRestore], role: String? = nil) {
        self.frame = frame
        self.focusedTab = focusedTab
        self.tabs = tabs
        self.role = role
    }

    public static let dropdownRole = "dropdown"
    public var isDropdown: Bool { role == Self.dropdownRole }
    /// A workspace opened in its own window (founder ask 2026-12-08): it
    /// stays on screen beside the main window and switching leaves it alone.
    public static let ownWindowRole = "own-window"
    public var isOwnWindow: Bool { role == Self.ownWindowRole }

    /// Spec 2026-10-02 §7 (one-way journal migration): the drop-down is a
    /// presentation mode of the one window now, so restore never builds a
    /// separate panel. Rows from earlier builds that carry role "dropdown"
    /// fold their tabs into the first normal window, after its own tabs;
    /// that window keeps its frame and focus. With no normal window, the
    /// first panel row becomes the normal window, without its panel frame
    /// (panel geometry is not a resting window frame). Empty rows vanish.
    public static func mergingLegacyPanels(_ windows: [WindowRestore]) -> [WindowRestore] {
        let panelTabs = windows.filter(\.isDropdown).flatMap(\.tabs)
        var result = windows.filter { !$0.isDropdown && !$0.tabs.isEmpty }
        guard !panelTabs.isEmpty else { return result }
        if result.isEmpty {
            let focus = windows.first { $0.isDropdown && !$0.tabs.isEmpty }?.focusedTab
            return [WindowRestore(frame: nil, focusedTab: focus, tabs: panelTabs)]
        }
        result[0].tabs += panelTabs
        return result
    }
}

// MARK: - Archive (schema v6, founder-amended FR-56 2026-09-02)

/// Why a session left the live journal. Enumerates the REAL close funnel:
/// every user gesture (strip ✕, ⌘W, context-menu Close, close-pane, the
/// traffic-light close, and the last-tab close that auto-removes a
/// workspace) is `userClose`; a shell dying on its own (processTerminated,
/// `exit` typed included) is `shellExited`. Quit / switch / park teardown
/// never archives — those keep live rows exactly as before — and explicit
/// Forget gestures never archive either: they are TRUE deletion.
/// FR-68: one SSH host account enrolled on this Mac. `storeRoot` is the
/// remote directory holding the shared store; `storeId` is the store's UUID
/// once verified (nil until the first successful connect).
public struct HostEnrollmentRow: Equatable, Sendable {
    public var id: String
    public var label: String
    public var user: String
    public var hostname: String
    public var port: Int
    public var sshAlias: String?
    public var storeRoot: String
    public var storeId: String?
    public var reconnectPaused: Bool

    public init(id: String, label: String, user: String, hostname: String, port: Int, sshAlias: String?,
                storeRoot: String, storeId: String?, reconnectPaused: Bool) {
        self.id = id
        self.label = label
        self.user = user
        self.hostname = hostname
        self.port = port
        self.sshAlias = sshAlias
        self.storeRoot = storeRoot
        self.storeId = storeId
        self.reconnectPaused = reconnectPaused
    }
}

/// FR-69: this Mac's view of one shared workspace: the last revision the host
/// acknowledged, the cached record bytes, and a pending local change.
public struct HostWorkspaceSyncRow: Equatable, Sendable {
    public var hostWorkspaceId: String
    public var enrollmentId: String
    /// The local workspace showing it, nil while only listed (not opened).
    public var localWorkspaceId: String?
    public var ackedRevision: Int?
    public var ackedDigest: String?
    public var cachedRecord: Data?
    public var pendingChangeId: String?
    public var pendingDigest: String?
    public var pendingRecord: Data?

    /// Forgotten on this Mac: kept only so it isn't re-imported. Read-only:
    /// set by forgetHostWorkspaceLocally / forgetWorkspace.
    public internal(set) var forgotten: Bool = false

    public init(hostWorkspaceId: String, enrollmentId: String, localWorkspaceId: String?, ackedRevision: Int?,
                ackedDigest: String?, cachedRecord: Data?, pendingChangeId: String?, pendingDigest: String?,
                pendingRecord: Data?, forgotten: Bool = false) {
        self.forgotten = forgotten
        self.hostWorkspaceId = hostWorkspaceId
        self.enrollmentId = enrollmentId
        self.localWorkspaceId = localWorkspaceId
        self.ackedRevision = ackedRevision
        self.ackedDigest = ackedDigest
        self.cachedRecord = cachedRecord
        self.pendingChangeId = pendingChangeId
        self.pendingDigest = pendingDigest
        self.pendingRecord = pendingRecord
    }

    /// The input HostSync.reconcile needs.
    public var syncLocal: HostSyncLocal {
        let acked = ackedRevision.flatMap { r in ackedDigest.map { HostSyncRevision(revision: r, digest: $0) } }
        let pending = pendingChangeId.flatMap { c in pendingDigest.map { HostSyncPending(changeId: c, digest: $0) } }
        return HostSyncLocal(acked: acked, pending: pending)
    }
}

/// FR-68/69: host rows saved inside one saveTopology transaction.
public struct HostTopologyUpdate: Equatable, Sendable {
    public var slots: [HostPaneSlotRow]
    public var syncRows: [HostWorkspaceSyncRow]
    public init(slots: [HostPaneSlotRow], syncRows: [HostWorkspaceSyncRow]) {
        self.slots = slots
        self.syncRows = syncRows
    }
}

/// FR-68: a local pane that holds a remote slot.
public struct HostPaneSlotRow: Equatable, Sendable {
    public var paneId: String
    public var enrollmentId: String
    public var hostWorkspaceId: String
    public var slotId: String

    public init(paneId: String, enrollmentId: String, hostWorkspaceId: String, slotId: String) {
        self.paneId = paneId
        self.enrollmentId = enrollmentId
        self.hostWorkspaceId = hostWorkspaceId
        self.slotId = slotId
    }
}

public enum SessionCloseReason: String {
    case userClose = "user-close"
    case shellExited = "shell-exited"
}

/// One archived session: a pane's frozen identity at the moment it was
/// closed. Append-only; workspace name/color are denormalized so the card
/// stays meaningful after the live workspace row is gone (e.g. the
/// last-tab-close auto-remove).
public struct ArchivedSessionRow: Equatable {
    public var id: Int64
    public var paneId: String
    public var tabId: String
    public var workspaceId: String
    public var workspaceName: String
    public var workspaceColor: String
    public var openedAt: Int?
    public var closedAt: Int
    public var closeReason: String
    public var cwdLast: String?
    public var shell: String?
    public var adapter: String?
    public var adapterState: [String: String]
    public var bootSessionUUID: String?
    public var customTitle: String?
    public var tabColor: String?
    public var preview: String
}

// MARK: - Store

public final class StateStore {
    private var db: OpaquePointer?
    private let writer = DispatchQueue(label: "memterm.state-store")
    /// listWorkspaces() cache: menu validation calls it on every key-equivalent
    /// dispatch, and an uncached read would writer.sync behind queued scrollback
    /// file writes. Invalidated by every workspace mutation.
    private let cacheLock = NSLock()
    private var workspaceCache: [WorkspaceRow]?
    /// Statements run() executed (writer queue only) — the poll-journal tests
    /// count them to prove an idle tick runs none.
    private var statementsRun = 0
    /// What the poll journal last committed per pane (writer queue only):
    /// journalPollTick skips captures equal to these.
    private var journaledCwd: [String: (String, String)] = [:]
    private var journaledSnapshot: [String: PanePollSample.Snapshot] = [:]

    /// Stable id of the auto-created workspace (FR-49): single-context users
    /// never see the concept until they want it.
    public static let defaultWorkspaceId = "default"
    public static let defaultWorkspaceColor = "#8e8e93"
    /// Generation backups kept next to state.db (FR-17): state.db.gen-1..gen-N,
    /// rotated on each successful open, tried newest-first on a corrupt open.
    public static let generationCount = 3

    public init(url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        // FR-17: open + integrity-check; on failure, restore from the newest
        // passing generation; only with no usable generation degrade to empty.
        if !openAndVerify(url) {
            recoverFromGenerations(url)
        }
        guard db != nil else {
            NSLog("memterm: state store could not be opened or recovered at %@ — journaling disabled for this session", url.path)
            return
        }
        // The journal holds cwds, argv, and scrollback references: keep it
        // out of other local users' reach (NFR-10) — the directory is 0700,
        // the db itself 0600.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: url.path)
        // Rotate the pre-launch file to gen-1 BEFORE this session writes, so a
        // torn write mid-session can always fall back to last launch's state.
        rotateGenerations(url)
        exec("PRAGMA journal_mode = WAL")
        exec("PRAGMA synchronous = NORMAL")
        exec("""
        CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);
        CREATE TABLE IF NOT EXISTS workspaces (id TEXT PRIMARY KEY, name TEXT, color TEXT,
                                               ord INTEGER, is_parked INTEGER DEFAULT 0);
        CREATE TABLE IF NOT EXISTS windows (id TEXT PRIMARY KEY, frame TEXT, ord INTEGER,
                                            focused_tab TEXT, workspace_id TEXT,
                                            updated_at INTEGER);
        CREATE TABLE IF NOT EXISTS tabs (id TEXT PRIMARY KEY, window_id TEXT, ord INTEGER,
                                         title TEXT, split_tree TEXT, workspace_id TEXT,
                                         updated_at INTEGER);
        CREATE TABLE IF NOT EXISTS panes (id TEXT PRIMARY KEY, tab_id TEXT, shell TEXT,
                                          cwd TEXT, cwd_source TEXT, updated_at INTEGER);
        CREATE TABLE IF NOT EXISTS pane_snapshot (pane_id TEXT PRIMARY KEY, exe TEXT,
                                                  argv TEXT, pid INTEGER, proc_start INTEGER,
                                                  adapter TEXT, adapter_state TEXT,
                                                  updated_at INTEGER);
        CREATE TABLE IF NOT EXISTS serial_profiles (identity TEXT PRIMARY KEY,
                                                    settings TEXT, tx TEXT,
                                                    local_echo INTEGER,
                                                    last_path TEXT, label TEXT,
                                                    updated_at INTEGER);
        """)
        migrateSchema()
    }

    /// Opens `url` and runs PRAGMA quick_check; on any failure the connection
    /// is closed and db stays nil. A 2 s busy timeout keeps a second
    /// connection's write lock from silently failing statements (SQLITE_BUSY
    /// used to be swallowed, degrading transactions to autocommit soup).
    private func openAndVerify(_ url: URL) -> Bool {
        guard sqlite3_open_v2(url.path, &db,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                              nil) == SQLITE_OK, db != nil else {
            closeDB()
            return false
        }
        sqlite3_busy_timeout(db, 2000)
        var ok = false
        query("PRAGMA quick_check", []) { stmt in
            if column(stmt, 0) == "ok" { ok = true }
        }
        if !ok { closeDB() }
        return ok
    }

    private func closeDB() {
        if db != nil { sqlite3_close(db) }
        db = nil
    }

    private static func generationURL(_ url: URL, _ n: Int) -> URL {
        URL(fileURLWithPath: url.path + ".gen-\(n)")
    }

    /// Restore-from-last-known-good (FR-17): the corrupt file is moved aside
    /// and generations are tried newest-first; each candidate must itself pass
    /// quick_check before being adopted.
    private func recoverFromGenerations(_ url: URL) {
        let fm = FileManager.default
        let corrupt = URL(fileURLWithPath: url.path + ".corrupt")
        try? fm.removeItem(at: corrupt)
        try? fm.moveItem(at: url, to: corrupt)
        for sidecar in ["-wal", "-shm"] {
            try? fm.removeItem(at: URL(fileURLWithPath: url.path + sidecar))
        }
        for n in 1...Self.generationCount {
            let gen = Self.generationURL(url, n)
            guard fm.fileExists(atPath: gen.path) else { continue }
            try? fm.removeItem(at: url)
            guard (try? fm.copyItem(at: gen, to: url)) != nil else { continue }
            if openAndVerify(url) {
                NSLog("memterm: state.db was corrupt — restored from generation %d", n)
                return
            }
        }
        try? fm.removeItem(at: url)
        _ = openAndVerify(url)  // fresh empty store (still better than no store)
        if db != nil {
            NSLog("memterm: state.db was corrupt and no generation was usable — starting empty")
        }
    }

    /// On each successful open, the pre-launch file becomes gen-1 (older
    /// generations shift down, keep `generationCount`). WAL contents are
    /// checkpointed into the main file first so the copy is self-contained.
    private func rotateGenerations(_ url: URL) {
        exec("PRAGMA wal_checkpoint(TRUNCATE)")
        let fm = FileManager.default
        try? fm.removeItem(at: Self.generationURL(url, Self.generationCount))
        for n in stride(from: Self.generationCount - 1, through: 1, by: -1) {
            let from = Self.generationURL(url, n)
            guard fm.fileExists(atPath: from.path) else { continue }
            try? fm.moveItem(at: from, to: Self.generationURL(url, n + 1))
        }
        let gen1 = Self.generationURL(url, 1)
        try? fm.copyItem(at: url, to: gen1)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: gen1.path)
    }

    /// v1 → v2 (Group G): tabs/windows gain workspace_id, a "Default" workspace
    /// is auto-created, and existing rows are adopted into it in place —
    /// existing users' state must survive the upgrade. Idempotent; on a
    /// degraded (corrupt) open every statement no-ops.
    private func migrateSchema() {
        if !columnExists("tabs", "workspace_id") {
            exec("ALTER TABLE tabs ADD COLUMN workspace_id TEXT")
        }
        if !columnExists("windows", "workspace_id") {
            exec("ALTER TABLE windows ADD COLUMN workspace_id TEXT")
        }
        // v2 → v3: pane_snapshot gains proc_start (FR-14 PID-reuse guard).
        if !columnExists("pane_snapshot", "proc_start") {
            exec("ALTER TABLE pane_snapshot ADD COLUMN proc_start INTEGER")
        }
        // v3 → v4: tabs gain a user-set color (founder: right-click tab colors).
        if !columnExists("tabs", "color") {
            exec("ALTER TABLE tabs ADD COLUMN color TEXT")
        }
        run("""
            INSERT INTO workspaces (id, name, color, ord, is_parked)
            SELECT ?, 'Default', ?, 0, 0
            WHERE NOT EXISTS (SELECT 1 FROM workspaces)
            """, [.text(Self.defaultWorkspaceId), .text(Self.defaultWorkspaceColor)])
        // Orphan tabs/windows (pre-workspace rows, or rows whose workspace was
        // lost) are adopted by the first workspace, never dropped.
        var adopter: String?
        query("SELECT id FROM workspaces ORDER BY ord LIMIT 1", []) { stmt in
            adopter = column(stmt, 0)
        }
        if let adopter {
            for table in ["tabs", "windows"] {
                run("""
                    UPDATE \(table) SET workspace_id = ?
                    WHERE workspace_id IS NULL
                       OR workspace_id NOT IN (SELECT id FROM workspaces)
                    """, [.text(adopter)])
            }
        }
        // v4 → v5: serial_profiles (feature/serial UX — per-device remembered
        // line settings, keyed by the port's stable identity). New table only,
        // created in the init exec above; nothing to migrate in place.
        //
        // v5 → v6 (founder-amended FR-56, approved 2026-09-02): the archive.
        // Closing a tab ARCHIVES its scrollback + per-tab history instead of
        // deleting bytes. `sessions` is the append-only archive journal (one
        // row per closed pane), `session_fts` an FTS5 index over the pane's
        // command text (from its .hist file; scrollback is deliberately NOT
        // indexed — commands are the search key, scrollback stays a frozen
        // file read on demand). In-place, idempotent, lossless: no existing
        // v5 row is touched. There is deliberately no
        // "workspace-forgotten-survivor" close_reason: the last-tab-close
        // workspace auto-remove is a user close (the tab archived as
        // user-close before the empty workspace's live row goes), and an
        // EXPLICIT Forget Workspace deletes its archive scope outright.
        exec("""
        CREATE TABLE IF NOT EXISTS sessions (
            id INTEGER PRIMARY KEY,
            pane_id TEXT, tab_id TEXT, workspace_id TEXT,
            workspace_name TEXT, workspace_color TEXT,
            opened_at INTEGER, closed_at INTEGER,
            close_reason TEXT,
            cwd_last TEXT, shell TEXT,
            adapter TEXT, adapter_state TEXT,
            boot_session_uuid TEXT,
            custom_title TEXT, tab_color TEXT,
            preview TEXT);
        """)
        exec("CREATE VIRTUAL TABLE IF NOT EXISTS session_fts USING fts5(session_id UNINDEXED, commands)")
        // v6 → v7 (Quake-style drop-down, 2026-09-09): windows gain a role
        // so the drop-down panel restores AS a panel (hidden, config-placed),
        // never as a plain window. Additive; NULL = normal window.
        if !columnExists("windows", "role") {
            exec("ALTER TABLE windows ADD COLUMN role TEXT")
        }
        // v7 → v8 (FR-67 tab groups, 2026-11-30): a group table and each
        // tab's group. Additive; NULL group_id = an ungrouped tab, so a v7
        // journal restores exactly as before.
        exec("""
        CREATE TABLE IF NOT EXISTS tab_groups (id TEXT PRIMARY KEY, workspace_id TEXT, name TEXT,
                                               color TEXT, collapsed INTEGER, updated_at INTEGER);
        """)
        if !columnExists("tabs", "group_id") {
            exec("ALTER TABLE tabs ADD COLUMN group_id TEXT")
        }
        // v8 → v9 (FR-68/69 Hosts, 2026-12-04): host enrollments, the
        // shared-workspace sync state per enrollment, and which local pane
        // holds which remote slot. New tables only; existing panes stay
        // unmanaged, so a v8 journal restores exactly as before.
        exec("""
        CREATE TABLE IF NOT EXISTS host_enrollments (id TEXT PRIMARY KEY, label TEXT, user TEXT,
                                                     hostname TEXT, port INTEGER, ssh_alias TEXT,
                                                     store_root TEXT, store_id TEXT,
                                                     reconnect_paused INTEGER, ord INTEGER,
                                                     updated_at INTEGER);
        CREATE TABLE IF NOT EXISTS host_workspace_sync (enrollment_id TEXT, host_workspace_id TEXT,
                                                        local_workspace_id TEXT,
                                                        acked_revision INTEGER, acked_digest TEXT,
                                                        cached_record BLOB, pending_change_id TEXT,
                                                        pending_digest TEXT, pending_record BLOB,
                                                        forgotten INTEGER DEFAULT 0, updated_at INTEGER,
                                                        PRIMARY KEY (enrollment_id, host_workspace_id));
        CREATE TABLE IF NOT EXISTS host_pane_slots (pane_id TEXT PRIMARY KEY, enrollment_id TEXT,
                                                    host_workspace_id TEXT, slot_id TEXT);
        CREATE TABLE IF NOT EXISTS host_pane_agents (pane_id TEXT PRIMARY KEY, agent TEXT);
        CREATE TABLE IF NOT EXISTS host_closed_sessions (session_id TEXT PRIMARY KEY, enrollment_id TEXT,
                                                         closed_at INTEGER);
        """)
        // v9 → v10 (Hosts sidebar, 2026-12-07): each workspace belongs to
        // this Mac (NULL) or one enrolled host.
        if !columnExists("workspaces", "host_enrollment_id") {
            exec("ALTER TABLE workspaces ADD COLUMN host_enrollment_id TEXT")
        }
        run("INSERT OR REPLACE INTO meta (key, value) VALUES ('schema_version', '10')")
    }

    private func columnExists(_ table: String, _ name: String) -> Bool {
        var found = false
        query("PRAGMA table_info(\(table))", []) { stmt in
            if column(stmt, 1) == name { found = true }
        }
        return found
    }

    deinit {
        sqlite3_close(db)
    }

    private func invalidateWorkspaceCache() {
        cacheLock.lock()
        workspaceCache = nil
        cacheLock.unlock()
    }

    // MARK: Meta

    public func setMeta(_ key: String, _ value: String) {
        writer.async { [self] in
            run("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", [.text(key), .text(value)])
        }
    }

    public func getMeta(_ key: String) -> String? {
        writer.sync {
            var result: String?
            query("SELECT value FROM meta WHERE key = ?", [.text(key)]) { stmt in
                result = column(stmt, 0)
            }
            return result
        }
    }

    // MARK: Workspaces (FR-49/50/51)

    public func listWorkspaces() -> [WorkspaceRow] {
        cacheLock.lock()
        if let cached = workspaceCache {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()
        let rows: [WorkspaceRow] = writer.sync {
            var rows: [WorkspaceRow] = []
            query("SELECT id, name, color, ord, is_parked, host_enrollment_id FROM workspaces ORDER BY ord", []) { stmt in
                guard let id = column(stmt, 0) else { return }
                rows.append(WorkspaceRow(id: id,
                                         name: column(stmt, 1) ?? "",
                                         color: column(stmt, 2) ?? Self.defaultWorkspaceColor,
                                         ord: Int(sqlite3_column_int64(stmt, 3)),
                                         isParked: sqlite3_column_int64(stmt, 4) != 0,
                                         hostEnrollmentId: column(stmt, 5)))
            }
            return rows
        }
        cacheLock.lock()
        workspaceCache = rows
        cacheLock.unlock()
        return rows
    }

    /// Appends the workspace at the end of the switcher order. Returns the id.
    @discardableResult
    public func createWorkspace(id: String = UUID().uuidString, name: String,
                                color: String, hostEnrollmentId: String? = nil) -> String {
        writer.async { [self] in
            run("""
                INSERT OR REPLACE INTO workspaces (id, name, color, ord, is_parked, host_enrollment_id)
                VALUES (?,?,?,(SELECT COALESCE(MAX(ord) + 1, 0) FROM workspaces),0,?)
                """, [.text(id), .text(name), .text(color), .textOrNull(hostEnrollmentId)])
        }
        invalidateWorkspaceCache()
        return id
    }

    /// Puts the listed workspaces first, in that order (a drag in the
    /// switcher); any not listed keep their relative order after them.
    public func reorderWorkspaces(_ ids: [String]) {
        writer.async { [self] in
            var current: [String] = []
            query("SELECT id FROM workspaces ORDER BY ord", []) { stmt in
                if let id = column(stmt, 0) { current.append(id) }
            }
            let listed = ids.filter(current.contains)
            let order = listed + current.filter { !listed.contains($0) }
            inTransaction {
                for (index, id) in order.enumerated()
                where run("UPDATE workspaces SET ord = ? WHERE id = ?", [.int(index), .text(id)]) != SQLITE_OK {
                    return false
                }
                return true
            }
        }
        invalidateWorkspaceCache()
    }

    public func renameWorkspace(_ id: String, name: String) {
        writer.async { [self] in
            run("UPDATE workspaces SET name = ? WHERE id = ?", [.text(name), .text(id)])
        }
        invalidateWorkspaceCache()
    }

    public func recolorWorkspace(_ id: String, color: String) {
        writer.async { [self] in
            run("UPDATE workspaces SET color = ? WHERE id = ?", [.text(color), .text(id)])
        }
        invalidateWorkspaceCache()
    }

    /// Parked = closed-but-kept (FR-51): rows stay, launch restore skips it.
    public func setWorkspaceParked(_ id: String, parked: Bool) {
        writer.async { [self] in
            run("UPDATE workspaces SET is_parked = ? WHERE id = ?",
                [.int(parked ? 1 : 0), .text(id)])
        }
        invalidateWorkspaceCache()
    }

    /// Removes one pane's on-disk byte trail: its scrollback file and (FR-56/57
    /// for the per-tab shell history) its .hist file plus the freeze-before-trim
    /// sidecar. All live under the state dir and all die with the same forget
    /// gestures.
    private static func removePaneFiles(_ paneId: String, scrollbackDir: URL?,
                                        historyDir: URL?) {
        if let scrollbackDir {
            try? FileManager.default.removeItem(
                at: ScrollbackText.fileURL(dir: scrollbackDir, paneId: paneId))
        }
        if let historyDir {
            try? FileManager.default.removeItem(
                at: ShellIntegration.histFileURL(dir: historyDir, paneId: paneId))
            try? FileManager.default.removeItem(
                at: ShellIntegration.histTrimSidecarURL(dir: historyDir, paneId: paneId))
        }
    }

    /// FR-50/57 "forget": purges the workspace's journal rows AND its panes'
    /// scrollback + shell-history files on disk — forgetting deletes bytes,
    /// not just the index. Files are removed only after the row purge COMMITs,
    /// so a failed transaction never leaves rows pointing at deleted files.
    /// `archiveDir` non-nil = the founder-amended FR-56 EXPLICIT-forget scope:
    /// the workspace's ARCHIVED sessions (rows, FTS entries, frozen files)
    /// die with its live rows. nil keeps the archive — the last-tab-close
    /// auto-remove path, where the just-archived tab is the survivor the
    /// archive exists for.
    public func forgetWorkspace(_ id: String, scrollbackDir: URL?, historyDir: URL? = nil,
                                archiveDir: URL? = nil) {
        writer.async { [self] in
            forgetPollJournal()  // rewrites panes / pane_snapshot rows
            var paneIds: [String] = []
            if scrollbackDir != nil || historyDir != nil {
                query("""
                      SELECT p.id FROM panes p JOIN tabs t ON p.tab_id = t.id
                      WHERE t.workspace_id = ?
                      """, [.text(id)]) { stmt in
                    if let paneId = column(stmt, 0) { paneIds.append(paneId) }
                }
            }
            if let archiveDir {
                deleteArchivedRows(whereSQL: "workspace_id = ?", binds: [.text(id)],
                                   archiveDir: archiveDir)
            }
            let committed = inTransaction {
                var ok = true
                ok = run("""
                    DELETE FROM pane_snapshot WHERE pane_id IN
                      (SELECT p.id FROM panes p JOIN tabs t ON p.tab_id = t.id
                       WHERE t.workspace_id = ?)
                    """, [.text(id)]) == SQLITE_OK && ok
                ok = run("DELETE FROM panes WHERE tab_id IN (SELECT id FROM tabs WHERE workspace_id = ?)",
                         [.text(id)]) == SQLITE_OK && ok
                ok = run("DELETE FROM tabs WHERE workspace_id = ?", [.text(id)]) == SQLITE_OK && ok
                ok = run("DELETE FROM windows WHERE workspace_id = ?", [.text(id)]) == SQLITE_OK && ok
                ok = run("DELETE FROM tab_groups WHERE workspace_id = ?", [.text(id)]) == SQLITE_OK && ok
                ok = run("DELETE FROM workspaces WHERE id = ?", [.text(id)]) == SQLITE_OK && ok
                ok = pruneHostPanes() && ok
                // FR-57 on this Mac: its cached/pending host copy goes too, and
                // a marker stops it being re-imported automatically.
                ok = run(Self.forgetHostSyncSQL(where: "local_workspace_id = ?"), [.text(id)]) == SQLITE_OK && ok
                return ok
            }
            if committed {
                for paneId in paneIds {
                    Self.removePaneFiles(paneId, scrollbackDir: scrollbackDir,
                                         historyDir: historyDir)
                }
            }
        }
        invalidateWorkspaceCache()
    }

    // MARK: Archive (schema v6 — close = archive, founder-amended FR-56)

    /// On-disk home of one archived session's frozen files:
    /// <archiveDir>/<session-rowid>/{scrollback.txt, history.hist,
    /// history-trimmed.hist}. Files are MOVED here at close (cheap rename,
    /// never a copy); NFR-10 perms (0700 dir / 0600 files) are re-asserted
    /// on every move.
    public static func archiveSessionDir(_ archiveDir: URL, id: Int64) -> URL {
        archiveDir.appendingPathComponent(String(id), isDirectory: true)
    }

    /// Archives every pane of `tabIds` (one sessions row per pane), then
    /// cleans the live rows exactly as forgetTabs did: pane snapshots, panes,
    /// tabs, and any window row left with no tabs. The closed tab must never
    /// RESTORE — but its bytes now live on in the archive instead of dying.
    /// `openedAt` carries per-pane open timestamps when the caller knows them
    /// (the live PaneView's creation time); panes closed before their first
    /// topology capture have no row and archive nothing (the orphan sweep
    /// collects any stray files).
    public func archiveTabs(_ tabIds: [String], closeReason: SessionCloseReason,
                            scrollbackDir: URL?, historyDir: URL?, archiveDir: URL,
                            openedAt: [String: Int] = [:]) {
        guard !tabIds.isEmpty else { return }
        writer.async { [self] in
            let marks = Array(repeating: "?", count: tabIds.count).joined(separator: ",")
            let binds = tabIds.map { Bind.text($0) }
            var paneIds: [String] = []
            query("SELECT id FROM panes WHERE tab_id IN (\(marks))", binds) { stmt in
                if let paneId = column(stmt, 0) { paneIds.append(paneId) }
            }
            performArchive(paneIds: paneIds, alsoDeleteTabs: tabIds,
                           closeReason: closeReason, scrollbackDir: scrollbackDir,
                           historyDir: historyDir, archiveDir: archiveDir,
                           openedAt: openedAt)
        }
    }

    /// Archives exactly these panes (a pane closed inside a still-open tab —
    /// ⌘⇧W / context-menu Close Pane / its shell exiting) and cleans their
    /// live rows as forgetPanes did. The tab row stays: the tab is still open.
    public func archivePanes(_ paneIds: [String], closeReason: SessionCloseReason,
                             scrollbackDir: URL?, historyDir: URL?, archiveDir: URL,
                             openedAt: [String: Int] = [:]) {
        guard !paneIds.isEmpty else { return }
        writer.async { [self] in
            performArchive(paneIds: paneIds, alsoDeleteTabs: [],
                           closeReason: closeReason, scrollbackDir: scrollbackDir,
                           historyDir: historyDir, archiveDir: archiveDir,
                           openedAt: openedAt)
        }
    }

    /// Writer-queue worker: reads each pane's live rows (pane + tab +
    /// workspace join, snapshot, boot uuid) and its command history, inserts
    /// the sessions + FTS rows and deletes the live rows in ONE transaction,
    /// then MOVES the pane's files into <archive>/<rowid>/ — moves happen
    /// only after COMMIT, so a failed transaction never strands files, and a
    /// crash between commit and move leaves files the orphan sweep can see.
    private func performArchive(paneIds: [String], alsoDeleteTabs: [String],
                                closeReason: SessionCloseReason,
                                scrollbackDir: URL?, historyDir: URL?,
                                archiveDir: URL, openedAt: [String: Int]) {
        guard db != nil else { return }
        forgetPollJournal()  // deletes panes / pane_snapshot rows
        let now = Int(Date().timeIntervalSince1970)
        var bootUUID: String?
        query("SELECT value FROM meta WHERE key = 'boot_session_uuid'", []) { stmt in
            bootUUID = column(stmt, 0)
        }

        struct Doomed {
            var paneId: String
            var tabId: String
            var workspaceId: String
            var workspaceName: String
            var workspaceColor: String
            var cwd: String?
            var shell: String?
            var customTitle: String?
            var tabColor: String?
            var adapter: String?
            var adapterState: String?
            var commands: String
            var preview: String
        }
        var doomed: [Doomed] = []
        for paneId in paneIds {
            var row: Doomed?
            query("""
                  SELECT p.tab_id, p.shell, p.cwd, t.workspace_id, t.title, t.color,
                         w.name, w.color
                  FROM panes p
                  LEFT JOIN tabs t ON p.tab_id = t.id
                  LEFT JOIN workspaces w ON t.workspace_id = w.id
                  WHERE p.id = ?
                  """, [.text(paneId)]) { stmt in
                row = Doomed(paneId: paneId,
                             tabId: column(stmt, 0) ?? "",
                             workspaceId: column(stmt, 3) ?? Self.defaultWorkspaceId,
                             workspaceName: column(stmt, 6) ?? "",
                             workspaceColor: column(stmt, 7) ?? Self.defaultWorkspaceColor,
                             cwd: column(stmt, 2),
                             shell: column(stmt, 1),
                             customTitle: column(stmt, 4),
                             tabColor: column(stmt, 5),
                             adapter: nil, adapterState: nil,
                             commands: "", preview: "")
            }
            guard var d = row else { continue }  // never captured: nothing to archive
            query("SELECT adapter, adapter_state FROM pane_snapshot WHERE pane_id = ?",
                  [.text(paneId)]) { stmt in
                d.adapter = column(stmt, 0)
                d.adapterState = column(stmt, 1)
            }
            // Command text for FTS + the card preview, from the pane's .hist
            // (freeze-before-trim sidecar first, so rolled-out lines search
            // too). Extended-history prefixes are stripped for the index.
            if let historyDir {
                var lines: [String] = []
                for url in [ShellIntegration.histTrimSidecarURL(dir: historyDir, paneId: paneId),
                            ShellIntegration.histFileURL(dir: historyDir, paneId: paneId)] {
                    if let text = try? String(contentsOf: url, encoding: .utf8) {
                        lines.append(contentsOf: text.split(separator: "\n").map(String.init))
                    }
                }
                let commands = lines.compactMap { ShellIntegration.commandText(historyLine: $0) }
                d.commands = commands.joined(separator: "\n")
                d.preview = commands.last ?? ""
            }
            if d.preview.isEmpty { d.preview = d.cwd ?? "" }
            doomed.append(d)
        }

        var movedIds: [(id: Int64, paneId: String)] = []
        let committed = inTransaction {
            var ok = true
            for d in doomed {
                ok = run("""
                    INSERT INTO sessions (pane_id, tab_id, workspace_id, workspace_name,
                        workspace_color, opened_at, closed_at, close_reason, cwd_last,
                        shell, adapter, adapter_state, boot_session_uuid, custom_title,
                        tab_color, preview)
                    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    """, [.text(d.paneId), .text(d.tabId), .text(d.workspaceId),
                          .text(d.workspaceName), .text(d.workspaceColor),
                          openedAt[d.paneId].map(Bind.int) ?? .textOrNull(nil),
                          .int(now), .text(closeReason.rawValue),
                          .textOrNull(d.cwd), .textOrNull(d.shell),
                          .textOrNull(d.adapter), .textOrNull(d.adapterState),
                          .textOrNull(bootUUID), .textOrNull(d.customTitle),
                          .textOrNull(d.tabColor), .text(d.preview)]) == SQLITE_OK && ok
                let rowid = sqlite3_last_insert_rowid(db)
                movedIds.append((rowid, d.paneId))
                if !d.commands.isEmpty {
                    ok = run("INSERT INTO session_fts (session_id, commands) VALUES (?, ?)",
                             [.int(Int(rowid)), .text(d.commands)]) == SQLITE_OK && ok
                }
            }
            // Live-row cleanup, exactly forgetPanes/forgetTabs' shape.
            let paneMarks = Array(repeating: "?", count: paneIds.count).joined(separator: ",")
            let paneBinds = paneIds.map { Bind.text($0) }
            ok = run("DELETE FROM pane_snapshot WHERE pane_id IN (\(paneMarks))", paneBinds) == SQLITE_OK && ok
            ok = run("DELETE FROM panes WHERE id IN (\(paneMarks))", paneBinds) == SQLITE_OK && ok
            ok = pruneHostPanes() && ok
            if !alsoDeleteTabs.isEmpty {
                let tabMarks = Array(repeating: "?", count: alsoDeleteTabs.count).joined(separator: ",")
                let tabBinds = alsoDeleteTabs.map { Bind.text($0) }
                ok = run("DELETE FROM tabs WHERE id IN (\(tabMarks))", tabBinds) == SQLITE_OK && ok
                ok = run("DELETE FROM windows WHERE id NOT IN (SELECT DISTINCT window_id FROM tabs)") == SQLITE_OK && ok
                ok = run(Self.deleteEmptyTabGroupsSQL) == SQLITE_OK && ok
            }
            return ok
        }
        guard committed else { return }

        let fm = FileManager.default
        for (id, paneId) in movedIds {
            let dir = Self.archiveSessionDir(archiveDir, id: id)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
            var moves: [(URL, String)] = []
            if let scrollbackDir {
                moves.append((ScrollbackText.fileURL(dir: scrollbackDir, paneId: paneId),
                              "scrollback.txt"))
            }
            if let historyDir {
                moves.append((ShellIntegration.histFileURL(dir: historyDir, paneId: paneId),
                              "history.hist"))
                moves.append((ShellIntegration.histTrimSidecarURL(dir: historyDir, paneId: paneId),
                              "history-trimmed.hist"))
            }
            for (from, name) in moves where fm.fileExists(atPath: from.path) {
                let to = dir.appendingPathComponent(name)
                try? fm.removeItem(at: to)
                try? fm.moveItem(at: from, to: to)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: to.path)
            }
        }
    }

    // MARK: Archive reads (timeline / kit surface)

    private func archivedSessionRow(_ stmt: OpaquePointer) -> ArchivedSessionRow? {
        let id = sqlite3_column_int64(stmt, 0)
        guard id > 0 else { return nil }
        let openedAt = sqlite3_column_type(stmt, 6) == SQLITE_NULL
            ? nil : Int(sqlite3_column_int64(stmt, 6))
        let state = (jsonObject(column(stmt, 12)) as? [String: String]) ?? [:]
        return ArchivedSessionRow(
            id: id,
            paneId: column(stmt, 1) ?? "",
            tabId: column(stmt, 2) ?? "",
            workspaceId: column(stmt, 3) ?? "",
            workspaceName: column(stmt, 4) ?? "",
            workspaceColor: column(stmt, 5) ?? "",
            openedAt: openedAt,
            closedAt: Int(sqlite3_column_int64(stmt, 7)),
            closeReason: column(stmt, 8) ?? "",
            cwdLast: column(stmt, 9),
            shell: column(stmt, 10),
            adapter: column(stmt, 11),
            adapterState: state,
            bootSessionUUID: column(stmt, 13),
            customTitle: column(stmt, 14),
            tabColor: column(stmt, 15),
            preview: column(stmt, 16) ?? "")
    }

    private static let sessionColumns = """
        id, pane_id, tab_id, workspace_id, workspace_name, workspace_color,
        opened_at, closed_at, close_reason, cwd_last, shell, adapter,
        adapter_state, boot_session_uuid, custom_title, tab_color, preview
        """

    /// Newest-closed first.
    public func archivedSessions(limit: Int = 50) -> [ArchivedSessionRow] {
        writer.sync {
            var rows: [ArchivedSessionRow] = []
            query("SELECT \(Self.sessionColumns) FROM sessions ORDER BY closed_at DESC, id DESC LIMIT ?",
                  [.int(max(0, limit))]) { stmt in
                if let row = archivedSessionRow(stmt) { rows.append(row) }
            }
            return rows
        }
    }

    public func archivedSession(id: Int64) -> ArchivedSessionRow? {
        writer.sync {
            var row: ArchivedSessionRow?
            query("SELECT \(Self.sessionColumns) FROM sessions WHERE id = ?",
                  [.int(Int(id))]) { stmt in
                row = archivedSessionRow(stmt)
            }
            return row
        }
    }

    public func archivedSessionCount() -> Int {
        writer.sync {
            var n = 0
            query("SELECT COUNT(*) FROM sessions", []) { stmt in
                n = Int(sqlite3_column_int64(stmt, 0))
            }
            return n
        }
    }

    /// FTS5 search over archived command text. User text is tokenized and
    /// each token double-quoted (implicit AND), so raw FTS syntax (`NEAR`,
    /// `*`, unbalanced quotes) can never make the query throw.
    public func searchArchivedSessions(_ text: String, limit: Int = 50) -> [ArchivedSessionRow] {
        // Tokens with no letter/digit ("*", "--") would tokenize to an empty
        // phrase inside the quotes; drop them rather than risk FTS syntax.
        let tokens = text.split(whereSeparator: { $0.isWhitespace || $0 == "\"" })
            .filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
        guard !tokens.isEmpty else { return [] }
        let match = tokens.map { "\"\($0)\"" }.joined(separator: " ")
        return writer.sync {
            var rows: [ArchivedSessionRow] = []
            query("""
                  SELECT \(Self.sessionColumns) FROM sessions
                  WHERE id IN (SELECT session_id FROM session_fts WHERE session_fts MATCH ?)
                  ORDER BY closed_at DESC, id DESC LIMIT ?
                  """, [.text(match), .int(max(0, limit))]) { stmt in
                if let row = archivedSessionRow(stmt) { rows.append(row) }
            }
            return rows
        }
    }

    /// The frozen scrollback text for one archived session, read from its
    /// archive dir — nil when the session doesn't exist or wrote none. The
    /// row is verified first so a fabricated id can never read outside a
    /// session dir (ids are integers by type; this is belt and suspenders).
    public func archivedScrollbackText(id: Int64, archiveDir: URL) -> String? {
        guard archivedSession(id: id) != nil else { return nil }
        let url = Self.archiveSessionDir(archiveDir, id: id)
            .appendingPathComponent("scrollback.txt")
        return try? String(contentsOf: url, encoding: .utf8)
    }

    // MARK: Archive deletion (the ONLY paths that delete archived bytes)

    /// Writer-queue core: deletes the sessions rows matching `whereSQL`,
    /// their FTS rows, and their archive dirs (dirs after COMMIT).
    private func deleteArchivedRows(whereSQL: String, binds: [Bind], archiveDir: URL) {
        guard db != nil else { return }
        var ids: [Int64] = []
        query("SELECT id FROM sessions WHERE \(whereSQL)", binds) { stmt in
            ids.append(sqlite3_column_int64(stmt, 0))
        }
        guard !ids.isEmpty else { return }
        let committed = inTransaction {
            var ok = true
            ok = run("DELETE FROM session_fts WHERE session_id IN (SELECT id FROM sessions WHERE \(whereSQL))",
                     binds) == SQLITE_OK && ok
            ok = run("DELETE FROM sessions WHERE \(whereSQL)", binds) == SQLITE_OK && ok
            return ok
        }
        if committed {
            for id in ids {
                try? FileManager.default.removeItem(
                    at: Self.archiveSessionDir(archiveDir, id: id))
            }
        }
    }

    /// Per-card Forget (the timeline / kit requestForget path): TRUE
    /// deletion of one archived session — row, FTS entry, and frozen files.
    public func deleteArchivedSession(id: Int64, archiveDir: URL) {
        writer.async { [self] in
            deleteArchivedRows(whereSQL: "id = ?", binds: [.int(Int(id))],
                               archiveDir: archiveDir)
        }
    }

    /// Retention (Settings ▸ Memory): archived sessions older than
    /// `maxAgeDays` are TRUE-deleted at launch. `maxAgeDays <= 0` keeps
    /// everything forever.
    public func enforceArchiveRetention(maxAgeDays: Int, archiveDir: URL) {
        guard maxAgeDays > 0 else { return }
        let cutoff = Int(Date().timeIntervalSince1970) - maxAgeDays * 86_400
        writer.async { [self] in
            deleteArchivedRows(whereSQL: "closed_at < ?", binds: [.int(cutoff)],
                               archiveDir: archiveDir)
        }
    }

    // MARK: Forget (FR-56/57: close = throw it away; kill memories at every granularity)

    /// FR-56/57: purges the journal rows AND scrollback + shell-history files
    /// for exactly these panes. Used both by "Forget Pane Memory" (pane stays
    /// open — the next capture starts a fresh trail) and by user-initiated
    /// pane closes (the pane must never restore). Files are removed only
    /// after the row purge COMMITs, mirroring forgetWorkspace.
    /// `archiveDir` non-nil (the EXPLICIT gesture) also TRUE-deletes any
    /// archived sessions of these panes; nil leaves the archive alone.
    public func forgetPanes(_ paneIds: [String], scrollbackDir: URL?, historyDir: URL? = nil,
                            archiveDir: URL? = nil) {
        guard !paneIds.isEmpty else { return }
        writer.async { [self] in
            forgetPollJournal()  // rewrites panes / pane_snapshot rows
            let marks = Array(repeating: "?", count: paneIds.count).joined(separator: ",")
            let binds = paneIds.map { Bind.text($0) }
            if let archiveDir {
                deleteArchivedRows(whereSQL: "pane_id IN (\(marks))", binds: binds,
                                   archiveDir: archiveDir)
            }
            let committed = inTransaction {
                var ok = true
                ok = run("DELETE FROM pane_snapshot WHERE pane_id IN (\(marks))", binds) == SQLITE_OK && ok
                ok = run("DELETE FROM panes WHERE id IN (\(marks))", binds) == SQLITE_OK && ok
                ok = pruneHostPanes() && ok
                return ok
            }
            if committed {
                for paneId in paneIds {
                    Self.removePaneFiles(paneId, scrollbackDir: scrollbackDir,
                                         historyDir: historyDir)
                }
            }
        }
    }

    /// FR-57 "Forget Tab Memory" (the EXPLICIT gesture — a plain user CLOSE
    /// goes through archiveTabs since the founder-amended FR-56): removes
    /// the tab's rows, its panes' rows + snapshots + scrollback and
    /// shell-history files, and any window row left with no tabs — those tabs
    /// must never restore. Quit/switch/park teardown must NOT reach this
    /// (callers gate on their isTerminating / isSwitchingWorkspaces flags).
    /// `archiveDir` non-nil also TRUE-deletes these tabs' archived sessions.
    public func forgetTabs(_ tabIds: [String], scrollbackDir: URL?, historyDir: URL? = nil,
                           archiveDir: URL? = nil) {
        guard !tabIds.isEmpty else { return }
        writer.async { [self] in
            forgetPollJournal()  // rewrites panes / pane_snapshot rows
            let marks = Array(repeating: "?", count: tabIds.count).joined(separator: ",")
            let binds = tabIds.map { Bind.text($0) }
            if let archiveDir {
                deleteArchivedRows(whereSQL: "tab_id IN (\(marks))", binds: binds,
                                   archiveDir: archiveDir)
            }
            var paneIds: [String] = []
            query("SELECT id FROM panes WHERE tab_id IN (\(marks))", binds) { stmt in
                if let paneId = column(stmt, 0) { paneIds.append(paneId) }
            }
            let committed = inTransaction {
                var ok = true
                ok = run("""
                    DELETE FROM pane_snapshot WHERE pane_id IN
                      (SELECT id FROM panes WHERE tab_id IN (\(marks)))
                    """, binds) == SQLITE_OK && ok
                ok = run("DELETE FROM panes WHERE tab_id IN (\(marks))", binds) == SQLITE_OK && ok
                ok = run("DELETE FROM tabs WHERE id IN (\(marks))", binds) == SQLITE_OK && ok
                // A window row whose tabs are all gone describes nothing.
                ok = run("DELETE FROM windows WHERE id NOT IN (SELECT DISTINCT window_id FROM tabs)") == SQLITE_OK && ok
                ok = run(Self.deleteEmptyTabGroupsSQL) == SQLITE_OK && ok
                ok = pruneHostPanes() && ok
                return ok
            }
            if committed {
                for paneId in paneIds {
                    Self.removePaneFiles(paneId, scrollbackDir: scrollbackDir,
                                         historyDir: historyDir)
                }
            }
        }
    }

    /// FR-45/57 "Forget Everything": removes the store's entire on-disk
    /// footprint — the db, its WAL/SHM sidecars, the FR-17 generation backups,
    /// any .corrupt remnant, every scrollback file, and every per-pane shell
    /// history file. Call ONLY after the StateStore instance has been released
    /// (its deinit closes the SQLite connection); the caller then constructs a
    /// fresh StateStore and re-captures the live layout so capture continues
    /// cleanly.
    /// `archiveDir` (founder-amended FR-56): Forget Everything empties the
    /// ARCHIVE too — every frozen session dir under it goes.
    public static func purgeAll(dbURL: URL, scrollbackDir: URL, historyDir: URL? = nil,
                                archiveDir: URL? = nil) {
        let fm = FileManager.default
        var doomed = [dbURL.path, dbURL.path + "-wal", dbURL.path + "-shm",
                      dbURL.path + ".corrupt"]
        for n in 1...generationCount { doomed.append(generationURL(dbURL, n).path) }
        for path in doomed { try? fm.removeItem(atPath: path) }
        for dir in [scrollbackDir, historyDir, archiveDir].compactMap({ $0 }) {
            if let files = try? fm.contentsOfDirectory(at: dir,
                                                       includingPropertiesForKeys: nil) {
                for file in files { try? fm.removeItem(at: file) }
            }
        }
    }

    /// FR-57 hygiene: deletes scrollback files (and, when `historyDir` is
    /// given, per-pane .hist files plus their freeze-before-trim sidecars)
    /// whose pane no longer has a row in the panes table (closed panes' files
    /// used to accumulate forever), and (when `archiveDir` is given) archive
    /// session dirs whose rowid has no sessions row — a crash between a
    /// per-card Forget's COMMIT and its dir removal, or a torn archive move,
    /// must never strand frozen bytes.
    /// Torn-move HEAL (adversarial gate, archive train part 2): performArchive
    /// COMMITs first and moves files after, so a kill -9 in between leaves a
    /// rowless-pane stray whose bytes a sessions row still PROMISES. Before
    /// deleting any orphan, the sweep checks whether an archived session
    /// claims that pane and its archive dir lacks the file — if so the stray
    /// is MOVED into <archive>/<rowid>/ (0700/0600, completing the interrupted
    /// move) instead of deleted.
    /// No-ops on a degraded store — an empty pane set there is ignorance, not
    /// evidence, and must never trigger a mass delete.
    public func purgeOrphanScrollback(dir: URL, historyDir: URL? = nil,
                                      archiveDir: URL? = nil) {
        writer.async { [self] in
            guard db != nil else { return }
            var live = Set<String>()
            var liveHist = Set<String>()
            query("SELECT id FROM panes", []) { stmt in
                // Compare in file-name space: each writer sanitizes ids on
                // write, and the two schemes differ outside ASCII (the .hist
                // name is chosen by the zsh hook), so each gets its own set.
                if let id = column(stmt, 0) {
                    live.insert(ScrollbackText.safePaneId(id))
                    liveHist.insert(ShellIntegration.histSafePaneId(id))
                }
            }
            // Archived claims, keyed in each file-name space; newest row wins
            // a (pathological) collision. Only needed when the caller knows
            // the archive — without it the old delete-only behavior stands.
            var claimTxt: [String: Int64] = [:]
            var claimHist: [String: Int64] = [:]
            if archiveDir != nil {
                query("SELECT id, pane_id FROM sessions ORDER BY id", []) { stmt in
                    let rowid = sqlite3_column_int64(stmt, 0)
                    guard rowid > 0, let paneId = column(stmt, 1) else { return }
                    claimTxt[ScrollbackText.safePaneId(paneId)] = rowid
                    claimHist[ShellIntegration.histSafePaneId(paneId)] = rowid
                }
            }
            let fm = FileManager.default
            /// Completes a torn move: `stray` becomes <archive>/<rowid>/`name`
            /// unless the frozen file already exists (then the stray is a
            /// duplicate and dies). Returns true when the stray was handled.
            func heal(_ stray: URL, claimed rowid: Int64?, as name: String) -> Bool {
                guard let rowid, let archiveDir else { return false }
                let sessionDir = Self.archiveSessionDir(archiveDir, id: rowid)
                try? fm.createDirectory(at: sessionDir, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
                let frozen = sessionDir.appendingPathComponent(name)
                guard !fm.fileExists(atPath: frozen.path) else { return false }
                guard (try? fm.moveItem(at: stray, to: frozen)) != nil else { return false }
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: frozen.path)
                return true
            }
            if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for file in files where file.pathExtension == "txt" {
                    let paneId = file.deletingPathExtension().lastPathComponent
                    if !live.contains(paneId),
                       !heal(file, claimed: claimTxt[paneId], as: "scrollback.txt") {
                        try? fm.removeItem(at: file)
                    }
                }
            }
            if let historyDir,
               let files = try? fm.contentsOfDirectory(at: historyDir,
                                                       includingPropertiesForKeys: nil) {
                for file in files where file.pathExtension == "hist" {
                    let paneId = file.deletingPathExtension().lastPathComponent
                    if !liveHist.contains(paneId),
                       !heal(file, claimed: claimHist[paneId], as: "history.hist") {
                        try? fm.removeItem(at: file)
                    }
                }
                // A Restore All pipe (<pane>.restore) left by a shell that
                // was killed: only its name is looked at, it is never opened.
                for file in files where file.pathExtension == "restore" {
                    if !liveHist.contains(file.deletingPathExtension().lastPathComponent) {
                        try? fm.removeItem(at: file)
                    }
                }
                // <pane>.hist.trimmed sidecars orphan with their .hist.
                for file in files where file.pathExtension == "trimmed" {
                    let paneId = file.deletingPathExtension()  // strips .trimmed
                        .deletingPathExtension()               // strips .hist
                        .lastPathComponent
                    if !liveHist.contains(paneId),
                       !heal(file, claimed: claimHist[paneId], as: "history-trimmed.hist") {
                        try? fm.removeItem(at: file)
                    }
                }
            }
            if let archiveDir {
                var archivedIds = Set<String>()
                query("SELECT id FROM sessions", []) { stmt in
                    archivedIds.insert(String(sqlite3_column_int64(stmt, 0)))
                }
                if let dirs = try? fm.contentsOfDirectory(at: archiveDir,
                                                          includingPropertiesForKeys: nil) {
                    for sessionDir in dirs
                    where !archivedIds.contains(sessionDir.lastPathComponent) {
                        try? fm.removeItem(at: sessionDir)
                    }
                }
            }
        }
    }

    // MARK: Topology

    /// Full rewrite: every workspace's rows are replaced by `windows`.
    /// (Test seam: app code always uses the scoped overload below.)
    public func saveTopology(_ windows: [WindowSnap]) {
        saveTopology(windows, groups: [], forWorkspaces: nil)
    }

    public func saveTopology(_ windows: [WindowSnap], forWorkspaces scope: Set<String>?) {
        saveTopology(windows, groups: [], forWorkspaces: scope)
    }

    /// Scoped rewrite: only rows belonging to `scope` workspaces are replaced,
    /// so parked / off-screen workspaces' journal rows survive a capture of
    /// the windows that are actually open. nil scope = full rewrite.
    /// FR-67: `groups` are written in the same transaction; only groups that
    /// some saved tab names are kept (an empty group is dropped at capture).
    public func saveTopology(_ windows: [WindowSnap], groups: [TabGroup], forWorkspaces scope: Set<String>?) {
        saveTopology(windows, groups: groups, forWorkspaces: scope, hosts: nil)
    }

    /// FR-68/69: `hosts` carries the slot mapping of every managed pane in
    /// the saved windows plus pending host revisions, written in the SAME
    /// transaction as the panes: a crash or a failed statement leaves the
    /// panes, mappings and pending edits all from one capture. Mappings of
    /// in-scope panes not listed are dropped once the final pane set is
    /// known; out-of-scope (parked) workspaces keep theirs.
    public func saveTopology(_ windows: [WindowSnap], groups: [TabGroup], forWorkspaces scope: Set<String>?,
                             hosts: HostTopologyUpdate?) {
        let now = Int(Date().timeIntervalSince1970)
        // A group is written only when a tab of its OWN workspace names it:
        // a tab cannot authorize writing another workspace's group.
        let referenced = Set(windows.flatMap { win in
            win.tabs.compactMap { tab in tab.groupId.map { "\(win.workspaceId)\u{1f}\($0)" } }
        })
        writer.async { [self] in
            forgetPollJournal()  // rewrites panes / pane_snapshot rows
            inTransaction {
                var ok = true
                if let scope {
                    let marks = Array(repeating: "?", count: scope.count).joined(separator: ",")
                    let binds = scope.sorted().map { Bind.text($0) }
                    ok = run("""
                        DELETE FROM panes WHERE tab_id IN
                          (SELECT id FROM tabs WHERE workspace_id IN (\(marks)))
                        """, binds) == SQLITE_OK && ok
                    ok = run("DELETE FROM tabs WHERE workspace_id IN (\(marks))", binds) == SQLITE_OK && ok
                    ok = run("DELETE FROM windows WHERE workspace_id IN (\(marks))", binds) == SQLITE_OK && ok
                    ok = run("DELETE FROM tab_groups WHERE workspace_id IN (\(marks))", binds) == SQLITE_OK && ok
                } else {
                    ok = run("DELETE FROM tab_groups") == SQLITE_OK && ok
                    ok = run("DELETE FROM windows") == SQLITE_OK && ok
                    ok = run("DELETE FROM tabs") == SQLITE_OK && ok
                    ok = run("DELETE FROM panes") == SQLITE_OK && ok
                }
                for (wi, win) in windows.enumerated() {
                    ok = run("INSERT INTO windows (id, frame, ord, focused_tab, workspace_id, role, updated_at) VALUES (?,?,?,?,?,?,?)",
                             [.text(win.id), .text(win.frame), .int(wi), .textOrNull(win.focusedTab),
                              .text(win.workspaceId), .textOrNull(win.role), .int(now)]) == SQLITE_OK && ok
                    for (ti, tab) in win.tabs.enumerated() {
                        let tree = jsonString(tab.tree.toJSONObject()) ?? "{}"
                        ok = run("INSERT INTO tabs (id, window_id, ord, title, split_tree, workspace_id, color, group_id, updated_at) VALUES (?,?,?,?,?,?,?,?,?)",
                                 [.text(tab.id), .text(win.id), .int(ti), .text(tab.title), .text(tree),
                                  .text(win.workspaceId), .textOrNull(tab.color), .textOrNull(tab.groupId),
                                  .int(now)]) == SQLITE_OK && ok
                        for pane in tab.panes {
                            ok = run("INSERT INTO panes (id, tab_id, shell, cwd, cwd_source, updated_at) VALUES (?,?,?,?,?,?)",
                                     [.text(pane.id), .text(tab.id), .textOrNull(pane.shell),
                                      .textOrNull(pane.cwd), .textOrNull(pane.cwdSource), .int(now)]) == SQLITE_OK && ok
                        }
                    }
                }
                // Plain INSERT after the scoped delete: a group id still owned
                // by an out-of-scope workspace collides and rolls the whole
                // capture back instead of silently taking that group over.
                for group in groups where referenced.contains("\(group.workspaceId)\u{1f}\(group.id)") {
                    ok = run("INSERT INTO tab_groups (id, workspace_id, name, color, collapsed, updated_at) VALUES (?,?,?,?,?,?)",
                             [.text(group.id), .text(group.workspaceId), .text(group.name), .text(group.color),
                              .int(group.collapsed ? 1 : 0), .int(now)]) == SQLITE_OK && ok
                }
                // Snapshots for panes that no longer exist go with them.
                ok = run("DELETE FROM pane_snapshot WHERE pane_id NOT IN (SELECT id FROM panes)") == SQLITE_OK && ok
                if let hosts {
                    let saved = windows.flatMap { $0.tabs.flatMap { $0.panes.map(\.id) } }
                    if !saved.isEmpty {
                        let marks = Array(repeating: "?", count: saved.count).joined(separator: ",")
                        ok = run("DELETE FROM host_pane_slots WHERE pane_id IN (\(marks))",
                                 saved.map { Bind.text($0) }) == SQLITE_OK && ok
                    }
                    let savedSet = Set(saved)
                    for slot in hosts.slots where savedSet.contains(slot.paneId) {
                        ok = run(Self.insertHostSlotSQL, hostSlotBinds(slot)) == SQLITE_OK && ok
                    }
                    // A scoped capture may only write sync rows its own
                    // workspaces own, both as supplied and as already
                    // journaled: a stale row for a parked workspace can't
                    // overwrite that workspace's pending bytes.
                    for row in hosts.syncRows {
                        guard let scope else {
                            ok = run(Self.upsertHostSyncSQL, hostSyncBinds(row, now: now)) == SQLITE_OK && ok
                            continue
                        }
                        guard let owner = row.localWorkspaceId, scope.contains(owner) else { continue }
                        let marks = Array(repeating: "?", count: scope.count).joined(separator: ",")
                        let sql = Self.upsertHostSyncSQL + """
                             AND (host_workspace_sync.local_workspace_id IS NULL
                                  OR host_workspace_sync.local_workspace_id IN (\(marks)))
                            """
                        ok = run(sql, hostSyncBinds(row, now: now) + scope.sorted().map { Bind.text($0) }) == SQLITE_OK && ok
                    }
                }
                ok = pruneHostPanes() && ok
                if let fail = Self.probeFailHostTopologyWrite, fail { ok = false }
                return ok
            }
        }
    }

    /// One 2 s poll tick's captures (Codex review 2026-12-27 §4: every tick
    /// used to UPDATE every pane's cwd and replace/delete its snapshot, changed
    /// or not). Captures equal to what this store last committed for the pane
    /// are skipped; the rest commit in ONE transaction, so anything that
    /// changed is still journaled within the same tick (crash restore loses
    /// nothing it did before). A failed transaction remembers nothing and the
    /// next tick retries. No reader uses these rows' updated_at, so skipping
    /// an unchanged row loses no heartbeat; updated_at now means "last change".
    public func journalPollTick(_ samples: [PanePollSample]) {
        let now = Int(Date().timeIntervalSince1970)
        writer.async { [self] in
            var cwdWrites: [(paneId: String, cwd: String, source: String)] = []
            var snapshotWrites: [(paneId: String, snapshot: PanePollSample.Snapshot)] = []
            for s in samples {
                if let cwd = s.cwd, journaledCwd[s.paneId].map({ $0 != (cwd, s.cwdSource) }) ?? true {
                    cwdWrites.append((s.paneId, cwd, s.cwdSource))
                }
                if let snapshot = s.snapshot, journaledSnapshot[s.paneId] != snapshot {
                    snapshotWrites.append((s.paneId, snapshot))
                }
            }
            guard !cwdWrites.isEmpty || !snapshotWrites.isEmpty else { return }
            var landedCwds: [(String, String, String)] = []
            let committed = inTransaction {
                var ok = true
                for w in cwdWrites {
                    ok = run("UPDATE panes SET cwd = ?, cwd_source = ?, updated_at = ? WHERE id = ?",
                             [.text(w.cwd), .text(w.source), .int(now), .text(w.paneId)]) == SQLITE_OK && ok
                    // No row yet (the topology capture has not inserted this
                    // pane): not remembered, so the cwd lands once it exists.
                    if sqlite3_changes(db) > 0 { landedCwds.append((w.paneId, w.cwd, w.source)) }
                }
                for w in snapshotWrites {
                    switch w.snapshot {
                    case .clear:
                        ok = run("DELETE FROM pane_snapshot WHERE pane_id = ?", [.text(w.paneId)]) == SQLITE_OK && ok
                    case let .upsert(exe, argv, pid, procStart, adapter, state):
                        ok = run("INSERT OR REPLACE INTO pane_snapshot (pane_id, exe, argv, pid, proc_start, adapter, adapter_state, updated_at) VALUES (?,?,?,?,?,?,?,?)",
                                 [.text(w.paneId), .text(exe), .text(jsonString(argv) ?? "[]"), .int(Int(pid)),
                                  .int(Int(procStart)), .text(adapter), .text(jsonString(state) ?? "{}"),
                                  .int(now)]) == SQLITE_OK && ok
                    }
                }
                return ok
            }
            guard committed else { return }
            for (paneId, cwd, source) in landedCwds { journaledCwd[paneId] = (cwd, source) }
            for w in snapshotWrites { journaledSnapshot[w.paneId] = w.snapshot }
        }
    }

    /// Writer queue only. Every other write to `panes` / `pane_snapshot`
    /// (topology capture, archive, forget, the single-row API) calls this, so
    /// a poll tick never trusts a row something else may have rewritten.
    private func forgetPollJournal(_ paneId: String? = nil) {
        if let paneId {
            journaledCwd[paneId] = nil
            journaledSnapshot[paneId] = nil
        } else {
            journaledCwd.removeAll()
            journaledSnapshot.removeAll()
        }
    }

    /// Test seam: rows changed (sqlite3_total_changes) and statements run,
    /// after every queued write.
    func writeCounters() -> (changes: Int, statements: Int) {
        writer.sync { (db.map { Int(sqlite3_total_changes($0)) } ?? 0, statementsRun) }
    }

    public func updatePaneCwd(_ paneId: String, cwd: String, source: String) {
        let now = Int(Date().timeIntervalSince1970)
        writer.async { [self] in
            forgetPollJournal(paneId)
            run("UPDATE panes SET cwd = ?, cwd_source = ?, updated_at = ? WHERE id = ?",
                [.text(cwd), .text(source), .int(now), .text(paneId)])
        }
    }

    // MARK: Snapshots

    /// `procStart` is the FR-14 PID-reuse guard: the process's kernel start
    /// timestamp captured alongside argv, persisted so a future consumer can
    /// verify it is still talking about the same process.
    public func upsertSnapshot(_ paneId: String, exe: String, argv: [String], pid: pid_t,
                               procStart: Int64 = 0,
                               adapter: String, adapterState: [String: String]) {
        let now = Int(Date().timeIntervalSince1970)
        let argvJSON = jsonString(argv) ?? "[]"
        let stateJSON = jsonString(adapterState) ?? "{}"
        writer.async { [self] in
            forgetPollJournal(paneId)
            run("INSERT OR REPLACE INTO pane_snapshot (pane_id, exe, argv, pid, proc_start, adapter, adapter_state, updated_at) VALUES (?,?,?,?,?,?,?,?)",
                [.text(paneId), .text(exe), .text(argvJSON), .int(Int(pid)),
                 .int(Int(procStart)), .text(adapter), .text(stateJSON), .int(now)])
        }
    }

    public func clearSnapshot(_ paneId: String) {
        writer.async { [self] in
            forgetPollJournal(paneId)
            run("DELETE FROM pane_snapshot WHERE pane_id = ?", [.text(paneId)])
        }
    }

    // MARK: Serial profiles (feature/serial UX: per-device remembered settings)

    public func upsertSerialProfile(_ profile: SerialProfileRow) {
        let now = Int(Date().timeIntervalSince1970)
        writer.async { [self] in
            run("""
                INSERT OR REPLACE INTO serial_profiles
                  (identity, settings, tx, local_echo, last_path, label, updated_at)
                VALUES (?,?,?,?,?,?,?)
                """,
                [.text(profile.identity), .text(profile.settings),
                 .text(profile.txLineEnding), .int(profile.localEcho ? 1 : 0),
                 .text(profile.lastPath), .text(profile.label), .int(now)])
        }
    }

    public func serialProfile(identity: String) -> SerialProfileRow? {
        writer.sync {
            var row: SerialProfileRow?
            query("""
                  SELECT identity, settings, tx, local_echo, last_path, label
                  FROM serial_profiles WHERE identity = ?
                  """, [.text(identity)]) { stmt in
                guard let id = column(stmt, 0), let settings = column(stmt, 1) else { return }
                row = SerialProfileRow(identity: id, settings: settings,
                                       txLineEnding: column(stmt, 2) ?? "crlf",
                                       localEcho: sqlite3_column_int64(stmt, 3) != 0,
                                       lastPath: column(stmt, 4) ?? "",
                                       label: column(stmt, 5) ?? "")
            }
            return row
        }
    }

    // MARK: Hosts (FR-68/69, schema v9)

    /// Test seam: forces the topology transaction to roll back after every
    /// host statement ran (L1 crash-consistency check).
    nonisolated(unsafe) static var probeFailHostTopologyWrite: Bool?

    /// A slot mapping whose local pane row is gone (forgotten, archived,
    /// workspace forgotten) describes nothing.
    static let pruneHostPaneSlotsSQL = "DELETE FROM host_pane_slots WHERE pane_id NOT IN (SELECT id FROM panes)"

    /// Slots of panes that are gone, then remembered agents of panes that are
    /// no longer Hosts panes (run on the writer queue, inside a transaction).
    private func pruneHostPanes() -> Bool {
        run(Self.pruneHostPaneSlotsSQL) == SQLITE_OK
            && run("DELETE FROM host_pane_agents WHERE pane_id NOT IN (SELECT pane_id FROM host_pane_slots)") == SQLITE_OK
    }

    public func upsertHostEnrollment(_ row: HostEnrollmentRow) {
        let now = Int(Date().timeIntervalSince1970)
        writer.async { [self] in
            run("""
                INSERT INTO host_enrollments
                  (id, label, user, hostname, port, ssh_alias, store_root, store_id, reconnect_paused, ord, updated_at)
                VALUES (?,?,?,?,?,?,?,?,?, (SELECT COALESCE(MAX(ord), -1) + 1 FROM host_enrollments), ?)
                ON CONFLICT(id) DO UPDATE SET label = excluded.label, user = excluded.user,
                  hostname = excluded.hostname, port = excluded.port, ssh_alias = excluded.ssh_alias,
                  store_root = excluded.store_root, store_id = excluded.store_id,
                  reconnect_paused = excluded.reconnect_paused, updated_at = excluded.updated_at
                """,
                [.text(row.id), .text(row.label), .text(row.user), .text(row.hostname), .int(row.port),
                 .textOrNull(row.sshAlias), .text(row.storeRoot), .textOrNull(row.storeId),
                 .int(row.reconnectPaused ? 1 : 0), .int(now)])
        }
    }

    public func hostEnrollments() -> [HostEnrollmentRow] {
        writer.sync {
            var rows: [HostEnrollmentRow] = []
            query("""
                  SELECT id, label, user, hostname, port, ssh_alias, store_root, store_id, reconnect_paused
                  FROM host_enrollments ORDER BY ord
                  """, []) { stmt in
                guard let id = column(stmt, 0) else { return }
                rows.append(HostEnrollmentRow(id: id, label: column(stmt, 1) ?? "", user: column(stmt, 2) ?? "",
                                              hostname: column(stmt, 3) ?? "",
                                              port: Int(sqlite3_column_int64(stmt, 4)),
                                              sshAlias: column(stmt, 5), storeRoot: column(stmt, 6) ?? "",
                                              storeId: column(stmt, 7),
                                              reconnectPaused: sqlite3_column_int64(stmt, 8) != 0))
            }
            return rows
        }
    }

    /// Removes this Mac's enrollment and everything it tracked for it. Local
    /// panes and their memory stay; they simply stop being managed. The host's
    /// copy is untouched (deleting it is a separate, explicit gesture).
    public func removeHostEnrollment(_ id: String) {
        writer.async { [self] in
            inTransaction {
                var ok = true
                ok = run("DELETE FROM host_pane_slots WHERE enrollment_id = ?", [.text(id)]) == SQLITE_OK && ok
                ok = run("DELETE FROM host_workspace_sync WHERE enrollment_id = ?", [.text(id)]) == SQLITE_OK && ok
                ok = run("DELETE FROM host_enrollments WHERE id = ?", [.text(id)]) == SQLITE_OK && ok
                // Its workspaces stay, back on this Mac.
                ok = run("UPDATE workspaces SET host_enrollment_id = NULL WHERE host_enrollment_id = ?",
                         [.text(id)]) == SQLITE_OK && ok
                return ok
            }
        }
        invalidateWorkspaceCache()
    }

    /// Clears everything this Mac holds for the matched sync rows and marks
    /// them forgotten (kept only as a "don't re-import" marker).
    static func forgetHostSyncSQL(where clause: String) -> String {
        """
        UPDATE host_workspace_sync SET local_workspace_id = NULL, acked_revision = NULL, acked_digest = NULL,
          cached_record = NULL, pending_change_id = NULL, pending_digest = NULL, pending_record = NULL,
          forgotten = 1 WHERE \(clause)
        """
    }

    /// Insert-or-update guarded twice: nothing is written for an enrollment
    /// that no longer exists (a late callback after Remove can't recreate
    /// it), and a forgotten workspace stays forgotten until the user
    /// explicitly reopens it (`unforgetHostWorkspace`).
    private static let upsertHostSyncSQL = """
        INSERT INTO host_workspace_sync
          (enrollment_id, host_workspace_id, local_workspace_id, acked_revision, acked_digest,
           cached_record, pending_change_id, pending_digest, pending_record, forgotten, updated_at)
        SELECT ?,?,?,?,?,?,?,?,?,0,? WHERE EXISTS (SELECT 1 FROM host_enrollments WHERE id = ?)
        ON CONFLICT(enrollment_id, host_workspace_id) DO UPDATE SET
          local_workspace_id = excluded.local_workspace_id, acked_revision = excluded.acked_revision,
          acked_digest = excluded.acked_digest, cached_record = excluded.cached_record,
          pending_change_id = excluded.pending_change_id, pending_digest = excluded.pending_digest,
          pending_record = excluded.pending_record, updated_at = excluded.updated_at
        WHERE host_workspace_sync.forgotten = 0
        """

    private func hostSyncBinds(_ row: HostWorkspaceSyncRow, now: Int) -> [Bind] {
        [.text(row.enrollmentId), .text(row.hostWorkspaceId), .textOrNull(row.localWorkspaceId),
         .intOrNull(row.ackedRevision), .textOrNull(row.ackedDigest), .blobOrNull(row.cachedRecord),
         .textOrNull(row.pendingChangeId), .textOrNull(row.pendingDigest), .blobOrNull(row.pendingRecord),
         .int(now), .text(row.enrollmentId)]
    }

    private static let insertHostSlotSQL = """
        INSERT OR REPLACE INTO host_pane_slots (pane_id, enrollment_id, host_workspace_id, slot_id)
        SELECT ?,?,?,? WHERE EXISTS (SELECT 1 FROM host_enrollments WHERE id = ?)
          AND NOT EXISTS (SELECT 1 FROM host_workspace_sync
                          WHERE enrollment_id = ? AND host_workspace_id = ? AND forgotten = 1)
        """

    private func hostSlotBinds(_ row: HostPaneSlotRow) -> [Bind] {
        [.text(row.paneId), .text(row.enrollmentId), .text(row.hostWorkspaceId), .text(row.slotId),
         .text(row.enrollmentId), .text(row.enrollmentId), .text(row.hostWorkspaceId)]
    }

    public func upsertHostWorkspaceSync(_ row: HostWorkspaceSyncRow) {
        let now = Int(Date().timeIntervalSince1970)
        writer.async { [self] in
            run(Self.upsertHostSyncSQL, hostSyncBinds(row, now: now))
        }
    }

    /// "Forget on this Mac" for one host workspace: local cache, pending
    /// edits and slot mappings go; the host's copy is untouched.
    public func forgetHostWorkspaceLocally(enrollmentId: String, hostWorkspaceId: String) {
        writer.async { [self] in
            inTransaction {
                var ok = true
                // Insert-or-update: forgetting before the first fetch landed
                // must still leave a marker, or a late fetch would re-import.
                ok = run("""
                    INSERT INTO host_workspace_sync (enrollment_id, host_workspace_id, forgotten, updated_at)
                    SELECT ?, ?, 1, ? WHERE EXISTS (SELECT 1 FROM host_enrollments WHERE id = ?)
                    ON CONFLICT(enrollment_id, host_workspace_id) DO NOTHING
                    """, [.text(enrollmentId), .text(hostWorkspaceId), .int(Int(Date().timeIntervalSince1970)),
                          .text(enrollmentId)]) == SQLITE_OK && ok
                ok = run(Self.forgetHostSyncSQL(where: "enrollment_id = ? AND host_workspace_id = ?"),
                         [.text(enrollmentId), .text(hostWorkspaceId)]) == SQLITE_OK && ok
                ok = run("DELETE FROM host_pane_slots WHERE enrollment_id = ? AND host_workspace_id = ?",
                         [.text(enrollmentId), .text(hostWorkspaceId)]) == SQLITE_OK && ok
                return ok
            }
        }
    }

    /// The user explicitly reopened a forgotten host workspace.
    public func unforgetHostWorkspace(enrollmentId: String, hostWorkspaceId: String) {
        writer.async { [self] in
            run("UPDATE host_workspace_sync SET forgotten = 0 WHERE enrollment_id = ? AND host_workspace_id = ?",
                [.text(enrollmentId), .text(hostWorkspaceId)])
        }
    }

    public func hostWorkspaceSyncs(enrollmentId: String) -> [HostWorkspaceSyncRow] {
        writer.sync {
            var rows: [HostWorkspaceSyncRow] = []
            query("""
                  SELECT host_workspace_id, enrollment_id, local_workspace_id, acked_revision, acked_digest,
                         cached_record, pending_change_id, pending_digest, pending_record, forgotten
                  FROM host_workspace_sync WHERE enrollment_id = ? ORDER BY host_workspace_id
                  """, [.text(enrollmentId)]) { stmt in
                guard let id = column(stmt, 0), let e = column(stmt, 1) else { return }
                rows.append(HostWorkspaceSyncRow(
                    hostWorkspaceId: id, enrollmentId: e, localWorkspaceId: column(stmt, 2),
                    ackedRevision: sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 3)),
                    ackedDigest: column(stmt, 4), cachedRecord: blob(stmt, 5),
                    pendingChangeId: column(stmt, 6), pendingDigest: column(stmt, 7), pendingRecord: blob(stmt, 8),
                    forgotten: sqlite3_column_int64(stmt, 9) != 0))
            }
            return rows
        }
    }

    public func setHostPaneSlot(_ row: HostPaneSlotRow) {
        writer.async { [self] in
            run(Self.insertHostSlotSQL, hostSlotBinds(row))
        }
    }

    /// Workspaces holding saved sessions on this host, whatever their own
    /// home (a Hosts tab can sit in a This Mac workspace).
    public func workspacesWithHostSessions(enrollmentId: String) -> [String] {
        writer.sync {
            var ids: [String] = []
            query("""
                  SELECT DISTINCT t.workspace_id FROM host_pane_slots s
                  JOIN panes p ON p.id = s.pane_id JOIN tabs t ON t.id = p.tab_id
                  WHERE s.enrollment_id = ? AND t.workspace_id IS NOT NULL ORDER BY t.workspace_id
                  """, [.text(enrollmentId)]) { stmt in
                if let id = column(stmt, 0) { ids.append(id) }
            }
            return ids
        }
    }

    /// The agent a Hosts pane was last seen running on its host (an
    /// AgentKind raw value), so a relaunch can offer to resume it. Kept apart
    /// from the slot row, which every topology capture rewrites.
    public func setHostPaneAgent(paneId: String, agent: String?) {
        writer.async { [self] in
            if let agent {
                run("INSERT OR REPLACE INTO host_pane_agents (pane_id, agent) VALUES (?, ?)", [.text(paneId), .text(agent)])
            } else {
                run("DELETE FROM host_pane_agents WHERE pane_id = ?", [.text(paneId)])
            }
        }
    }

    /// Hosts session keeper: a Hosts pane the person closed. Its session on
    /// the host is ended over the connection; until that is confirmed it
    /// stays listed here, so it is ended on the next connect and never
    /// brought back as a "found" session.
    public func markHostSessionClosed(_ sessionId: String, enrollmentId: String) {
        writer.async { [self] in
            run("INSERT OR REPLACE INTO host_closed_sessions (session_id, enrollment_id, closed_at) VALUES (?, ?, ?)",
                [.text(sessionId), .text(enrollmentId), .int(Int(Date().timeIntervalSince1970))])
        }
    }

    public func clearHostSessionClosed(_ sessionId: String) {
        writer.async { [self] in
            run("DELETE FROM host_closed_sessions WHERE session_id = ?", [.text(sessionId)])
        }
    }

    public func closedHostSessions(enrollmentId: String) -> [String] {
        writer.sync {
            var ids: [String] = []
            query("SELECT session_id FROM host_closed_sessions WHERE enrollment_id = ?", [.text(enrollmentId)]) { stmt in
                if let id = column(stmt, 0) { ids.append(id) }
            }
            return ids
        }
    }

    /// Every journaled pane id, in any workspace (parked included).
    public func allPaneIds() -> Set<String> {
        writer.sync {
            var ids = Set<String>()
            query("SELECT id FROM panes", []) { stmt in
                if let id = column(stmt, 0) { ids.insert(id) }
            }
            return ids
        }
    }

    public func hostPaneAgent(paneId: String) -> String? {
        writer.sync {
            var agent: String?
            query("SELECT agent FROM host_pane_agents WHERE pane_id = ?", [.text(paneId)]) { stmt in
                agent = column(stmt, 0)
            }
            return agent
        }
    }

    public func hostPaneSlot(paneId: String) -> HostPaneSlotRow? {
        writer.sync {
            var found: HostPaneSlotRow?
            query("SELECT pane_id, enrollment_id, host_workspace_id, slot_id FROM host_pane_slots WHERE pane_id = ?",
                  [.text(paneId)]) { stmt in
                guard let p = column(stmt, 0), let e = column(stmt, 1) else { return }
                found = HostPaneSlotRow(paneId: p, enrollmentId: e, hostWorkspaceId: column(stmt, 2) ?? "",
                                        slotId: column(stmt, 3) ?? p)
            }
            return found
        }
    }

    public func hostPaneSlots(enrollmentId: String) -> [HostPaneSlotRow] {
        writer.sync {
            var rows: [HostPaneSlotRow] = []
            query("""
                  SELECT pane_id, enrollment_id, host_workspace_id, slot_id FROM host_pane_slots
                  WHERE enrollment_id = ? ORDER BY pane_id
                  """, [.text(enrollmentId)]) { stmt in
                guard let p = column(stmt, 0), let e = column(stmt, 1), let w = column(stmt, 2),
                      let s = column(stmt, 3) else { return }
                rows.append(HostPaneSlotRow(paneId: p, enrollmentId: e, hostWorkspaceId: w, slotId: s))
            }
            return rows
        }
    }

    // MARK: Load (launch path, synchronous)

    /// `workspaceId` scopes the load to one workspace's windows (the launch
    /// path restores each non-parked workspace this way); nil loads everything.
    public func loadState(workspaceId: String? = nil) -> [WindowRestore] {
        writer.sync {
            var snapshots: [String: SnapshotRow] = [:]
            query("SELECT pane_id, exe, argv, adapter, adapter_state FROM pane_snapshot", []) { stmt in
                guard let paneId = column(stmt, 0), let exe = column(stmt, 1) else { return }
                let argv = (jsonObject(column(stmt, 2)) as? [String]) ?? []
                let adapter = column(stmt, 3) ?? ""
                let state = (jsonObject(column(stmt, 4)) as? [String: String]) ?? [:]
                snapshots[paneId] = SnapshotRow(exe: exe, argv: argv, adapter: adapter,
                                               adapterState: state)
            }

            var panesByTab: [String: [String: PaneRestore]] = [:]
            query("SELECT id, tab_id, shell, cwd FROM panes", []) { stmt in
                guard let id = column(stmt, 0), let tabId = column(stmt, 1) else { return }
                panesByTab[tabId, default: [:]][id] =
                    PaneRestore(cwd: column(stmt, 3), shell: column(stmt, 2), snapshot: snapshots[id])
            }

            var tabsByWindow: [String: [TabRestore]] = [:]
            query("SELECT id, window_id, title, split_tree, color, group_id FROM tabs ORDER BY ord", []) { stmt in
                guard let id = column(stmt, 0), let windowId = column(stmt, 1),
                      let treeJSON = jsonObject(column(stmt, 3)),
                      let tree = SplitNode.from(jsonObject: treeJSON) else { return }
                tabsByWindow[windowId, default: []].append(
                    TabRestore(title: column(stmt, 2) ?? "", tree: tree,
                               panes: panesByTab[id] ?? [:], color: column(stmt, 4),
                               groupId: column(stmt, 5), id: id))
            }

            var windows: [WindowRestore] = []
            let (sql, binds): (String, [Bind]) = workspaceId.map {
                ("SELECT id, frame, focused_tab, role FROM windows WHERE workspace_id = ? ORDER BY ord",
                 [Bind.text($0)])
            } ?? ("SELECT id, frame, focused_tab, role FROM windows ORDER BY ord", [])
            query(sql, binds) { stmt in
                guard let id = column(stmt, 0) else { return }
                let tabs = tabsByWindow[id] ?? []
                guard !tabs.isEmpty else { return }
                windows.append(WindowRestore(frame: column(stmt, 1),
                                             focusedTab: column(stmt, 2), tabs: tabs,
                                             role: column(stmt, 3)))
            }
            return windows
        }
    }

    /// FR-67: a group whose last tab was deleted goes with it.
    static let deleteEmptyTabGroupsSQL =
        "DELETE FROM tab_groups WHERE id NOT IN (SELECT DISTINCT group_id FROM tabs WHERE group_id IS NOT NULL)"

    /// FR-67: saved tab groups, for one workspace or all.
    public func loadTabGroups(workspaceId: String? = nil) -> [TabGroup] {
        writer.sync {
            var groups: [TabGroup] = []
            let (sql, binds): (String, [Bind]) = workspaceId.map {
                ("SELECT id, workspace_id, name, color, collapsed FROM tab_groups WHERE workspace_id = ? ORDER BY rowid",
                 [Bind.text($0)])
            } ?? ("SELECT id, workspace_id, name, color, collapsed FROM tab_groups ORDER BY rowid", [])
            query(sql, binds) { stmt in
                guard let id = column(stmt, 0), let ws = column(stmt, 1) else { return }
                groups.append(TabGroup(id: id, workspaceId: ws, name: column(stmt, 2) ?? "",
                                       color: column(stmt, 3) ?? "#888888",
                                       collapsed: sqlite3_column_int64(stmt, 4) != 0))
            }
            return groups
        }
    }

    public func counts() -> (windows: Int, tabs: Int, panes: Int) {
        writer.sync {
            func count(_ table: String) -> Int {
                var n = 0
                query("SELECT COUNT(*) FROM \(table)", []) { stmt in
                    n = Int(sqlite3_column_int64(stmt, 0))
                }
                return n
            }
            return (count("windows"), count("tabs"), count("panes"))
        }
    }

    /// Number of pane_snapshot rows — lets tests assert the whole-topology
    /// rewrite leaves no orphaned snapshots.
    public func snapshotCount() -> Int {
        writer.sync {
            var n = 0
            query("SELECT COUNT(*) FROM pane_snapshot", []) { stmt in
                n = Int(sqlite3_column_int64(stmt, 0))
            }
            return n
        }
    }

    /// Runs `block` on the writer queue — used for scrollback file writes so
    /// they serialize with DB writes, and by barrier() below.
    public func onWriter(_ block: @escaping () -> Void) {
        writer.async(execute: block)
    }

    /// Blocks until every queued write has committed (quit/poweroff flush).
    public func barrier() {
        writer.sync {}
    }

    /// A consistent copy of the whole database at `path` (VACUUM INTO),
    /// after every queued write. False if SQLite refused.
    @discardableResult
    public func backup(to path: String) -> Bool {
        writer.sync { run("VACUUM INTO ?", [.text(path)]) == SQLITE_OK }
    }

    // MARK: SQLite plumbing

    private enum Bind {
        case text(String)
        case textOrNull(String?)
        case int(Int)
        case intOrNull(Int?)
        case blobOrNull(Data?)
    }

    private func exec(_ sql: String) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    /// Wraps `body` in BEGIN IMMEDIATE … COMMIT with real error handling
    /// (FR-17): a failed BEGIN skips the batch entirely, and a failed
    /// statement or COMMIT rolls back — the previous good rows survive
    /// instead of a half-applied autocommit sequence. Returns true iff the
    /// transaction committed.
    @discardableResult
    private func inTransaction(_ body: () -> Bool) -> Bool {
        guard db != nil else { return false }  // degraded open: silent no-op floor
        let begin = run("BEGIN IMMEDIATE")
        guard begin == SQLITE_OK else {
            NSLog("memterm: BEGIN IMMEDIATE failed (%d) — skipping write batch", begin)
            return false
        }
        if body(), run("COMMIT") == SQLITE_OK {
            return true
        }
        NSLog("memterm: transaction failed — rolled back")
        run("ROLLBACK")
        return false
    }

    @discardableResult
    private func run(_ sql: String, _ binds: [Bind] = []) -> Int32 {
        guard let db else { return SQLITE_ERROR }
        statementsRun += 1
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return sqlite3_errcode(db)
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, binds)
        let rc = sqlite3_step(stmt)
        return (rc == SQLITE_DONE || rc == SQLITE_ROW) ? SQLITE_OK : rc
    }

    private func query(_ sql: String, _ binds: [Bind], row: (OpaquePointer) -> Void) {
        guard let db else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, binds)
        while sqlite3_step(stmt) == SQLITE_ROW, let stmt { row(stmt) }
    }

    private func bind(_ stmt: OpaquePointer?, _ binds: [Bind]) {
        for (i, b) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch b {
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, SQLITE_TRANSIENT)
            case .textOrNull(let s?): sqlite3_bind_text(stmt, idx, s, -1, SQLITE_TRANSIENT)
            case .textOrNull(nil): sqlite3_bind_null(stmt, idx)
            case .int(let n): sqlite3_bind_int64(stmt, idx, Int64(n))
            case .intOrNull(let n?): sqlite3_bind_int64(stmt, idx, Int64(n))
            case .intOrNull(nil): sqlite3_bind_null(stmt, idx)
            case .blobOrNull(let d?):
                _ = d.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, idx, raw.baseAddress, Int32(d.count), SQLITE_TRANSIENT)
                }
            case .blobOrNull(nil): sqlite3_bind_null(stmt, idx)
            }
        }
    }

    private func column(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        guard let c = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: c)
    }

    private func blob(_ stmt: OpaquePointer, _ idx: Int32) -> Data? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, idx))
        guard count > 0, let bytes = sqlite3_column_blob(stmt, idx) else { return Data() }
        return Data(bytes: bytes, count: count)
    }

    private func jsonString(_ obj: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func jsonObject(_ s: String?) -> Any? {
        guard let s, let data = s.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }
}
