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

    func testAChildThatExitsDuringTheTerminateGraceIsNotKilled() {
        // Handles TERM by exiting after a moment, inside the grace period.
        let outcome = BoundedProcess.run(executable: "/bin/sh",
                                         arguments: ["-c", "trap 'sleep 0.3; exit 7' TERM; while :; do sleep 0.1; done"],
                                         input: Data(), deadline: 1, killGrace: 3, outputLimit: 1024)
        XCTAssertTrue(outcome.timedOut)
        XCTAssertTrue(outcome.signalled)
        XCTAssertFalse(outcome.killed, "it exited on TERM; no kill needed")
        XCTAssertEqual(outcome.status, 7)
        XCTAssertFalse(outcome.running)
    }

    /// A chunk producer stuck (a stalled network file) can't hold the caller
    /// past the deadline; whatever it holds is released once, afterwards.
    func testAStuckInputProducerDoesNotHoldTheCaller() {
        final class Held: @unchecked Sendable {
            let release = DispatchSemaphore(value: 0)
            let released = DispatchSemaphore(value: 0)
            deinit { released.signal() }
        }
        var held: Held? = Held()
        let release = held!.release, released = held!.released
        weak var watch = held
        let start = Date()
        let outcome = BoundedProcess.run(executable: "/bin/sh", arguments: ["-c", "cat >/dev/null"],
                                         input: .chunks({ [held] in _ = held?.release.wait(timeout: .now() + 10); return nil }),
                                         deadline: 1, killGrace: 1, outputLimit: 1024)
        held = nil
        XCTAssertLessThan(Date().timeIntervalSince(start), 4, "returned at the deadline")
        XCTAssertTrue(outcome.timedOut)
        XCTAssertNotNil(watch, "still held by the stuck producer")
        release.signal()
        XCTAssertEqual(released.wait(timeout: .now() + 5), .success, "released once the producer finishes")
    }

    override func tearDown() {
        BoundedProcess.Hooks.reset()
        super.tearDown()
    }

    /// Ownership gone (ECHILD): never a numeric TERM or KILL.
    func testLostOwnershipSendsNoSignal() {
        // Reaps the real (short-lived) child first, then reports ECHILD, so
        // the fixture leaves no zombie behind.
        BoundedProcess.Hooks.wait = { pid, _, _ in
            var real: Int32 = 0
            _ = waitpid(pid, &real, 0)
            errno = ECHILD
            return -1
        }
        var signals: [Int32] = []
        BoundedProcess.Hooks.signal = { _, sig in signals.append(sig); return 0 }
        let outcome = sh("exit 0", deadline: 0.5)
        XCTAssertTrue(outcome.ownershipLost)
        XCTAssertEqual(signals, [], "no signal once the child isn't ours")
        XCTAssertFalse(outcome.succeeded)
    }

    /// An interrupted wait is retried and the exit recorded.
    func testAnInterruptedWaitIsRetried() {
        var interrupted = false
        BoundedProcess.Hooks.wait = { pid, status, options in
            if !interrupted { interrupted = true; errno = EINTR; return -1 }
            return waitpid(pid, status, options)
        }
        let outcome = sh("exit 3")
        XCTAssertTrue(interrupted)
        XCTAssertEqual(outcome.status, 3)
        XCTAssertFalse(outcome.ownershipLost)
    }

    /// A read error on an output stream fails the run even with exit 0.
    func testAReadErrorIsNotASuccess() {
        BoundedProcess.Hooks.failReads = true
        let outcome = sh("echo partial; exit 0")
        XCTAssertFalse(outcome.outputComplete)
        XCTAssertFalse(outcome.succeeded)
        BoundedProcess.Hooks.failReads = false
        XCTAssertTrue(sh("echo whole").outputComplete)
    }
}
