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
        var inPipe: [Int32] = [-1, -1], outPipe: [Int32] = [-1, -1], errPipe: [Int32] = [-1, -1]
        guard pipe(&inPipe) == 0 else { return outcome }
        guard pipe(&outPipe) == 0 else { closeAll(inPipe); return outcome }
        guard pipe(&errPipe) == 0 else { closeAll(inPipe + outPipe); return outcome }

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
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while !open.isEmpty, !reader.cancelled {
                var fds = open.keys.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
                guard poll(&fds, nfds_t(fds.count), 50) >= 0 || errno == EINTR else { break }
                for entry in fds where entry.revents != 0 {
                    let count = read(entry.fd, &buffer, buffer.count)
                    if count > 0 {
                        open[entry.fd]?.append(Data(buffer[0..<count]))
                    } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                        open[entry.fd] = nil
                    }
                }
            }
            if open.isEmpty { reader.markDone() }
        }

        // The one place that reaps: poll waitpid until exit, input and EOF.
        var status: Int32 = 0
        var exited = false
        func reap(blocking: Bool) {
            guard !exited else { return }
            let result = waitpid(pid, &status, blocking ? 0 : WNOHANG)
            if result == pid { exited = true }
        }
        while Date() < until {
            reap(blocking: false)
            if exited, writer.finished, reader.finished { break }
            usleep(10_000)
        }
        reap(blocking: false)
        outcome.timedOut = !(exited && writer.finished && reader.finished)
        writer.cancel()

        if !exited {
            // Not reaped, so this PID is still ours: TERM, then KILL.
            outcome.signalled = true
            kill(pid, SIGTERM)
            let graceEnd = Date().addingTimeInterval(killGrace)
            while !exited, Date() < graceEnd { usleep(10_000); reap(blocking: false) }
            if !exited {
                outcome.killed = true
                kill(pid, SIGKILL)
                reap(blocking: true)
            }
        }
        // A descendant may hold a pipe open: stop reading after a moment.
        let drainEnd = Date().addingTimeInterval(0.5)
        while !reader.finished, Date() < drainEnd { usleep(10_000) }
        reader.cancel()
        outcome.running = !exited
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
