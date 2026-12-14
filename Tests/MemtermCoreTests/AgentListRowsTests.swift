import XCTest
@testable import MemtermCore

/// Spec 2026-12-14 (agents by host): the sidebar list folded by default,
/// grouped by host, with a flat All mode; folded parts still show needs-you.
final class AgentListRowsTests: XCTestCase {
    private func a(_ id: String, _ badge: AgentBadge = .working, host: String? = nil, tab: Int = 0) -> AgentListEntry {
        AgentListEntry(paneId: id, kind: .claude, badge: badge, label: id, workspaceName: "w",
                       workspaceOrder: 0, tabOrder: tab, host: host)
    }
    private var sample: [AgentListEntry] {
        AgentList.ordered([a("m1", .none, tab: 0), a("m2", .done, tab: 1),
                           a("z1", .working, host: "zeus", tab: 2), a("z2", .blocked, host: "zeus", tab: 3),
                           a("p1", .none, host: "Pi-garage", tab: 4)])
    }

    func testFoldedByDefaultShowsOnlyTheHeaderWithItsCounts() {
        let state = AgentListViewState()
        XCTAssertFalse(state.sectionOpen)
        XCTAssertEqual(state.mode, .hosts)
        XCTAssertEqual(AgentList.rows(sample, state: state), [.header(open: false, count: 5, needsYou: 1)])
    }

    func testNoAgentsNoRows() {
        XCTAssertEqual(AgentList.rows([], state: AgentListViewState(sectionOpen: true)), [])
    }

    func testOpenHostsModeListsFoldedHostsThisMacFirstThenAlphabetical() {
        let rows = AgentList.rows(sample, state: AgentListViewState(sectionOpen: true))
        XCTAssertEqual(rows, [
            .header(open: true, count: 5, needsYou: 1),
            .modeSwitch(.hosts),
            .host(name: nil, open: false, count: 2, needsYou: 0),
            .host(name: "Pi-garage", open: false, count: 1, needsYou: 0),
            .host(name: "zeus", open: false, count: 2, needsYou: 1),
        ])
    }

    func testAnOpenHostListsItsAgentsNeedsYouFirst() {
        let state = AgentListViewState(sectionOpen: true, openHosts: ["zeus"])
        let rows = AgentList.rows(sample, state: state)
        guard let i = rows.firstIndex(of: .host(name: "zeus", open: true, count: 2, needsYou: 1)) else {
            return XCTFail("no open zeus row in \(rows)")
        }
        XCTAssertEqual(Array(rows[(i + 1)...]).map { row -> String in
            if case .agent(let entry, let showHost) = row { return "\(entry.paneId):\(showHost)" }
            return "?"
        }, ["z2:false", "z1:false"])
    }

    func testThisMacOpensUnderItsOwnKey() {
        let state = AgentListViewState(sectionOpen: true, openHosts: [AgentListViewState.thisMacKey])
        let rows = AgentList.rows(sample, state: state)
        XCTAssertTrue(rows.contains(.host(name: nil, open: true, count: 2, needsYou: 0)))
        XCTAssertTrue(rows.contains { if case .agent(let e, _) = $0 { return e.paneId == "m2" } else { return false } })
    }

    func testAllModeIsTheFlatListWithHostsShown() {
        let rows = AgentList.rows(sample, state: AgentListViewState(sectionOpen: true, mode: .all))
        XCTAssertEqual(rows.prefix(2), [.header(open: true, count: 5, needsYou: 1), .modeSwitch(.all)])
        XCTAssertEqual(rows.dropFirst(2).map { row -> String in
            if case .agent(let entry, let showHost) = row { return "\(entry.paneId):\(showHost)" }
            return "?"
        }, sample.map { "\($0.paneId):true" })
        XCTAssertEqual(sample.first?.paneId, "z2", "needs-you first")
    }

    func testHostNamesForDisplay() {
        XCTAssertEqual(AgentList.hostTitle(nil), "This Mac")
        XCTAssertEqual(AgentList.hostTitle("zeus"), "zeus")
    }

