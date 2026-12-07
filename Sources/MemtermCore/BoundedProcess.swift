import Foundation

/// Runs a child (ssh, for Hosts helper calls and uploads) under one deadline
/// (Codex reviews 2026-12-07):
/// - input is written on its own thread, without ever blocking past the deadline;
/// - stdout and stderr are read as they arrive, each capped;
/// - success needs child exit, the input fully written and both outputs at EOF.
///
/// On a timeout only a child this run still owns and that is still running is
/// signalled: terminate first, then kill after `killGrace`. Once its exit has
/// been seen it is never signalled again (a descendant holding a pipe open
/// only ends the wait).
public enum BoundedProcess {
    public struct Outcome: Sendable {
        public var status: Int32?
        public var stdout = Data()
        public var stderr = Data()
        public var stdoutOverflowed = false
        public var timedOut = false
        public var signalled = false
        public var running = false
        public var inputWritten = false
        public var launched = false

        /// Exit 0, input written, everything read in time.
        public var succeeded: Bool {
            launched && !timedOut && inputWritten && status == 0 && !stdoutOverflowed
        }
    }

    public enum Input: Sendable {
        case data(Data)
        /// Streams bytes: called repeatedly for the next chunk (nil when done,
        /// throw to fail).
        case chunks(@Sendable () throws -> Data?)
    }

    public static func run(executable: String, arguments: [String], input: Data, deadline: TimeInterval,
                           killGrace: TimeInterval = 3, outputLimit: Int, errorLimit: Int = 64 * 1024) -> Outcome {
        run(executable: executable, arguments: arguments, input: .data(input), deadline: deadline,
            killGrace: killGrace, outputLimit: outputLimit, errorLimit: errorLimit)
    }

    public static func run(executable: String, arguments: [String], input: Input, deadline: TimeInterval,
                           killGrace: TimeInterval = 3, outputLimit: Int, errorLimit: Int = 64 * 1024) -> Outcome {
        var outcome = Outcome()
        let until = Date().addingTimeInterval(deadline)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        let out = Capped(limit: outputLimit), err = Capped(limit: errorLimit)
        let outEOF = DispatchSemaphore(value: 0), errEOF = DispatchSemaphore(value: 0)
        stdout.fileHandleForReading.readabilityHandler = { h in
            let c = h.availableData
            if c.isEmpty { h.readabilityHandler = nil; outEOF.signal() } else { out.append(c) }
        }
        stderr.fileHandleForReading.readabilityHandler = { h in
            let c = h.availableData
            if c.isEmpty { h.readabilityHandler = nil; errEOF.signal() } else { err.append(c) }
        }
        let exit = ExitState()
        process.terminationHandler = { _ in exit.markExited() }
        do { try process.run() } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            return outcome
        }
        outcome.launched = true

        // Non-blocking writer: never stuck in write() past the deadline, even
        // if nothing reads (or a descendant holds the pipe open).
        let writeFd = stdin.fileHandleForWriting.fileDescriptor
        _ = fcntl(writeFd, F_SETNOSIGPIPE, 1)
        _ = fcntl(writeFd, F_SETFL, fcntl(writeFd, F_GETFL) | O_NONBLOCK)
        let writer = WriterState()
        Thread.detachNewThread {
            defer { try? stdin.fileHandleForWriting.close(); writer.finish() }
            var pending = Data()
            var source = input
            var exhausted = false
            while !writer.cancelled, Date() < until {
                if pending.isEmpty {
                    if exhausted { writer.markWritten(); return }
                    switch source {
                    case .data(let bytes):
                        pending = bytes
                        exhausted = true
                        source = .data(Data())
                    case .chunks(let next):
                        do {
                            if let chunk = try next() { pending = chunk } else { exhausted = true }
                        } catch { return }
                    }
                    continue
                }
                let wrote = pending.withUnsafeBytes { write(writeFd, $0.baseAddress, $0.count) }
                if wrote > 0 {
                    pending.removeFirst(wrote)
                } else if wrote < 0, errno == EAGAIN || errno == EINTR {
                    usleep(5_000)
                } else {
                    return  // EPIPE: the reader is gone
                }
            }
        }

        func remaining() -> DispatchTime { .now() + max(0, until.timeIntervalSinceNow) }
        let exitedInTime = exit.wait(until: remaining())
        let writtenInTime = writer.done.wait(timeout: remaining()) == .success
        let outInTime = outEOF.wait(timeout: remaining()) == .success
        let errInTime = errEOF.wait(timeout: remaining()) == .success
        outcome.timedOut = !(exitedInTime && writtenInTime && outInTime && errInTime)
        writer.cancel()

        if outcome.timedOut, !exit.exited, process.isRunning {
            // Ours and still running: terminate, then kill.
            outcome.signalled = true
            process.terminate()
            if !exit.wait(until: .now() + killGrace), !exit.exited, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = exit.wait(until: .now() + 2)
            }
        }
        if !writer.finished { _ = writer.done.wait(timeout: .now() + 1) }
        stdout.fileHandleForReading.readabilityHandler = nil
        stderr.fileHandleForReading.readabilityHandler = nil
        outcome.running = process.isRunning
        if exit.exited { outcome.status = process.terminationStatus }
        outcome.stdout = out.data
        outcome.stderr = err.data
        outcome.stdoutOverflowed = out.overflowed
        outcome.inputWritten = writer.written
        return outcome
    }

    /// A byte buffer that stops growing at its limit.
    final class Capped: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes = Data()
        private(set) var overflowed = false
        private let limit: Int

        init(limit: Int) { self.limit = limit }

        func append(_ chunk: Data) {
            lock.lock(); defer { lock.unlock() }
            if bytes.count + chunk.count > limit { overflowed = true; return }
            bytes.append(chunk)
        }

        var data: Data { lock.lock(); defer { lock.unlock() }; return bytes }
    }

    /// Repeatable: whether the child's exit has been seen, and a wait for it.
    final class ExitState: @unchecked Sendable {
        private let condition = NSCondition()
        private var seen = false

        func markExited() {
            condition.lock(); seen = true; condition.broadcast(); condition.unlock()
        }

        var exited: Bool { condition.lock(); defer { condition.unlock() }; return seen }

        func wait(until deadline: DispatchTime) -> Bool {
            let date = Date().addingTimeInterval(Double(Int64(deadline.uptimeNanoseconds) - Int64(DispatchTime.now().uptimeNanoseconds)) / 1e9)
            condition.lock(); defer { condition.unlock() }
            while !seen { if !condition.wait(until: date) { return seen } }
            return true
        }
    }

    final class WriterState: @unchecked Sendable {
        private let lock = NSLock()
        private var isCancelled = false
        private var isWritten = false
        private var isFinished = false
        let done = DispatchSemaphore(value: 0)

        var finished: Bool { lock.lock(); defer { lock.unlock() }; return isFinished }

        var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return isCancelled }
        var written: Bool { lock.lock(); defer { lock.unlock() }; return isWritten }
        func cancel() { lock.lock(); isCancelled = true; lock.unlock() }
        func markWritten() { lock.lock(); isWritten = true; lock.unlock() }
        func finish() { lock.lock(); isFinished = true; lock.unlock(); done.signal() }
    }
}
