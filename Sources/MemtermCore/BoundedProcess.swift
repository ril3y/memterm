import Foundation

/// Runs a child (ssh, for Hosts helper calls and uploads) under one deadline
/// (Codex reviews 2026-12-07):
/// - the child is spawned with posix_spawn and inherits no other descriptors;
/// - this runner alone reaps it (waitpid), so its PID stays reserved until
///   reaped, and every signal goes to a child that is ours and not yet reaped;
/// - input is written on its own thread with non-blocking writes;
/// - stdout and stderr are drained as they arrive, each capped;
/// - success needs child exit, the input fully written and both outputs at EOF.
///
/// On a timeout, a child not yet exited gets TERM, then KILL after `killGrace`,
/// and is always reaped. A child that has already exited is never signalled;
/// a descendant holding a pipe open only ends the wait. A stuck input
/// producer can't hold the caller past the deadline: its thread keeps what it
/// captured until it returns, then releases it.
public enum BoundedProcess {
    public struct Outcome: Sendable {
        public var status: Int32?
        public var stdout = Data()
        public var stderr = Data()
        public var stdoutOverflowed = false
        public var timedOut = false
        public var signalled = false
        public var killed = false
        public var running = false
        public var inputWritten = false
        public var launched = false
        /// Both outputs reached a real end of file (no read or poll error).
        public var outputComplete = false
        /// waitpid said the child is no longer ours (ECHILD): nothing was signalled.
        public var ownershipLost = false

        /// Exit 0, input written, both outputs read to EOF, all in time.
        public var succeeded: Bool {
            launched && !timedOut && !ownershipLost && inputWritten && outputComplete
                && status == 0 && !stdoutOverflowed
        }
    }

    /// Test seams for error paths that can't be produced on demand.
    enum Hooks {
        nonisolated(unsafe) static var wait: (pid_t, UnsafeMutablePointer<Int32>, Int32) -> pid_t = { waitpid($0, $1, $2) }
        nonisolated(unsafe) static var signal: (pid_t, Int32) -> Int32 = { kill($0, $1) }
        nonisolated(unsafe) static var failReads = false

