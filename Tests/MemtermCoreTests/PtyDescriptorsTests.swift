import XCTest
import Darwin
@testable import MemtermCore

/// A tab's pty master must not leak into shells started later: an inherited
/// master keeps the tab's terminal open after memterm closes it, so its shell
/// never gets a hangup (verify run 2026-12-14: 1,300+ orphaned shells held
/// every pty on the machine and new tabs could not start).
final class PtyDescriptorsTests: XCTestCase {
    /// Whether a child started with posix_spawn (no CLOEXEC default, like
    /// forkpty + execve) still has `fd` open.
    private func childSees(_ fd: Int32) -> Bool {
        let script = "[ -e /dev/fd/\(fd) ] && echo open || echo closed"
        var out: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&out), 0)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawn_file_actions_adddup2(&actions, out[1], 1)
        var pid: pid_t = 0
        let args: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sh"), strdup("-c"), strdup(script), nil]
        defer { args.forEach { free($0) } }
        XCTAssertEqual(posix_spawn(&pid, "/bin/sh", &actions, nil, args, nil), 0)
        posix_spawn_file_actions_destroy(&actions)
        close(out[1])
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        var buffer = [UInt8](repeating: 0, count: 64)
        let n = read(out[0], &buffer, buffer.count)
        close(out[0])
        return String(decoding: buffer.prefix(max(0, n)), as: UTF8.self).hasPrefix("open")
    }

    private func openMaster() -> Int32 {
        var master: Int32 = -1
        var slave: Int32 = -1
        XCTAssertEqual(openpty(&master, &slave, nil, nil, nil), 0)
        close(slave)
        return master
    }

    func testAMasterLeaksIntoChildrenUntilMarked() {
        let master = openMaster()
        defer { close(master) }
        XCTAssertTrue(childSees(master), "precondition: an unmarked master is inherited")
        XCTAssertTrue(PtyDescriptors.closeOnExec(master))
        XCTAssertFalse(childSees(master), "a marked master stays out of later children")
    }

    func testABadDescriptorIsReported() {
        XCTAssertFalse(PtyDescriptors.closeOnExec(-1))
    }

    /// Codex review of 7f6e18b: a master SwiftTerm already handed to its
    /// reader (a shell that exited at once) and an upload's pipe writer are
    /// both open but unmarked when the next shell starts. The sweep that runs
    /// before every start keeps both out of that shell, and leaves 0-2 alone.
    func testTheSweepBeforeAStartKeepsMastersAndPipesOutOfTheNextShell() {
        let master = openMaster()
        var upload: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&upload), 0)
        defer { close(master); close(upload[0]); close(upload[1]) }
        XCTAssertTrue(childSees(master), "precondition: unmarked master inherited")
        XCTAssertTrue(childSees(upload[1]), "precondition: unmarked pipe writer inherited")
        XCTAssertTrue(PtyDescriptors.closeOnExecAll())
        XCTAssertFalse(childSees(master))
        XCTAssertFalse(childSees(upload[1]))
        for std: Int32 in 0...2 where fcntl(std, F_GETFD) >= 0 {
            XCTAssertEqual(fcntl(std, F_GETFD) & FD_CLOEXEC, 0, "fd \(std) stays inheritable")
        }
    }

    /// Codex review of af51674 (forced interleaving): a helper creates its
    /// pipe, a terminal forks before the helper marks it, and the terminal's
    /// child keeps the writer, so the helper's reader never sees EOF. Pipe
    /// creation and a terminal start share one lock: the start waits until
    /// the pipe is marked, the reader sees EOF while the terminal lives on.
    func testATerminalStartingWhileAHelperMakesItsPipeNeverGetsTheWriter() {
        var terminalPid: pid_t = 0
        var terminalMaster: Int32 = -1
        let swept = DispatchSemaphore(value: 0)
        let pipeMade = DispatchSemaphore(value: 0)
        let forked = DispatchSemaphore(value: 0)
        let starter = Thread {
            // Built before the fork: the child only calls execv and _exit.
            let args: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/cat"), nil]
            PtyDescriptors.startTerminal {
                // The sweep has run. Codex's order: a helper pipe appears now,
                // then the fork, then the helper marks its pipe.
                swept.signal()
                _ = pipeMade.wait(timeout: .now() + 0.5)
                var master: Int32 = -1
                let pid = forkpty(&master, nil, nil, nil)
                if pid == 0 {
                    execv("/bin/cat", args)
                    _exit(127)
                }
                terminalPid = pid
                terminalMaster = master
                return master
            }
            forked.signal()
        }
        starter.start()
        XCTAssertEqual(swept.wait(timeout: .now() + 5), .success, "the terminal swept")
        guard let pipe = PtyDescriptors.makePipe(afterCreate: {
            pipeMade.signal()
            if forked.wait(timeout: .now() + 0.5) == .success { forked.signal() }
        }) else { return XCTFail("no pipe") }
        XCTAssertEqual(forked.wait(timeout: .now() + 5), .success, "the terminal started")
        defer {
            if terminalPid > 0 { kill(terminalPid, SIGKILL); var st: Int32 = 0; waitpid(terminalPid, &st, 0) }
            if terminalMaster >= 0 { close(terminalMaster) }
            close(pipe.read)
        }
        // Until the child has exec'd it still holds every descriptor of the
        // fork; only what survives exec matters.
        var path = [CChar](repeating: 0, count: 4096)
        let execd = Date().addingTimeInterval(3)
        while Date() < execd {
            if proc_pidpath(terminalPid, &path, UInt32(path.count)) > 0,
               String(cString: path) == "/bin/cat" { break }
            usleep(10_000)
        }
        XCTAssertEqual(String(cString: path), "/bin/cat", "the terminal is running cat")
        XCTAssertEqual(kill(terminalPid, 0), 0, "the terminal is alive")
        close(pipe.write)
        let flags = fcntl(pipe.read, F_GETFL)
        _ = fcntl(pipe.read, F_SETFL, flags | O_NONBLOCK)
        var byte: UInt8 = 0
        var n = -1
        let until = Date().addingTimeInterval(1)
        repeat { n = read(pipe.read, &byte, 1); if n >= 0 { break }; usleep(10_000) } while Date() < until
        XCTAssertEqual(n, 0, "EOF, not \(n) with errno \(errno): the terminal must not hold the writer")
    }

    func testTheSweepReportsSuccess() {
        XCTAssertTrue(PtyDescriptors.closeOnExecAll())
    }
}
