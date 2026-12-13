import XCTest
@testable import MemtermCore

/// Restore All's hand-off to a pane's zsh (Codex review 2026-12-13).
final class RestoreHandoffTests: XCTestCase {

    func testReportsParse() {
        XCTAssertEqual(RestoreHandoff.parse("restore-widget=1"), .widgetReady)
        XCTAssertEqual(RestoreHandoff.parse("restore=armed;id=AB-12"), .armed(id: "AB-12"))
        XCTAssertEqual(RestoreHandoff.parse("restore=ran;id=AB-12"), .ran(id: "AB-12"))
        XCTAssertEqual(RestoreHandoff.parse("restore=skipped;id=AB-12"), .skipped(id: "AB-12"))
        XCTAssertNil(RestoreHandoff.parse("restore=ran"), "no id: from nobody")
        XCTAssertNil(RestoreHandoff.parse("restore=ran;id="))
        XCTAssertNil(RestoreHandoff.parse("restore=ran;id=a b"))
        XCTAssertNil(RestoreHandoff.parse("restore=exploded;id=x"))
    }

    /// A completion nobody asked for changes nothing.
    func testAnUnsolicitedReportDoesNothing() {
        XCTAssertEqual(RestoreHandoff.effect(of: .ran(id: "x"), pending: nil, inputCount: 0), .init())
        XCTAssertEqual(RestoreHandoff.effect(of: .armed(id: "x"), pending: nil, inputCount: 0), .init())
    }

    /// An older hand-off's report, after a newer one, changes nothing.
    func testAnOlderHandoffsReportDoesNothing() {
        let newer = RestoreHandoff(id: "new", command: "codex resume 1", inputCount: 0)
        XCTAssertEqual(RestoreHandoff.effect(of: .ran(id: "old"), pending: newer, inputCount: 0), .init())
        XCTAssertEqual(RestoreHandoff.effect(of: .armed(id: "old"), pending: newer, inputCount: 0), .init())
        XCTAssertEqual(RestoreHandoff.effect(of: .ran(id: "new"), pending: newer, inputCount: 0),
                       .init(clearOffer: "codex resume 1", finished: true),
                       "the offer to clear is the one handed off; the pane clears it only if still armed")
    }

    func testTheMarkerOnlyIfNothingWasTyped() {
        let handoff = RestoreHandoff(id: "h", command: "claude --resume 1", inputCount: 3)
        XCTAssertTrue(RestoreHandoff.effect(of: .armed(id: "h"), pending: handoff, inputCount: 3).sendMarker)
        XCTAssertFalse(RestoreHandoff.effect(of: .armed(id: "h"), pending: handoff, inputCount: 4).sendMarker)
        XCTAssertEqual(RestoreHandoff.effect(of: .skipped(id: "h"), pending: handoff, inputCount: 3), .init(finished: true))
    }

    /// The shell went away between open and write: the write fails with
    /// EPIPE and this process is still here (no SIGPIPE).
    func testALostReaderIsAFailedSendNotASignal() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-handoff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("p.restore").path
        XCTAssertEqual(mkfifo(path, 0o600), 0)
        let reader = open(path, O_RDONLY | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(reader, 0)
        let writer = open(path, O_WRONLY | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(writer, 0)
        close(reader)  // the last reader is gone
        defer { close(writer) }
        XCTAssertFalse(RestoreHandoff.write(Array("x\n".utf8), toFifo: writer))
        // Still running: a SIGPIPE would have ended the test process.
    }

    func testSendDeliversOneRecordAndRefusesNonFifos() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-handoff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("p.restore").path
        let handoff = RestoreHandoff(id: "H-1", command: "codex resume 1", inputCount: 0)
        XCTAssertFalse(handoff.send(toPipe: path, folder: "/w"), "no pipe, nothing sent")
        FileManager.default.createFile(atPath: path, contents: nil)
        XCTAssertFalse(handoff.send(toPipe: path, folder: "/w"), "a plain file is not the shell's pipe")
        try FileManager.default.removeItem(atPath: path)
        XCTAssertEqual(mkfifo(path, 0o600), 0)
        XCTAssertFalse(handoff.send(toPipe: path, folder: "/w"), "no shell reading it")
        let reader = open(path, O_RDONLY | O_NONBLOCK)
        defer { close(reader) }
        XCTAssertTrue(handoff.send(toPipe: path, folder: "/w"))
        var buffer = [UInt8](repeating: 0, count: 256)
        let n = read(reader, &buffer, buffer.count)
        XCTAssertEqual(String(decoding: buffer.prefix(max(n, 0)), as: UTF8.self), "H-1\n/w\ncodex resume 1\n")
        XCTAssertFalse(handoff.send(toPipe: path, folder: "/w\nx"), "a folder with a newline is never sent")
    }
}

/// Codex review 2026-12-13: an offer staged after a hand-off (same text or
/// not) is never touched by the old hand-off's reports.
final class RestoreOfferSlotTests: XCTestCase {
    func testASameTextOfferStagedAfterAHandoffIsLeftAlone() {
        var slot = RestoreOfferSlot(offer: "claude --continue")
        let a = RestoreHandoff(id: "A", command: "claude --continue", inputCount: 0)
        slot.handoff = a
        slot.offer = "claude --continue"  // an extension stages offer B, same text
        XCTAssertNil(slot.handoff, "staging an offer ends the hand-off")
        XCTAssertFalse(slot.receive(.armed(id: "A"), inputCount: 0), "no marker for the old hand-off")
        XCTAssertFalse(slot.receive(.ran(id: "A"), inputCount: 0))
        XCTAssertEqual(slot.offer, "claude --continue", "offer B stays for ⌘R")
    }

    func testTheHandoffsOwnRunClearsItsOffer() {
        var slot = RestoreOfferSlot(offer: "codex resume 1")
        slot.handoff = RestoreHandoff(id: "A", command: "codex resume 1", inputCount: 2)
        XCTAssertTrue(slot.receive(.armed(id: "A"), inputCount: 2))
        XCTAssertFalse(slot.receive(.ran(id: "A"), inputCount: 2))
        XCTAssertNil(slot.offer)
        XCTAssertNil(slot.handoff)
    }

    func testASkipKeepsTheOffer() {
        var slot = RestoreOfferSlot(offer: "codex resume 1")
        slot.handoff = RestoreHandoff(id: "A", command: "codex resume 1", inputCount: 0)
        XCTAssertFalse(slot.receive(.skipped(id: "A"), inputCount: 0))
        XCTAssertEqual(slot.offer, "codex resume 1")
        XCTAssertNil(slot.handoff)
    }
}
