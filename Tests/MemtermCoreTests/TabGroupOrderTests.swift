import XCTest
@testable import MemtermCore

/// FR-67: a group's tabs are always adjacent in strip order, whatever
/// mutation produced the order.
final class TabGroupOrderTests: XCTestCase {
    /// "a:g1" is tab a in group g1, "b" is an ungrouped tab b.
    private func e(_ specs: String...) -> [TabGroupEntry] { parse(specs) }
    private func parse(_ specs: [String]) -> [TabGroupEntry] {
        specs.map { spec in
            let parts = spec.split(separator: ":").map(String.init)
            return TabGroupEntry(tabId: parts[0], groupId: parts.count > 1 ? parts[1] : nil)
        }
    }
    private func render(_ entries: [TabGroupEntry]) -> [String] {
        entries.map { entry in entry.groupId.map { "\(entry.tabId):\($0)" } ?? entry.tabId }
    }

    func testNormalizedUngroupsUnknownIds() {
        XCTAssertEqual(render(TabGroupOrder.normalized(e("a:g9", "b"), known: [])), ["a", "b"])
    }

    func testNormalizedGathersSplitMembersToFirstPosition() {
        XCTAssertEqual(render(TabGroupOrder.normalized(e("a:g1", "b", "c:g1"), known: ["g1"])),
                       ["a:g1", "c:g1", "b"])
    }

    func testAddingToExistingGroupAppendsToItsRun() {
        XCTAssertEqual(render(TabGroupOrder.adding(["c"], to: "g1", in: e("a:g1", "b", "c"))),
                       ["a:g1", "c:g1", "b"])
    }

    func testAddingToNewGroupFormsAtFirstSelected() {
        XCTAssertEqual(render(TabGroupOrder.adding(["d", "b"], to: "g2", in: e("a", "b", "c", "d"))),
                       ["a", "b:g2", "d:g2", "c"])
    }

    func testRemovingPlacesTabAfterTheGroup() {
        XCTAssertEqual(render(TabGroupOrder.removing(["a"], in: e("a:g1", "b:g1", "c"))),
                       ["b:g1", "a", "c"])
    }

    func testDropBetweenTwoMembersJoins() {
        XCTAssertEqual(render(TabGroupOrder.afterDrop(["x"], in: e("a:g1", "x", "b:g1"))),
                       ["a:g1", "x:g1", "b:g1"])
    }

    func testDropOutsideLeaves() {
        XCTAssertEqual(render(TabGroupOrder.afterDrop(["x"], in: e("x:g1", "a", "b"))),
                       ["x", "a", "b"])
    }

    func testDropAtTheEdgeOfItsOwnGroupStays() {
        XCTAssertEqual(render(TabGroupOrder.afterDrop(["x"], in: e("a:g1", "x:g1", "b"))),
                       ["a:g1", "x:g1", "b"])
    }

    func testEmptyGroupsVanishFromLiveIds() {
        let after = TabGroupOrder.removing(["a"], in: e("a:g1", "b"))
        XCTAssertFalse(TabGroupOrder.liveGroupIds(after).contains("g1"))
    }

    /// Fixed-seed generator so a failure reproduces.
    private struct LCG: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
    }

    func testEveryMutationStaysContiguous() {
        var rng = LCG(state: 0x6d656d7465726d)
        for round in 0..<200 {
            let count = Int.random(in: 1...9, using: &rng)
            let groups = ["g1", "g2", "g3"]
            let raw = (0..<count).map { i -> TabGroupEntry in
                let g = Int.random(in: 0...3, using: &rng)
                return TabGroupEntry(tabId: "t\(i)", groupId: g < 3 ? groups[g] : nil)
            }
            let strip = TabGroupOrder.normalized(raw, known: Set(groups))
            XCTAssertTrue(TabGroupOrder.isContiguous(strip), "normalized round \(round): \(render(strip))")
            let pick = strip.shuffled(using: &rng).prefix(Int.random(in: 1...count, using: &rng)).map(\.tabId)
            let added = TabGroupOrder.adding(pick, to: groups.randomElement(using: &rng)!, in: strip)
            XCTAssertTrue(TabGroupOrder.isContiguous(added), "adding round \(round): \(render(added))")
            let removed = TabGroupOrder.removing(pick, in: strip)
            XCTAssertTrue(TabGroupOrder.isContiguous(removed), "removing round \(round): \(render(removed))")
            // A drag: move one tab to a random slot, then apply the drop rule.
            let from = Int.random(in: 0..<count, using: &rng)
            let to = Int.random(in: 0..<count, using: &rng)
            let moved = TabReorder.move(strip, from: from, to: to)
            let dropped = TabGroupOrder.afterDrop([strip[from].tabId], in: moved)
            XCTAssertTrue(TabGroupOrder.isContiguous(dropped),
                          "drop round \(round) \(from)->\(to): \(render(moved)) => \(render(dropped))")
            let ids = raw.map(\.tabId).sorted()
            for (name, result) in [("normalized", strip), ("adding", added), ("removing", removed), ("drop", dropped)] {
                XCTAssertEqual(result.map(\.tabId).sorted(), ids, "\(name) round \(round): no tab lost or duplicated")
            }
        }
    }
}

