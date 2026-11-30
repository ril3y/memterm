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
