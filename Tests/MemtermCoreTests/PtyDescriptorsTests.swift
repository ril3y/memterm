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
        let args = ["/bin/sh", "-c", script].map { strdup($0) } + [nil]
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
}