/// Task 5 review: one group id must never be drawn in two windows, and a tab
/// can only belong to a group of its own workspace.
final class TabGroupRepairTests: XCTestCase {
    private func g(_ id: String, _ ws: String) -> (String, TabGroup) {
        (id, TabGroup(id: id, workspaceId: ws, name: id, color: "#888888"))
    }
    private func w(_ ws: String, _ specs: String...) -> TabGroupWindow {
        TabGroupWindow(workspaceId: ws, entries: specs.map { spec in
            let parts = spec.split(separator: ":").map(String.init)
            return TabGroupEntry(tabId: parts[0], groupId: parts.count > 1 ? parts[1] : nil)
        })
    }
    private func ids(_ windows: [[TabGroupEntry]]) -> [[String]] {
        windows.map { $0.map { e in e.groupId.map { "\(e.tabId):\($0)" } ?? e.tabId } }
    }

    func testTheFirstWindowOfTheOwningWorkspaceKeepsAGroupSeenTwice() {
        let groups = Dictionary(uniqueKeysWithValues: [g("G", "A")])
        let out = TabGroupOrder.repairedAcrossWindows([w("A", "a:G", "b:G"), w("A", "c:G")], groups: groups)
        XCTAssertEqual(ids(out), [["a:G", "b:G"], ["c"]])
    }

    func testAWrongWorkspaceWindowFirstCannotStealTheGroup() {
        // A's window comes first with a stale reference to B's G.
        let groups = Dictionary(uniqueKeysWithValues: [g("G", "B")])
        let out = TabGroupOrder.repairedAcrossWindows([w("A", "x:G"), w("B", "b1:G", "b2:G")], groups: groups)
        XCTAssertEqual(ids(out), [["x"], ["b1:G", "b2:G"]], "B keeps its legitimate group")
    }

    func testUnknownGroupsAreUngroupedAndEachWindowIsContiguous() {
        let groups = Dictionary(uniqueKeysWithValues: [g("G", "A")])
        let out = TabGroupOrder.repairedAcrossWindows([w("A", "a:G", "b", "c:G", "d:gone")], groups: groups)
        XCTAssertEqual(ids(out), [["a:G", "c:G", "b", "d"]])
    }
}

/// Task 7: label drags move a whole group (keeping its id); a dragged
/// multi-selection lands together; New Group's defaults.
final class TabGroupMoveTests: XCTestCase {
    private func e(_ specs: String...) -> [TabGroupEntry] {
        specs.map { spec in
            let parts = spec.split(separator: ":").map(String.init)
            return TabGroupEntry(tabId: parts[0], groupId: parts.count > 1 ? parts[1] : nil)
        }
    }
    private func r(_ entries: [TabGroupEntry]) -> [String] {
        entries.map { entry in entry.groupId.map { "\(entry.tabId):\($0)" } ?? entry.tabId }
    }

    func testMovingAGroupRightPastAnotherGroupKeepsBothIntact() {
        // Drop target index 4 = the slot of h's last member (pre-move).
        let out = TabGroupOrder.movingGroup("g", toEntryIndex: 4, in: e("a:g", "b:g", "x", "c:h", "d:h", "y"))
        XCTAssertEqual(r(out), ["x", "c:h", "d:h", "a:g", "b:g", "y"], "never lands inside h")
    }

