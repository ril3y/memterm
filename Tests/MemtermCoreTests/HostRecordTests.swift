import XCTest
@testable import MemtermCore

/// FR-69 (Hosts spec 2026-12-04): the shared per-workspace record kept on the
/// host and cached on the Mac.
final class HostRecordTests: XCTestCase {
    private let store = "6f1c2b9e-0d4a-4a53-9a51-3c1f0a7e9b10"
    private let ws = "0c7d9a42-5b1e-4f3a-8d2c-9e6b1a4f7c33"
    private let slotA = "a1a1a1a1-0000-4000-8000-000000000001"
    private let slotB = "b2b2b2b2-0000-4000-8000-000000000002"
    private let codexId = "0194b528-4103-7777-8011-321bb813f023"
    private let tab1 = "d4d4d4d4-0000-4000-8000-000000000004"
    private let tab2 = "e5e5e5e5-0000-4000-8000-000000000005"
    private let group1 = "f6f6f6f6-0000-4000-8000-000000000006"

    private func record(revision: Int = 1, parent: String? = nil,
                        slots: [HostPaneSlot]? = nil, tabs: [HostTab]? = nil) -> HostRecord {
        let a = HostPaneSlot(id: slotA, cwd: "/share/work/proj", programName: "codex",
                             agent: HostAgentRef(kind: .codex, sessionId: codexId),
                             observedAt: 1_764_850_000, evidence: .openSessionFile)
        let b = HostPaneSlot(id: slotB, cwd: "/root", programName: nil, agent: nil,
                             observedAt: 1_764_850_000, evidence: .shellCwd)
        return HostRecord(storeId: store, workspaceId: ws, revision: revision, parentDigest: parent,
                          writerId: "11111111-2222-4333-8444-555555555555",
                          changeId: "99999999-8888-4777-8666-555555555555",
                          savedAt: 1_764_850_001, state: .active,
                          workspace: HostWorkspace(
                            name: "QNAP work",
                            tabs: tabs ?? [HostTab(id: tab1, name: "codex", root: .split(vertical: true, fraction: 0.5,
                                                                                first: .slot(slotA), second: .slot(slotB)))],
                            selectedSlot: slotA),
                          slots: slots ?? [a, b])
    }

    // MARK: encoding

    func testCanonicalBytesAreStableAndRoundTrip() throws {
        let r = record()
        let one = try r.canonicalBytes()
        let two = try record().canonicalBytes()
        XCTAssertEqual(one, two, "same record must encode to identical bytes (sorted keys)")
        XCTAssertEqual(try HostRecord.ingest(one, expecting: .init(storeId: store, workspaceId: ws, revision: 1)).record, r)
        XCTAssertEqual(try r.digest(), try record().digest())
        XCTAssertEqual(try r.digest().count, 64, "hex SHA-256")
    }

    func testCanonicalBytesDoNotDependOnSlotOrder() throws {
        let r = record()
        let swapped = record(slots: r.slots.reversed())
        XCTAssertEqual(try r.canonicalBytes(), try swapped.canonicalBytes())
    }

    func testDigestChangesWithContent() throws {
        XCTAssertNotEqual(try record(revision: 1).digest(), try record(revision: 2).digest())
    }

    func testUnknownMajorVersionIsRejectedAsUnsupported() throws {
        var json = String(decoding: try record().canonicalBytes(), as: UTF8.self)
        json = json.replacingOccurrences(of: "\"formatMajor\":1", with: "\"formatMajor\":2")
        XCTAssertThrowsError(try HostRecord.ingest(Data(json.utf8), expecting: .init(storeId: store, workspaceId: ws, revision: nil))) { error in
            XCTAssertEqual(error as? HostRecordError, .unsupportedMajor(2))
        }
    }

    // MARK: validation

    func testAValidRecordPasses() {
        XCTAssertNoThrow(try record().validate())
    }

    func testRelativeOrControlCharacterPathsAreRejected() {
        for bad in ["share/work", "/share/line\nbreak", "/share/\u{1b}[31m", ""] {
            var slots = record().slots
            slots[1] = HostPaneSlot(id: slotB, cwd: bad, programName: nil, agent: nil,
                                    observedAt: 0, evidence: .shellCwd)
            XCTAssertThrowsError(try record(slots: slots).validate(), "cwd \(bad.debugDescription)")
        }
    }

    func testControlCharactersInNamesAreRejected() {
        let tabs = [HostTab(id: tab1, name: "evil\u{07}", root: .split(vertical: true, fraction: 0.5,
                                                           first: .slot(slotA), second: .slot(slotB)))]
        XCTAssertThrowsError(try record(tabs: tabs).validate())
    }