        static func reset() {
            wait = { waitpid($0, $1, $2) }
            signal = { kill($0, $1) }
            failReads = false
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
        // Close-on-exec from birth, under the lock terminal starts take: a
        // terminal's child closes nothing before execve and would otherwise
        // hold the stdin writer and delay the EOF this child waits for. The
        // dup2s below still hand this child its copies.
        guard let i = PtyDescriptors.makePipe() else { return outcome }
        guard let o = PtyDescriptors.makePipe() else { closeAll([i.read, i.write]); return outcome }
        guard let e = PtyDescriptors.makePipe() else { closeAll([i.read, i.write, o.read, o.write]); return outcome }
        var inPipe: [Int32] = [i.read, i.write], outPipe: [Int32] = [o.read, o.write], errPipe: [Int32] = [e.read, e.write]

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_adddup2(&actions, inPipe[0], 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)
        // Nothing else of ours leaks into the child; default signal handling.
        var allSignals = sigset_t(), noSignals = sigset_t()
        sigfillset(&allSignals)
        sigemptyset(&noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, executable, &actions, &attributes, argv, environ)
        close(inPipe[0]); close(outPipe[1]); close(errPipe[1])
        guard spawned == 0 else { closeAll([inPipe[1], outPipe[0], errPipe[0]]); return outcome }
        outcome.launched = true

        let writeFd = inPipe[1], outFd = outPipe[0], errFd = errPipe[0]
        _ = fcntl(writeFd, F_SETNOSIGPIPE, 1)
        for fd in [writeFd, outFd, errFd] { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }

        // Writer: owns writeFd; never blocked in write() past the deadline.
        let writer = Flags()
        Thread.detachNewThread {
            defer { close(writeFd); writer.finish() }
            var pending = Data()
            var source = input
            var exhausted = false
            while !writer.cancelled, Date() < until {
                if pending.isEmpty {
                    if exhausted { writer.markDone(); return }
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

        // Reader: owns outFd and errFd; drains both until EOF or cancel.
        let out = Capped(limit: outputLimit), err = Capped(limit: errorLimit)
        let reader = Flags()
        Thread.detachNewThread {
            defer { close(outFd); close(errFd); reader.finish() }
            var open: [Int32: Capped] = [outFd: out, errFd: err]
            var failed = false
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while !open.isEmpty, !reader.cancelled, !failed {
                var fds = open.keys.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
                if poll(&fds, nfds_t(fds.count), 50) < 0 {
                    if errno == EINTR { continue }
                    failed = true
                    break
                }
                for entry in fds where entry.revents != 0 {
                    let count = Hooks.failReads ? -1 : read(entry.fd, &buffer, buffer.count)
                    if Hooks.failReads { errno = EIO }
                    if count > 0 {
                        open[entry.fd]?.append(Data(buffer[0..<count]))
                    } else if count == 0 {
                        open[entry.fd] = nil  // real end of file
                    } else if errno != EAGAIN && errno != EINTR {
                        failed = true
                    }
                }
            }
            // Done only when both streams reached a real end of file.
            if open.isEmpty, !failed { reader.markDone() }
        }

        // The one place that reaps: poll waitpid until exit, input and EOF.
        var status: Int32 = 0
        var exited = false
        var lost = false
        /// Running (0), exited (reaped now), or ownership lost (ECHILD:
        /// this PID is no longer ours to signal). EINTR is retried.
        func reap(blocking: Bool) {
            guard !exited, !lost else { return }
            while true {
                let result = Hooks.wait(pid, &status, blocking ? 0 : WNOHANG)
                if result == pid { exited = true; return }
                if result == 0 { return }
                if errno == EINTR { continue }
                lost = true
                return
            }
        }
        while Date() < until {
            reap(blocking: false)
            if lost || (exited && writer.finished && reader.finished) { break }
            usleep(10_000)
        }
        reap(blocking: false)
        outcome.timedOut = !lost && !(exited && writer.finished && reader.finished)
        writer.cancel()

        if !exited, !lost {
            // Not reaped and still ours: TERM, then KILL, then reap.
            outcome.signalled = true
            _ = Hooks.signal(pid, SIGTERM)
            let graceEnd = Date().addingTimeInterval(killGrace)
            while !exited, !lost, Date() < graceEnd { usleep(10_000); reap(blocking: false) }
            if !exited, !lost {
                outcome.killed = true
                _ = Hooks.signal(pid, SIGKILL)
                reap(blocking: true)
            }
        }
        outcome.ownershipLost = lost
        // A descendant may hold a pipe open: stop reading after a moment.
        let drainEnd = Date().addingTimeInterval(0.5)
        while !reader.finished, Date() < drainEnd { usleep(10_000) }
        reader.cancel()
        outcome.running = !exited && !lost
        outcome.outputComplete = reader.done
        if exited { outcome.status = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f) }
        outcome.stdout = out.data
        outcome.stderr = err.data
        outcome.stdoutOverflowed = out.overflowed
        outcome.inputWritten = writer.done
        return outcome
    }

    private static func closeAll(_ fds: [Int32]) { for fd in fds where fd >= 0 { close(fd) } }

    /// A byte buffer that stops growing at its limit.
    final class Capped: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes = Data()
        private var over = false
        private let limit: Int

        init(limit: Int) { self.limit = limit }

        func append(_ chunk: Data) {
            lock.lock(); defer { lock.unlock() }
            if bytes.count + chunk.count > limit { over = true; return }
            bytes.append(chunk)
        }

        var data: Data { lock.lock(); defer { lock.unlock() }; return bytes }
        var overflowed: Bool { lock.lock(); defer { lock.unlock() }; return over }
    }

    /// A worker's state: cancelled by the runner; done (its job completed)
    /// and finished (its thread is past its work) set by the worker.
    final class Flags: @unchecked Sendable {
        private let lock = NSLock()
        private var isCancelled = false, isDone = false, isFinished = false

        var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return isCancelled }
        var done: Bool { lock.lock(); defer { lock.unlock() }; return isDone }
        var finished: Bool { lock.lock(); defer { lock.unlock() }; return isFinished }
        func cancel() { lock.lock(); isCancelled = true; lock.unlock() }
        func markDone() { lock.lock(); isDone = true; lock.unlock() }
        func finish() { lock.lock(); isFinished = true; lock.unlock() }
    }
}