    func testMovingAGroupLeftIntoAnotherGroupsRunLandsBeforeIt() {
        let out = TabGroupOrder.movingGroup("g", toEntryIndex: 2, in: e("x", "c:h", "d:h", "a:g", "b:g"))
        XCTAssertEqual(r(out), ["x", "a:g", "b:g", "c:h", "d:h"])
    }

    func testMovingAGroupToTheFrontAndEnd() {
        let strip = e("x", "a:g", "b:g", "y")
        XCTAssertEqual(r(TabGroupOrder.movingGroup("g", toEntryIndex: 0, in: strip)), ["a:g", "b:g", "x", "y"])
        XCTAssertEqual(r(TabGroupOrder.movingGroup("g", toEntryIndex: 3, in: strip)), ["x", "y", "a:g", "b:g"])
    }

    func testMovingSelectionGathersAroundTheDraggedTab() {
        // b was dragged to the end; the selection [b, d] lands there as one
        // block in its own order, then the drop rule applies.
        let out = TabGroupOrder.movingSelection(["b", "d"], anchor: "b", in: e("a", "c", "d", "e", "b"))
        XCTAssertEqual(r(out), ["a", "c", "e", "b", "d"])
    }

    func testMovingSelectionIntoAGroupJoinsIt() {
        let out = TabGroupOrder.movingSelection(["x", "y"], anchor: "x", in: e("a:g", "x", "b:g", "y"))
        XCTAssertEqual(r(out), ["a:g", "x:g", "y:g", "b:g"])
    }

    func testDefaultNameIsTheLowestUnusedNumber() {
        XCTAssertEqual(TabGroupOrder.defaultName(existing: []), "Group 1")
        XCTAssertEqual(TabGroupOrder.defaultName(existing: ["Group 1", "Group 3"]), "Group 2")
        XCTAssertEqual(TabGroupOrder.defaultName(existing: ["Codex"]), "Group 1")
    }

    func testNextColorIsTheFirstUnusedPreset() {
        let presets = ["#a", "#b", "#c"]
        XCTAssertEqual(TabGroupOrder.nextColor(presets: presets, used: ["#a"]), "#b")
        XCTAssertEqual(TabGroupOrder.nextColor(presets: presets, used: ["#a", "#b", "#c"]), "#a", "wraps when all used")
    }

    // 2026-12-14: a gray group box reads as a system segmented control, so
    // a new group never starts out gray; gray stays pickable by hand.
    func testNextColorSkipsAvoidedPresets() {
        let presets = ["#gray", "#a", "#b"]
        XCTAssertEqual(TabGroupOrder.nextColor(presets: presets, used: [], avoid: ["#gray"]), "#a")
        XCTAssertEqual(TabGroupOrder.nextColor(presets: presets, used: ["#a"], avoid: ["#gray"]), "#b")
        XCTAssertEqual(TabGroupOrder.nextColor(presets: presets, used: ["#a", "#b"], avoid: ["#gray"]), "#a",
                       "wraps to the first allowed preset, not the avoided one")
        XCTAssertEqual(TabGroupOrder.nextColor(presets: presets, used: ["#gray", "#a", "#b"], avoid: ["#gray"]), "#a")
        XCTAssertEqual(TabGroupOrder.nextColor(presets: ["#gray"], used: [], avoid: ["#gray"]), "#gray",
                       "falls back to a preset when every one is avoided")
    }
}

/// Task 7 review: a frozen multi-drag dropped on a collapsed label appends
/// in the frozen order, whatever the live preview did.
final class TabGroupAppendTests: XCTestCase {
    private func e(_ specs: String...) -> [TabGroupEntry] {
        specs.map { spec in
            let parts = spec.split(separator: ":").map(String.init)
            return TabGroupEntry(tabId: parts[0], groupId: parts.count > 1 ? parts[1] : nil)
        }
    }
    func testAppendingKeepsTheGivenOrder() {
        // The live preview left C before A; the frozen order is [A, C].
        let out = TabGroupOrder.appending(["a", "c"], to: "g", in: e("b", "c", "a", "x:g", "y:g"))
        XCTAssertEqual(out.map(\.tabId), ["b", "x", "y", "a", "c"])
        XCTAssertEqual(out.map(\.groupId), [nil, "g", "g", "g", "g"])
    }
}