    func testStateRoundTripsAndBadInputFallsBackToDefault() {
        let state = AgentListViewState(sectionOpen: true, mode: .all, openHosts: ["zeus", AgentListViewState.thisMacKey])
        XCTAssertEqual(AgentListViewState(json: state.json), state)
        XCTAssertEqual(AgentListViewState(json: "not json"), AgentListViewState())
        XCTAssertEqual(AgentListViewState(json: nil), AgentListViewState())
    }

    func testGroupedForTheMenuInHostOrder() {
        let groups = AgentList.byHost(sample)
        XCTAssertEqual(groups.map(\.host), [nil, "Pi-garage", "zeus"])
        XCTAssertEqual(groups.last?.entries.map(\.paneId), ["z2", "z1"])
    }
}

/// Codex review 2026-12-14: which host a pane's agent is listed under. The
/// Reopen parser stays strict; this one is for display only and reads any
/// interactive ssh, falling back to an explicit "Remote host" label.
final class AgentHostAttributionTests: XCTestCase {
    private func host(_ args: String...) -> String? { AgentList.agentHost(hostsLabel: nil, argv: args) }

    func testEverydaySSHOptionsStillNameTheHost() {
        XCTAssertEqual(host("ssh", "-i", "~/.ssh/work", "zeus"), "zeus")
        XCTAssertEqual(host("ssh", "-J", "bastion", "zeus"), "zeus")
        XCTAssertEqual(host("ssh", "-p", "2222", "riley@zeus"), "zeus")
        XCTAssertEqual(host("ssh", "-l", "riley", "zeus"), "zeus")
        XCTAssertEqual(host("ssh", "-i~/.ssh/work", "zeus"), "zeus", "a value attached to its flag")
        XCTAssertEqual(host("ssh", "-vAi", "~/.ssh/work", "zeus"), "zeus", "a value flag at the end of a cluster")
        XCTAssertEqual(host("ssh", "-oProxyJump=bastion", "zeus"), "zeus")
        XCTAssertEqual(host("ssh", "-o", "ProxyJump bastion", "-46tt", "zeus"), "zeus")
        XCTAssertEqual(host("ssh", "-L", "8080:localhost:80", "zeus"), "zeus")
        XCTAssertEqual(host("ssh", "-P", "work", "zeus"), "zeus", "-P (tag) takes a value")
        XCTAssertEqual(host("/usr/bin/ssh", "zeus"), "zeus")
    }

    func testARemoteCommandOrEndOfOptionsKeepsTheDestination() {
        XCTAssertEqual(host("ssh", "zeus", "tmux", "attach"), "zeus")
        XCTAssertEqual(host("ssh", "--", "zeus"), "zeus")
    }

    func testURIAndAddressForms() {
        XCTAssertEqual(host("ssh", "ssh://riley@zeus:2222"), "zeus")
        XCTAssertEqual(host("ssh", "ssh://[fe80::1]:22"), "fe80::1")
        XCTAssertEqual(host("ssh", "riley@fe80::1"), "fe80::1")
        XCTAssertEqual(host("ssh", "riley@10.0.0.5"), "10.0.0.5")
    }

    func testSSHWithNoReadableDestinationIsAnUnknownRemoteNotThisMac() {
        XCTAssertEqual(host("ssh"), AgentList.unknownRemoteHost)
        XCTAssertEqual(host("ssh", "-i"), AgentList.unknownRemoteHost)
        XCTAssertEqual(host("ssh", "riley@"), AgentList.unknownRemoteHost)
        XCTAssertEqual(AgentList.unknownRemoteHost, "Remote host")
    }

    func testAHostsTabLabelWinsAndOtherProcessesAreThisMac() {
        XCTAssertEqual(AgentList.agentHost(hostsLabel: "Zeus box", argv: ["ssh", "zeus"]), "Zeus box")
        XCTAssertEqual(AgentList.agentHost(hostsLabel: "Zeus box", argv: nil), "Zeus box")
        XCTAssertNil(host("claude", "--resume", "abc"))
        XCTAssertNil(host("node", "/opt/bin/codex"))
        XCTAssertNil(AgentList.agentHost(hostsLabel: nil, argv: nil), "no foreground process: this Mac")
    }
}
