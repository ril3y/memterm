import XCTest
@testable import MemtermCore

/// Codex review 2026-12-27: one agent badge change used to make every
/// window's sidebar re-filter every controller per chip. The roll-up is now
/// computed once per change and only the workspaces whose value moved fan out.
final class WorkspaceBadgesTests: XCTestCase {
    func testRollUpIsStrongestPerWorkspaceAndWorkingIsLeftOut() {
        let map = WorkspaceBadges.rollUp([
            (workspaceId: "a", badge: .working), (workspaceId: "a", badge: .done),
            (workspaceId: "b", badge: .working),
            (workspaceId: "c", badge: .blocked), (workspaceId: "c", badge: .done),
            (workspaceId: "d", badge: .none),
        ])
        XCTAssertEqual(map, ["a": .done, "c": .blocked])
    }

    func testChangedNamesOnlyWorkspacesWhoseBadgeMoved() {
        let old: [String: AgentBadge] = ["a": .done, "b": .blocked, "c": .done]
        let new: [String: AgentBadge] = ["a": .done, "b": .done, "d": .blocked]
        XCTAssertEqual(WorkspaceBadges.changed(from: old, to: new), ["b", "c", "d"])
        XCTAssertTrue(WorkspaceBadges.changed(from: new, to: new).isEmpty)
    }
}
