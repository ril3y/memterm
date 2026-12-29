import XCTest
import Darwin
@testable import MemtermCore

/// Codex review 2026-12-27 (findings §1): a closed pane left its shell running
/// with the pty master open (SwiftTerm's terminate sends SIGTERM, which an
/// interactive zsh ignores, and closes its DispatchIO gracefully while a read
/// is outstanding), and a shell that did exit was never reaped (terminate
/// cancels SwiftTerm's exit watcher first). ChildReaper owns the pid after
/// terminate: hang up, kill only the same unreaped child after a grace, reap.
final class ChildReaperTests: XCTestCase {
    /// Signals recorded, then delivered for real.
    final class Signals: @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [(pid_t, Int32)] = []
        func record(_ pid: pid_t, _ sig: Int32) -> Int32 {
            lock.lock(); sent.append((pid, sig)); lock.unlock()
            return kill(pid, sig)
        }
        var all: [(pid_t, Int32)] { lock.lock(); defer { lock.unlock() }; return sent }
        func count(_ sig: Int32) -> Int { all.filter { $0.1 == sig }.count }
    }

    final class Finished: @unchecked Sendable {
        private let lock = NSLock()
        private var outcomes: [ChildReaper.Outcome] = []
        let done = DispatchSemaphore(value: 0)
        func add(_ o: ChildReaper.Outcome) { lock.lock(); outcomes.append(o); lock.unlock(); done.signal() }
        var all: [ChildReaper.Outcome] { lock.lock(); defer { lock.unlock() }; return outcomes }
    }

    private func reaper(grace: TimeInterval = 2, _ signals: Signals, _ finished: Finished? = nil) -> ChildReaper {
        let reaper = ChildReaper(grace: grace, poll: 0.05, signal: { signals.record($0, $1) })
        if let finished { reaper.onFinish = { finished.add($0) } }
        return reaper
    }

    /// A child of this test process running `script` under /bin/sh.
    private func spawnShell(_ script: String) -> pid_t {
        var pid: pid_t = 0
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var allSignals = sigset_t(), noSignals = sigset_t()
        sigfillset(&allSignals); sigemptyset(&noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        let argv = cStrings(["/bin/sh", "-c", script])
        defer { argv.forEach { free($0) } }
        XCTAssertEqual(posix_spawn(&pid, "/bin/sh", nil, &attributes, argv, environ), 0)
        return pid
    }

    /// True once waitpid has nothing left for `pid`: reaped, never a zombie.
    private func isGone(_ pid: pid_t) -> Bool {
        var status: Int32 = 0
        return waitpid(pid, &status, WNOHANG) == -1 && errno == ECHILD
    }

    private func cleanUp(_ pid: pid_t) {
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) == 0 { kill(pid, SIGKILL); waitpid(pid, &status, 0) }
    }

    func testPidsThatCouldNeverBeAShellAreRefusedAndNothingIsSignalled() {
        let signals = Signals()
        let reaper = reaper(signals)
        // kill(0) is our process group, kill(-1) everything we may signal,
        // and 1 is launchd: none of them may ever be adopted.
        for pid: pid_t in [0, 1, -1, -42] {
            XCTAssertEqual(reaper.adopt(pid), .refused, "pid \(pid)")
        }
        XCTAssertTrue(signals.all.isEmpty)
    }

    func testAShellAlreadyReapedIsNeverSignalled() {
        // The normal-exit path: SwiftTerm reaped the shell before the pane closed.
        let pid = spawnShell("exit 0")
        var status: Int32 = 0
        XCTAssertEqual(waitpid(pid, &status, 0), pid)
        let signals = Signals()
        XCTAssertEqual(reaper(signals).adopt(pid), .notOurs)
        XCTAssertTrue(signals.all.isEmpty, "a reaped pid may already belong to someone else")
    }

    func testAShellThatAlreadyExitedIsReapedWithoutASignal() {
        let pid = spawnShell("exit 3")
        usleep(300_000)  // exited, not reaped: a zombie
        let signals = Signals()
        XCTAssertEqual(reaper(signals).adopt(pid), .reaped)
        XCTAssertTrue(signals.all.isEmpty)
        XCTAssertTrue(isGone(pid), "no zombie left")
    }

    func testARunningShellIsHungUpAndReapedWithoutAKill() {
        let pid = spawnShell("while :; do sleep 0.05; done")
        defer { cleanUp(pid) }
        let signals = Signals(), finished = Finished()
        XCTAssertEqual(reaper(signals, finished).adopt(pid), .hungUp)
        XCTAssertEqual(finished.done.wait(timeout: .now() + 5), .success, "reaped")
        XCTAssertEqual(finished.all.first, ChildReaper.Outcome(pid: pid, killed: false, reaped: true))
        XCTAssertEqual(signals.count(SIGHUP), 1)
        XCTAssertEqual(signals.count(SIGKILL), 0, "it exited on the hangup")
        XCTAssertTrue(signals.all.allSatisfy { $0.0 == pid }, "only the shell itself is signalled")
        XCTAssertTrue(isGone(pid))
    }

    func testAShellIgnoringTheHangUpIsKilledAfterTheGraceAndReaped() {
        let pid = spawnShell("trap '' HUP TERM; while :; do sleep 0.05; done")
        usleep(300_000)  // let the shell install its trap first
        defer { cleanUp(pid) }
        let signals = Signals(), finished = Finished()
        let start = Date()
        XCTAssertEqual(reaper(grace: 0.4, signals, finished).adopt(pid), .hungUp)
        XCTAssertEqual(finished.done.wait(timeout: .now() + 5), .success, "reaped")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.4, "not killed before the grace")
        XCTAssertEqual(finished.all.first, ChildReaper.Outcome(pid: pid, killed: true, reaped: true))
        XCTAssertEqual(signals.count(SIGKILL), 1)
        XCTAssertTrue(isGone(pid))
    }

    func testAShellThatExitsDuringTheGraceIsNotKilled() {
        let pid = spawnShell("trap 'sleep 0.2; exit 0' HUP; while :; do sleep 0.05; done")
        usleep(300_000)  // let the shell install its trap first
        defer { cleanUp(pid) }
        let signals = Signals(), finished = Finished()
        XCTAssertEqual(reaper(grace: 2, signals, finished).adopt(pid), .hungUp)
        XCTAssertEqual(finished.done.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(signals.count(SIGKILL), 0)
        XCTAssertEqual(finished.all.first?.killed, false)
    }

    func testOnePidHasOneOwner() {
        let pid = spawnShell("trap '' HUP TERM; while :; do sleep 0.05; done")
        usleep(300_000)  // let the shell install its trap first
        defer { cleanUp(pid) }
        let signals = Signals(), finished = Finished()
        let reaper = reaper(grace: 0.3, signals, finished)
        XCTAssertEqual(reaper.adopt(pid), .hungUp)
        XCTAssertEqual(reaper.adopt(pid), .alreadyOwned)
        XCTAssertEqual(reaper.ownedPids, [pid])
        XCTAssertEqual(finished.done.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(signals.count(SIGHUP), 1, "the second adoption sent nothing")
        XCTAssertEqual(finished.all.count, 1)
        XCTAssertEqual(reaper.ownedPids, [], "released once reaped")
    }

    /// The bug itself, end to end on a real pty: an interactive zsh, a pending
    /// 128 KiB read, then exactly what SwiftTerm's terminate() does (graceful
    /// DispatchIO close, SIGTERM, no reap). The master stays open and the shell
    /// keeps running; adopting the pid releases both.
    func testAGracefullyClosedPtyIsReleasedOnceTheAdoptedShellIsGone() throws {
        var master: Int32 = -1, slave: Int32 = -1
        XCTAssertEqual(openpty(&master, &slave, nil, nil, nil), 0)
        let slavePath = String(cString: ptsname(master))
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_addopen(&actions, 0, slavePath, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 1)
        posix_spawn_file_actions_adddup2(&actions, 0, 2)
        var allSignals = sigset_t(), noSignals = sigset_t()
        sigfillset(&allSignals); sigemptyset(&noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                     | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        let argv = cStrings(["-zsh", "-dfi"])
        let envp = cStrings(["TERM=xterm", "HOME=/var/empty", "HISTFILE=/dev/null", "PATH=/usr/bin:/bin"])
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        XCTAssertEqual(posix_spawn(&pid, "/bin/zsh", &actions, &attributes, argv, envp), 0)
        close(slave)  // only the shell holds the slave now, as after forkpty
        defer { cleanUp(pid) }

        let released = DispatchSemaphore(value: 0), prompt = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "pty-test")
        let fd = master
        var io: DispatchIO? = DispatchIO(type: .stream, fileDescriptor: fd, queue: queue) { _ in
            close(fd); released.signal()
        }
        io?.setLimit(lowWater: 1)
        io?.setLimit(highWater: 128 * 1024)
        io?.read(offset: 0, length: 128 * 1024, queue: queue) { _, data, _ in
            if let data, !data.isEmpty { prompt.signal() }
        }
        _ = prompt.wait(timeout: .now() + 3)
        usleep(100_000)
        // SwiftTerm LocalProcess.terminate(): graceful close, SIGTERM, no reap.
        io?.close()
        io = nil
        kill(pid, SIGTERM)
        XCTAssertEqual(released.wait(timeout: .now() + 1), .timedOut, "the bug: master still open")
        var status: Int32 = 0
        XCTAssertEqual(waitpid(pid, &status, WNOHANG), 0, "the bug: the shell ignored TERM and is running")

        let signals = Signals(), finished = Finished()
        XCTAssertEqual(reaper(signals, finished).adopt(pid), .hungUp)
        XCTAssertEqual(finished.done.wait(timeout: .now() + 5), .success, "shell reaped")
        XCTAssertEqual(finished.all.first?.killed, false, "zsh exits on the hangup")
        XCTAssertEqual(released.wait(timeout: .now() + 3), .success, "pending read ended; master closed")
        XCTAssertTrue(isGone(pid))
    }
}

/// NUL-terminated argv/envp for posix_spawn; the caller frees each entry.
private func cStrings(_ strings: [String]) -> [UnsafeMutablePointer<CChar>?] {
    strings.map { strdup($0) } + [nil]
}

/// The counts the pty-release probe leg compares against its baseline.
final class ProcessCensusTests: XCTestCase {
    func testCountsPtyMastersChildrenAndZombiesOfThisProcess() {
        let before = ProcessCensus.take()
        var master: Int32 = -1, slave: Int32 = -1
        XCTAssertEqual(openpty(&master, &slave, nil, nil, nil), 0)
        XCTAssertEqual(ProcessCensus.take().ptyMasters, before.ptyMasters + 1)
        close(slave); close(master)
        XCTAssertEqual(ProcessCensus.take().ptyMasters, before.ptyMasters)

        var live: pid_t = 0, dead: pid_t = 0
        let sleeper = cStrings(["/bin/sh", "-c", "sleep 30"])
        let quitter = cStrings(["/bin/sh", "-c", "exit 0"])
        defer { (sleeper + quitter).forEach { free($0) } }
        XCTAssertEqual(posix_spawn(&live, "/bin/sh", nil, nil, sleeper, environ), 0)
        XCTAssertEqual(posix_spawn(&dead, "/bin/sh", nil, nil, quitter, environ), 0)
        usleep(300_000)
        let during = ProcessCensus.take()
        XCTAssertEqual(during.liveChildren, before.liveChildren + 1)
        XCTAssertEqual(during.zombieChildren, before.zombieChildren + 1)
        var status: Int32 = 0
        kill(live, SIGKILL)
        waitpid(live, &status, 0)
        waitpid(dead, &status, 0)
        XCTAssertEqual(ProcessCensus.take(), before)
    }
}
