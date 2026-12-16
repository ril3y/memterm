import XCTest
@testable import MemtermCore

/// Founder ask (herdr-style): every agent across workspaces, needs-you first.
final class AgentListTests: XCTestCase {
    private func entry(_ id: String, _ badge: AgentBadge, ws: Int = 0, tab: Int = 0,
                       kind: AgentKind = .claude) -> AgentListEntry {
        AgentListEntry(paneId: id, kind: kind, badge: badge, label: "tab \(id)",
                       workspaceName: "ws\(ws)", workspaceOrder: ws, tabOrder: tab)
    }

    func testNeedsYouFirstThenDoneWorkingIdle() {
        let ordered = AgentList.ordered([
            entry("idle", .none), entry("work", .working), entry("done", .done), entry("blocked", .blocked),
        ])
        XCTAssertEqual(ordered.map(\.paneId), ["blocked", "done", "work", "idle"])
    }

    func testSameStateKeepsWorkspaceThenTabOrder() {
        let ordered = AgentList.ordered([
            entry("b2", .working, ws: 1, tab: 0), entry("a2", .working, ws: 0, tab: 2),
            entry("a1", .working, ws: 0, tab: 1),
        ])
        XCTAssertEqual(ordered.map(\.paneId), ["a1", "a2", "b2"])
    }

    func testStateLabels() {
        XCTAssertEqual(AgentList.stateLabel(.blocked), "needs you")
        XCTAssertEqual(AgentList.stateLabel(.done), "done")
        XCTAssertEqual(AgentList.stateLabel(.working), "working")
        XCTAssertEqual(AgentList.stateLabel(.none), "idle")
    }

    func testMenuTitleNamesStateKindTabAndWorkspace() {
        XCTAssertEqual(AgentList.menuTitle(entry("x", .blocked, kind: .codex)),
                       "codex — tab x (ws0) · needs you")
    }
}

/// Codex review: with no agents, toggling agent status must still change
/// what Window > Agents says, in both directions.
final class AgentListPublishedStateTests: XCTestCase {
    func testStatusToggleWithEmptyListRepublishes() {
        let on = AgentList.Published(entries: [], statusOn: true)
        let off = AgentList.Published(entries: [], statusOn: false)
        XCTAssertNotEqual(on, off)
        XCTAssertEqual(AgentList.emptyMenuTitle(statusOn: true), "No agents running")
        XCTAssertEqual(AgentList.emptyMenuTitle(statusOn: false), "Agent status is off (Settings)")
    }
    /// Founder report 2026-12-16 ("memterm is lagging"): Claude and Codex
    /// animate a spinner in their terminal titles, so the raw title changed
    /// every tick and the Agents list and menu were rebuilt every second.
    /// The list shows the title without its spinner or status glyph (the
    /// state dot already says it).
    func testListLabelDropsTitleSpinnerAndStatusGlyphs() {
        XCTAssertEqual(AgentList.listLabel("✳ Fix the bug"), "Fix the bug")
        XCTAssertEqual(AgentList.listLabel("⠐ Fix the bug"), "Fix the bug")
        XCTAssertEqual(AgentList.listLabel("⠂ Fix the bug"), "Fix the bug")
        XCTAssertEqual(AgentList.listLabel("◐ Fix the bug"), "Fix the bug")
        XCTAssertEqual(AgentList.listLabel("memterm ⠋ working"), "memterm working")
        XCTAssertEqual(AgentList.listLabel("memterm ⠹"), "memterm")
        // Every spinner frame of a title gives one label.
        let frames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏", "◐", "◑", "◒", "◓", "✳"]
        XCTAssertEqual(Set(frames.map { AgentList.listLabel("\($0) Refactor") }), ["Refactor"])
        // Ordinary text, braille inside a word, and other symbols stay.
        XCTAssertEqual(AgentList.listLabel("~/projects/memterm"), "~/projects/memterm")
        XCTAssertEqual(AgentList.listLabel("a⠋b c"), "a⠋b c")
        XCTAssertEqual(AgentList.listLabel("★ starred"), "★ starred")
        XCTAssertEqual(AgentList.listLabel(""), "")
    }
}
