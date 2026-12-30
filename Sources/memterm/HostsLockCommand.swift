import Darwin
import Foundation
import MemtermCore

/// `memterm --hosts-lock <file> <command> [args…]`: one login at a time per
/// host (Codex reviews 2026-12-07). A supervisor, not an exec:
///
/// 1. It takes an exclusive flock on `file` without waiting (exit 75 if held).
/// 2. If an earlier attempt's record names a login that may still be running,
///    it starts nothing and exits 76. That means a child that is still live
///    (same pid and start time), or a record it can't read or parse.
/// 3. It publishes its own record, then starts the command gated: the child
///    gets a private startup pipe on descriptor 3 and must read "go" from it
///    before doing anything (the wrapper's elected body does). Only once the
///    child's pid and start time are durably recorded is "go" sent. If
///    anything fails first, or the supervisor dies, the child sees end of
///    file and exits without dialing.
/// 4. It holds the lock until the child exits, reaps it, clears the record
///    and exits with the child's status — or, sooner, until the login is
///    done (founder 2026-12-30): when `MEMTERM_HOSTS_LOCK_READY` names a
///    file and the child writes there the generation socket it is logging
///    in on (`<file without .lock>-<16 hex>`), the record is cleared and the
///    lock released as soon as that socket accepts a connection (OpenSSH
///    listens only after authenticating). A finished login then no longer
///    blocks the next one for as long as its tab lives; the child is still
///    reaped and its status returned.
///
/// SIGINT, SIGQUIT and SIGPIPE are ignored here and restored to their
/// defaults in the child. No signal is sent to any process here. Exits: 73 can't open the lock, 74
/// can't record, 64 bad usage, 71 can't start or reap.
enum HostsLockCommand {
    static func run(_ arguments: [String]) -> Int32 {
        guard arguments.count >= 2 else { return 64 }
        let lockPath = arguments[0]
        let fd = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return 73 }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return errno == EWOULDBLOCK ? 75 : 71 }
        let recordPath = lockPath + ".attempt"
        switch readRecord(recordPath) {
        case .missing:
            break
        case .unreadable:
            diagnose("an earlier login's record can't be read (\(recordPath)); not starting another")
            return 76
        case .record(let supervisor, let child):
            // A live (or undeterminable) child or supervisor: a login may be
            // running. A dead supervisor whose child was never sent "go"
            // never dialed.
            if child.map({ liveness($0) != .gone }) ?? false || liveness(supervisor) != .gone { return 76 }
        }
        guard unlink(recordPath) == 0 || errno == ENOENT else {
            diagnose("can't clear \(recordPath)")
            return 74
        }
        signal(SIGINT, SIG_IGN)
        signal(SIGQUIT, SIG_IGN)
        // A command that exits before "go" closes the gate's read end; the
        // write must fail with EPIPE, not kill the supervisor before it
        // reaps the child and clears the record (CI 2026-12-14).
        signal(SIGPIPE, SIG_IGN)
        guard let me = identity(getpid()), writeRecord(recordPath, supervisor: me, child: nil) else {
            diagnose("can't record this login (\(recordPath)); not starting it")
            return 74
        }

        var gate: [Int32] = [-1, -1]
        guard pipe(&gate) == 0 else { unlink(recordPath); return 71 }
        _ = fcntl(gate[1], F_SETFD, FD_CLOEXEC)
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_adddup2(&actions, gate[0], 3)
        posix_spawn_file_actions_addclose(&actions, gate[1])
        var defaults = sigset_t()
        sigemptyset(&defaults)
        sigaddset(&defaults, SIGINT)
        sigaddset(&defaults, SIGQUIT)
        sigaddset(&defaults, SIGPIPE)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF))
        let command = Array(arguments.dropFirst())
        let argv: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var child: pid_t = 0
        let spawned = posix_spawn(&child, command[0], &actions, &attributes, argv, environ)
        close(gate[0])
        guard spawned == 0 else { close(gate[1]); unlink(recordPath); return 71 }

        // The child waits on the gate. Record exactly who it is, then go.
        guard let childIdentity = identity(child),
              writeRecord(recordPath, supervisor: me, child: childIdentity) else {
            diagnose("can't record the login's process; it will not start")
            close(gate[1])  // end of file: the child exits without dialing
            _ = reap(child)
            unlink(recordPath)
            return 74
        }
        if let pause = ProcessInfo.processInfo.environment["MEMTERM_HOSTS_LOCK_TEST_PAUSE"] {
            // Test seam: hold here (before "go") until the file appears.
            while !FileManager.default.fileExists(atPath: pause) { usleep(20_000) }
        }
        let go = Array("go\n".utf8)
        _ = write(gate[1], go, go.count)
        close(gate[1])
        let ready = ProcessInfo.processInfo.environment["MEMTERM_HOSTS_LOCK_READY"]
        guard let ready, !ready.isEmpty, lockPath.hasSuffix(".lock") else {
            let status = reap(child)
            unlink(recordPath)
            return status
        }
        let base = String(lockPath.dropLast(5))
        while true {
            var raw: Int32 = 0
            let reaped = waitpid(child, &raw, WNOHANG)
            if reaped == child {
                unlink(recordPath)
                return decode(raw)
            }
            if reaped == -1 {
                if errno == EINTR { continue }
                unlink(recordPath)
                return 71
            }
            if let socket = readySocket(ready, base: base), socketAnswers(socket) {
                // The record goes first, so a successor never sees it; then
                // the lock. From here on the path may be a successor's.
                unlink(recordPath)
                _ = flock(fd, LOCK_UN)
                return reap(child)
            }
            usleep(200_000)
        }
    }

    /// The socket the child said it logs in on: exactly `<base>-<16 hex>`.
    private static func readySocket(_ file: String, base: String) -> String? {
        guard let text = try? String(contentsOfFile: file, encoding: .utf8), text.utf8.count <= 1024 else { return nil }
        let path = text.trimmingCharacters(in: .newlines)
        guard path.hasPrefix(base + "-") else { return nil }
        let id = String(path.dropFirst(base.count + 1))
        return HostConnection.isGenerationId(id) ? path : nil
    }

    /// Something listens there (a connect that succeeds; nothing is sent).
    private static func socketAnswers(_ path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (i, byte) in bytes.enumerated() { buffer[i] = byte }
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) == 0 }
        }
    }

    typealias Identity = (pid: pid_t, start: Int64)

    private static func identity(_ pid: pid_t) -> Identity? {
        guard let start = ProcessInspector.startTime(of: pid), start > 0 else { return nil }
        return (pid, start)
    }

    private static func reap(_ child: pid_t) -> Int32 {
        var status: Int32 = 0
        while true {
            if waitpid(child, &status, 0) == child { break }
            if errno == EINTR { continue }
            return 71  // never zero by default
        }
        return decode(status)
    }

    private static func decode(_ status: Int32) -> Int32 {
        (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
    }

    private static func diagnose(_ message: String) {
        FileHandle.standardError.write(Data("memterm: \(message)\n".utf8))
    }

    /// Published atomically; false if it couldn't be written in full.
    private static func writeRecord(_ path: String, supervisor: Identity, child: Identity?) -> Bool {
        let text = "\(supervisor.pid) \(supervisor.start) \(child?.pid ?? 0) \(child?.start ?? 0)\n"
        let staging = path + ".\(getpid())"
        let fd = open(staging, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        let bytes = Array(text.utf8)
        let wrote = write(fd, bytes, bytes.count) == bytes.count && fsync(fd) == 0
        close(fd)
        guard wrote, rename(staging, path) == 0 else { unlink(staging); return false }
        return true
    }

    enum Record {
        case missing
        case unreadable
        case record(supervisor: Identity, child: Identity?)
    }

    static func readRecord(_ path: String) -> Record {
        var info = stat()
        if lstat(path, &info) != 0 { return errno == ENOENT ? .missing : .unreadable }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= 128,
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { return .unreadable }
        let parts = text.split(separator: " ").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count == 4, let sp = Int64(parts[0]), let ss = Int64(parts[1]),
              let cp = Int64(parts[2]), let cs = Int64(parts[3]),
              let supervisorPid = Int32(exactly: sp), let childPid = Int32(exactly: cp),
              supervisorPid > 0, ss > 0, childPid >= 0, cs >= 0 else { return .unreadable }
        let child: Identity? = childPid > 0 && cs > 0 ? (childPid, cs) : nil
        if childPid > 0 && cs == 0 { return .unreadable }
        return .record(supervisor: (supervisorPid, ss), child: child)
    }

    enum Liveness { case live, gone, unknown }

    /// The same start time: live. A different known start, or no such
    /// process (kill 0 → ESRCH, no signal sent): gone. Anything that can't be
    /// determined stays unknown (treated as a login that may be running).
    static func liveness(_ identity: Identity) -> Liveness {
        let start = ProcessInfo.processInfo.environment["MEMTERM_HOSTS_LOCK_TEST_NO_START"] == nil
            ? ProcessInspector.startTime(of: identity.pid) : nil
        if let start { return start == identity.start ? .live : .gone }
        if kill(identity.pid, 0) == -1 && errno == ESRCH { return .gone }
        return .unknown
    }
}
