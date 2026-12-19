import XCTest
@testable import MemtermCore

/// Founder 2026-12-17: sidebar sections (This Mac, each host) collapse.
final class WorkspaceSectionsTests: XCTestCase {
    private func row(_ id: String, host: String? = nil) -> WorkspaceRow {
        WorkspaceRow(id: id, name: id, color: "#000000", ord: 0, isParked: false, hostEnrollmentId: host)
    }

    private var sections: [WorkspaceSections.Section] {
        WorkspaceSections.group(rows: [row("a"), row("b"), row("z1", host: "Z"), row("z2", host: "Z")],
                                hosts: [(id: "Z", label: "zeus.local")])
    }

    func testSectionKeysNameThisMacAndEachHost() {
        XCTAssertEqual(sections.map(\.key), [WorkspaceSections.thisMacKey, "Z"])
    }

    func testNothingCollapsedShowsEveryWorkspace() {
        XCTAssertEqual(WorkspaceSections.hiddenByCollapse(sections, collapsed: [], activeId: "a"), [])
    }

    func testACollapsedSectionHidesItsWorkspaces() {
        XCTAssertEqual(WorkspaceSections.hiddenByCollapse(sections, collapsed: ["Z"], activeId: "a"), ["z1", "z2"])
        XCTAssertEqual(WorkspaceSections.hiddenByCollapse(sections, collapsed: [WorkspaceSections.thisMacKey],
                                                          activeId: "z1"), ["a", "b"])
    }

    /// You always see where you are: the active workspace stays under its
    /// collapsed header.
    func testTheActiveWorkspaceStaysVisibleWhenItsSectionCollapses() {
        XCTAssertEqual(WorkspaceSections.hiddenByCollapse(sections, collapsed: ["Z"], activeId: "z2"), ["z1"])
    }

    /// A collapsed key for a host that was removed changes nothing.
    func testAStaleCollapsedKeyIsIgnored() {
        XCTAssertEqual(WorkspaceSections.hiddenByCollapse(sections, collapsed: ["gone"], activeId: "a"), [])
    }
}