    func testAgentSessionIdMustBeAUuid() {
        var slots = record().slots
        slots[0] = HostPaneSlot(id: slotA, cwd: "/share", programName: "codex",
                                agent: HostAgentRef(kind: .codex, sessionId: "abc; rm -rf /"),
                                observedAt: 0, evidence: .openSessionFile)
        XCTAssertThrowsError(try record(slots: slots).validate())
    }

    func testLayoutMustReferenceEachSlotExactlyOnce() {
        // A slot missing from the layout.
        let missing = [HostTab(id: tab1, name: "t", root: .slot(slotA))]
        XCTAssertThrowsError(try record(tabs: missing).validate())
        // A slot used twice.
        let twice = [HostTab(id: tab1, name: "t", root: .split(vertical: false, fraction: 0.5,
                                                      first: .slot(slotA), second: .slot(slotA))),
                     HostTab(id: tab2, name: "u", root: .slot(slotB))]
        XCTAssertThrowsError(try record(tabs: twice).validate())
        // A layout reference with no slot record.
        let ghost = [HostTab(id: tab1, name: "t", root: .split(vertical: true, fraction: 0.5,
                                                      first: .slot(slotA), second: .slot(slotB))),
                     HostTab(id: tab2, name: "u", root: .slot("c3c3c3c3-0000-4000-8000-000000000003"))]
        XCTAssertThrowsError(try record(tabs: ghost).validate())
    }

    func testSelectedSlotMustExist() {
        var r = record()
        r.workspace.selectedSlot = "c3c3c3c3-0000-4000-8000-000000000003"
        XCTAssertThrowsError(try r.validate())
    }

    func testSplitFractionAndDepthAreBounded() {
        let badFraction = [HostTab(id: tab1, name: "t", root: .split(vertical: true, fraction: 1.5,
                                                            first: .slot(slotA), second: .slot(slotB)))]
        XCTAssertThrowsError(try record(tabs: badFraction).validate())
        var node = HostSplitNode.slot(slotB)
        for _ in 0..<(HostRecord.maxSplitDepth + 1) {
            node = .split(vertical: true, fraction: 0.5, first: node, second: .slot(slotB))
        }
        XCTAssertThrowsError(try record(tabs: [HostTab(id: tab1, name: "t", root: .slot(slotA)),
                                               HostTab(id: tab2, name: "u", root: node)]).validate())
    }

    func testSlotCountIsCapped() {
        let many = (0...HostRecord.maxSlots).map { i in
            HostPaneSlot(id: String(format: "c0c0c0c0-0000-4000-8000-%012d", i), cwd: "/", programName: nil,
                         agent: nil, observedAt: 0, evidence: .shellCwd)
        }
        let tabs = many.map { HostTab(id: tab1, name: "t", root: .slot($0.id)) }
        var r = record(slots: many, tabs: tabs)
        r.workspace.selectedSlot = many[0].id
        XCTAssertThrowsError(try r.validate())
    }

    func testOversizedRecordIsRejected() {
        let long = "/" + String(repeating: "x", count: HostRecord.maxPathBytes + 1)
        var slots = record().slots
        slots[1] = HostPaneSlot(id: slotB, cwd: long, programName: nil, agent: nil,
                                observedAt: 0, evidence: .shellCwd)
        XCTAssertThrowsError(try record(slots: slots).validate())
    }

    func testADeletedTombstoneCarriesNoPayload() throws {
        let t = try HostRecord.tombstone(of: record(revision: 4, parent: String(repeating: "a", count: 64)),
                                         parentDigest: try record(revision: 4).digest(),
                                     writerId: "11111111-2222-4333-8444-555555555555",
                                     changeId: "77777777-8888-4777-8666-555555555555", savedAt: 1)
        XCTAssertEqual(t.state, .deleted)
        XCTAssertEqual(t.revision, 5)
        XCTAssertTrue(t.slots.isEmpty)
        XCTAssertTrue(t.workspace.tabs.isEmpty)
        XCTAssertEqual(t.workspace.name, "")
        XCTAssertNoThrow(try t.validate())
    }

    // MARK: ingress (Codex review)

    private var expect: HostRecord.Expectation { .init(storeId: store, workspaceId: ws, revision: 1) }

    func testIngestReturnsTheDigestOfTheExactBytes() throws {
        let bytes = try record().canonicalBytes()
        let file = try HostRecord.ingest(bytes, expecting: expect)
        XCTAssertEqual(file.digest, HostRecord.digest(of: bytes))
    }

