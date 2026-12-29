import XCTest
@testable import MemtermCore

/// Codex review 2026-12-27 §4: the 2 s kernel poll journaled a cwd UPDATE and
/// a snapshot replace/delete for every live pane on every tick, changed or
/// not (~104 statements per tick at 52 panes). One tick is now one call:
/// unchanged captures write nothing, changed ones land in one transaction
/// within the same tick, and anything else that rewrites those rows (a
/// topology capture, archive, forget) makes the next tick write again.
final class PollJournalTests: XCTestCase {

    private var tempDir: URL!
    private var store: StateStore!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("memterm-polljournal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = StateStore(url: tempDir.appendingPathComponent("state.db"))
        store.saveTopology([WindowSnap(id: "w1", frame: "0,0,800,600", focusedTab: "t1", tabs: [
            TabSnap(id: "t1", title: "one", tree: .split(vertical: true, ratio: 0.5,
                                                          first: .pane("p1"), second: .pane("p2")),
                    panes: [PaneSnap(id: "p1", shell: "/bin/zsh", cwd: "/tmp", cwdSource: "kernel"),
                            PaneSnap(id: "p2", shell: "/bin/zsh", cwd: "/usr", cwdSource: "kernel")]),
        ])])
        store.barrier()
    }

    override func tearDownWithError() throws {
        store = nil
        try? FileManager.default.removeItem(at: tempDir)
    }

    private let vim = PanePollSample.Snapshot.upsert(exe: "vim", argv: ["vim", "x"], pid: 41, procStart: 7,
                                                      adapter: "", adapterState: [:])

    private func tick(_ p1cwd: String, _ p1snap: PanePollSample.Snapshot = .clear,
                      p2cwd: String = "/usr", p2snap: PanePollSample.Snapshot = .clear) {
        store.journalPollTick([
            PanePollSample(paneId: "p1", cwd: p1cwd, cwdSource: "kernel", snapshot: p1snap),
            PanePollSample(paneId: "p2", cwd: p2cwd, cwdSource: "kernel", snapshot: p2snap),
        ])
        store.barrier()
    }

    /// Rows changed and statements run by `body` (both read after a barrier).
    private func writes(_ body: () -> Void) -> (changes: Int, statements: Int) {
        let before = store.writeCounters()
        body()
        let after = store.writeCounters()
        return (after.changes - before.changes, after.statements - before.statements)
    }

    private func cwd(_ pane: String) -> String? {
        store.loadState().first?.tabs.first?.panes[pane]?.cwd
    }

    func testAnUnchangedTickWritesNothing() {
        tick("/tmp", vim)
        let idle = writes { for _ in 0..<5 { tick("/tmp", vim) } }
        XCTAssertEqual(idle.changes, 0, "unchanged captures must not touch a row")
        XCTAssertEqual(idle.statements, 0, "unchanged captures must not run a statement")
    }

    func testAChangedCwdWritesExactlyOneRow() {
        tick("/tmp", vim)
        let moved = writes { tick("/tmp/moved", vim) }
        XCTAssertEqual(moved.changes, 1)
        XCTAssertEqual(cwd("p1"), "/tmp/moved")
        XCTAssertEqual(cwd("p2"), "/usr")
    }

    /// Several changed panes in one tick commit together: BEGIN, the two
    /// writes, COMMIT — not one autocommit per statement.
    func testOneTicksChangesShareOneTransaction() {
        tick("/tmp", vim)
        let both = writes { tick("/a", vim, p2cwd: "/b") }
        XCTAssertEqual(both.changes, 2)
        XCTAssertEqual(both.statements, 4)
    }

    func testSnapshotChangesAndClearsAreJournaled() {
        tick("/tmp", vim)
        XCTAssertEqual(store.snapshotCount(), 1)
        let other = PanePollSample.Snapshot.upsert(exe: "vim", argv: ["vim", "x"], pid: 42, procStart: 9,
                                                   adapter: "", adapterState: [:])
        XCTAssertEqual(writes { tick("/tmp", other) }.changes, 1, "a new process is written")
        XCTAssertEqual(writes { tick("/tmp", .clear) }.changes, 1, "the job ending clears its row")
        XCTAssertEqual(store.snapshotCount(), 0)
        XCTAssertEqual(writes { tick("/tmp", .clear) }.statements, 0, "a known-absent row is not deleted again")
    }

