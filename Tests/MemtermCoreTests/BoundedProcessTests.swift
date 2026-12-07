import XCTest
@testable import MemtermCore

/// Codex review 2026-12-07: a helper or upload child runs under one deadline;
/// cleanup only ever signals the child it owns while it is still running.
final class BoundedProcessTests: XCTestCase {
    private func sh(_ script: String, input: Data = Data(), deadline: TimeInterval = 5) -> BoundedProcess.Outcome {
        BoundedProcess.run(executable: "/bin/sh", arguments: ["-c", script], input: input,
                           deadline: deadline, killGrace: 1, outputLimit: 1 << 20)
    }

    func testAnOrdinaryRunReturnsItsOutputAndStatus() {
        let outcome = sh("cat; echo done", input: Data("hi\n".utf8))
        XCTAssertEqual(outcome.status, 0)
        XCTAssertEqual(String(decoding: outcome.stdout, as: UTF8.self), "hi\ndone\n")
        XCTAssertFalse(outcome.timedOut)
        XCTAssertFalse(outcome.signalled)
    }

    func testAnExitedChildIsNeverSignalledWhenADescendantHoldsItsOutput() {
        // The shell exits at once; its background child keeps stdout open.
        let start = Date()
        let outcome = sh("(sleep 30) & exit 0", deadline: 1.5)
        XCTAssertTrue(outcome.timedOut, "output never reached EOF in time")
        XCTAssertFalse(outcome.signalled, "the exited child gets no signal")
        XCTAssertEqual(outcome.status, 0)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testAChildIgnoringTerminateIsKilledAndReaped() {
        let start = Date()
        let outcome = sh("trap '' TERM; while :; do sleep 1; done", deadline: 1)
        XCTAssertTrue(outcome.timedOut)
        XCTAssertTrue(outcome.signalled)
        XCTAssertFalse(outcome.running, "reaped")
        XCTAssertLessThan(Date().timeIntervalSince(start), 6)
    }

    func testAChildThatNeverReadsItsInputCannotHangTheWriter() {
        let big = Data(repeating: 0x41, count: 4 << 20)
        let start = Date()
        let outcome = sh("sleep 30", input: big, deadline: 1)
        XCTAssertTrue(outcome.timedOut)
        XCTAssertFalse(outcome.inputWritten)
        XCTAssertLessThan(Date().timeIntervalSince(start), 6)
    }
}