    func testIngestRefusesANewerMinorRatherThanDroppingItsFields() throws {
        var json = String(decoding: try record().canonicalBytes(), as: UTF8.self)
        json = json.replacingOccurrences(of: "\"formatMinor\":0", with: "\"formatMinor\":1")
        json = json.replacingOccurrences(of: "\"revision\":1", with: "\"revision\":1,\"futureField\":true")
        XCTAssertThrowsError(try HostRecord.ingest(Data(json.utf8), expecting: expect)) {
            XCTAssertEqual($0 as? HostRecordError, .newerMinor(1))
        }
        XCTAssertEqual(HostRecord.peekVersion(Data(json.utf8)), HostRecord.Version(major: 1, minor: 1),
                       "the version is still readable for a read-only notice")
    }

    func testIngestValidatesStructure() throws {
        // Decodes fine, but the layout leaves slot B out.
        let bad = record(tabs: [HostTab(id: tab1, name: "t", root: .slot(slotA))])
        let bytes = try bad.canonicalBytes()
        XCTAssertThrowsError(try HostRecord.ingest(bytes, expecting: expect))
    }

    func testIngestRejectsAFileForAnotherStoreWorkspaceOrRevision() throws {
        let bytes = try record().canonicalBytes()
        let other = "aaaaaaaa-0000-4000-8000-00000000000a"
        for e in [HostRecord.Expectation(storeId: other, workspaceId: ws, revision: 1),
                  HostRecord.Expectation(storeId: store, workspaceId: other, revision: 1),
                  HostRecord.Expectation(storeId: store, workspaceId: ws, revision: 2)] {
            XCTAssertThrowsError(try HostRecord.ingest(bytes, expecting: e)) {
                XCTAssertEqual($0 as? HostRecordError, .identityMismatch)
            }
        }
    }

    func testRevisionBoundsMatchTheFilenameAndExhaustionIsReported() throws {
        let parent = String(repeating: "a", count: 64)
        XCTAssertNoThrow(try record(revision: HostRecord.maxRevision, parent: parent).validate())
        XCTAssertThrowsError(try record(revision: HostRecord.maxRevision + 1, parent: parent).validate())
        XCTAssertThrowsError(try record(revision: Int.max, parent: parent).validate())
        XCTAssertNoThrow(try HostStoreLayout(storeRoot: "/s").revisionPath(ws, revision: HostRecord.maxRevision))
        XCTAssertThrowsError(try HostRecord.tombstone(of: record(revision: HostRecord.maxRevision, parent: parent),
                                                      parentDigest: parent, writerId: store, changeId: store,
                                                      savedAt: 0)) {
            XCTAssertEqual($0 as? HostRecordError, .revisionsExhausted)
        }
    }

    func testAnUnprovenObservationCannotNameAnExactSession() {
        for weak in [HostEvidence.shellCwd, .unverified] {
            var slots = record().slots
            slots[0] = HostPaneSlot(id: slotA, cwd: "/share", programName: "codex",
                                    agent: HostAgentRef(kind: .codex, sessionId: codexId),
                                    observedAt: 0, evidence: weak)
            XCTAssertThrowsError(try record(slots: slots).validate(), "\(weak)")
        }
    }

    func testGroupsBootIdAndStorageClassRoundTripAndValidate() throws {
        var slots = record().slots
        slots[0].bootId = "3f1e5c2a-9b7d-4e1f-8a6c-0d2b4f6e8a1c"
        slots[0].providerStorage = .volatile
        let tabs = [HostTab(id: tab1, name: "a", groupId: group1, root: .slot(slotA)),
                    HostTab(id: tab2, name: "b", root: .slot(slotB))]
        var r = record(slots: slots, tabs: tabs)
        r.workspace.groups = [HostTabGroup(id: group1, name: "Driver", color: "#e5734a", collapsed: false)]
        XCTAssertNoThrow(try r.validate())
        let back = try HostRecord.ingest(try r.canonicalBytes(), expecting: expect).record
        XCTAssertEqual(back, r)
        XCTAssertEqual(back.slots.first { $0.id == slotA }?.providerStorage, .volatile)

        var unknownGroup = r
        unknownGroup.workspace.tabs[1].groupId = "abababab-0000-4000-8000-0000000000ab"
        XCTAssertThrowsError(try unknownGroup.validate())
        var emptyGroup = r
        emptyGroup.workspace.tabs[0].groupId = nil
        XCTAssertThrowsError(try emptyGroup.validate(), "a group no tab names is not saved")
        var badColor = r
        badColor.workspace.groups[0].color = "red; x"
        XCTAssertThrowsError(try badColor.validate())
        var dupTab = r
        dupTab.workspace.tabs[1].id = tab1
        XCTAssertThrowsError(try dupTab.validate())
        var badBoot = r
        badBoot.slots[0].bootId = "boot id with spaces"
        XCTAssertThrowsError(try badBoot.validate())
    }
}