    /// Adapter state compares by value, never by its JSON text (dictionary
    /// key order is not stable between encodes).
    func testAdapterStateComparesByValue() {
        var state: [String: String] = [:]
        for i in 0..<20 { state["k\(i)"] = "v\(i)" }
        tick("/tmp", .upsert(exe: "claude", argv: ["claude"], pid: 5, procStart: 1, adapter: "claude",
                             adapterState: state))
        let again = writes {
            tick("/tmp", .upsert(exe: "claude", argv: ["claude"], pid: 5, procStart: 1, adapter: "claude",
                                 adapterState: Dictionary(uniqueKeysWithValues: state.reversed())))
        }
        XCTAssertEqual(again.statements, 0)
    }

    /// A topology capture reinserts the panes rows (with the cwd the tab
    /// snapshot carried) and drops snapshots of panes that went: the next
    /// tick must journal again rather than trust what it wrote before.
    func testATopologyCaptureMakesTheNextTickWriteAgain() {
        tick("/tmp/live", vim)
        store.saveTopology([WindowSnap(id: "w1", frame: "0,0,800,600", focusedTab: "t1", tabs: [
            TabSnap(id: "t1", title: "one", tree: .pane("p1"),
                    panes: [PaneSnap(id: "p1", shell: "/bin/zsh", cwd: "/stale", cwdSource: "kernel")]),
        ])])
        store.barrier()
        XCTAssertEqual(cwd("p1"), "/stale")
        tick("/tmp/live", vim)
        XCTAssertEqual(cwd("p1"), "/tmp/live", "the poll's cwd wins again within one tick")
        XCTAssertEqual(store.snapshotCount(), 1)
    }

    /// Forget deletes the pane's rows; an open pane's next capture starts a
    /// fresh trail (FR-57), it is not skipped as "unchanged".
    func testForgetMakesTheNextTickWriteAgain() {
        tick("/tmp", vim)
        store.forgetPanes(["p1"], scrollbackDir: nil)
        store.barrier()
        XCTAssertEqual(store.snapshotCount(), 0)
        store.saveTopology([WindowSnap(id: "w1", frame: "0,0,800,600", focusedTab: "t1", tabs: [
            TabSnap(id: "t1", title: "one", tree: .pane("p1"),
                    panes: [PaneSnap(id: "p1", shell: "/bin/zsh", cwd: nil, cwdSource: nil)]),
        ])])
        store.barrier()
        tick("/tmp", vim)
        XCTAssertEqual(store.snapshotCount(), 1)
        XCTAssertEqual(cwd("p1"), "/tmp")
    }

    /// A cwd UPDATE that matched no row (the pane's row is not journaled
    /// yet) is not remembered as written: once the row exists, it lands.
    func testACwdForAPaneWithNoRowYetIsRetried() {
        store.journalPollTick([PanePollSample(paneId: "p9", cwd: "/new", cwdSource: "kernel", snapshot: nil)])
        store.barrier()
        store.saveTopology([WindowSnap(id: "w1", frame: "0,0,800,600", focusedTab: "t1", tabs: [
            TabSnap(id: "t1", title: "one", tree: .pane("p9"),
                    panes: [PaneSnap(id: "p9", shell: "/bin/zsh", cwd: nil, cwdSource: nil)]),
        ])])
        store.barrier()
        store.journalPollTick([PanePollSample(paneId: "p9", cwd: "/new", cwdSource: "kernel", snapshot: nil)])
        store.barrier()
        XCTAssertEqual(cwd("p9"), "/new")
    }

    /// The single-row API (tests, the probe) bypasses the tick memory; a
    /// write through it must not make the next tick skip a real difference.
    func testASingleRowWriteMakesTheNextTickCompareAgain() {
        tick("/tmp", vim)
        store.updatePaneCwd("p1", cwd: "/elsewhere", source: "osc7")
        store.clearSnapshot("p1")
        store.barrier()
        tick("/tmp", vim)
        XCTAssertEqual(cwd("p1"), "/tmp")
        XCTAssertEqual(store.snapshotCount(), 1)
    }
}
