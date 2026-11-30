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
