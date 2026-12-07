import Darwin
import Foundation

/// `memterm --hosts-lock <file> <command> [args…]`: one login at a time per
/// host (Codex reviews 2026-12-07). A supervisor, not an exec:
///
/// 1. It takes an exclusive flock on `file` without waiting (exit 75 if held).
/// 2. If an earlier attempt's record names a login that is still running
///    (same pid and same start time), it starts nothing and exits 76.
///    Its supervisor died, and that login may still be authenticating.
/// 3. It records itself, starts the command as its child, and records the
///    child too. The record is written before anything can dial.
/// 4. It holds the lock until the child exits, reaps it, clears the record
///    and exits with the child's status.
///
/// ssh closes inherited descriptors, so the lock is never left to the child.
/// No signal is sent to any process here; identity is checked, never assumed.
/// Exit 73 if the file can't be opened, 64 for bad usage, 71 if the command
/// can't be started.
enum HostsLockCommand {
    static func run(_ arguments: [String]) -> Int32 {
        guard arguments.count >= 2 else { return 64 }
        let lockPath = arguments[0]
        let fd = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return 73 }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return errno == EWOULDBLOCK ? 75 : 71
        }
        let recordPath = lockPath + ".attempt"
        if let earlier = readRecord(recordPath) {
            // Its login still running, or not yet recorded by a supervisor
            // that died moments ago (identity uncertain): stay pending.
            let recent = (try? FileManager.default.attributesOfItem(atPath: recordPath)[.modificationDate] as? Date)
                .map { Date().timeIntervalSince($0) < 30 } ?? false
            if stillRunning(earlier.child) || (earlier.child.pid == 0 && !stillRunning(earlier.supervisor) && recent)
                || (earlier.child.pid == 0 && stillRunning(earlier.supervisor)) {
                close(fd)
                return 76
            }
        }
        unlink(recordPath)
        // The terminal's Ctrl-C and Ctrl-\ belong to the login (same process
        // group), not to its supervisor.
        signal(SIGINT, SIG_IGN)
        signal(SIGQUIT, SIG_IGN)
        let me = (pid: getpid(), start: ProcessInspector.startTime(of: getpid()) ?? 0)
        writeRecord(recordPath, supervisor: me, child: nil)

        let command = Array(arguments.dropFirst())
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var defaults = sigset_t()
        sigemptyset(&defaults)
        sigaddset(&defaults, SIGINT)
        sigaddset(&defaults, SIGQUIT)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF))
        let argv: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var child: pid_t = 0
        guard posix_spawn(&child, command[0], nil, &attributes, argv, environ) == 0 else {
            unlink(recordPath)
            close(fd)
            return 71
        }
        writeRecord(recordPath, supervisor: me, child: (child, ProcessInspector.startTime(of: child) ?? 0))
        var status: Int32 = 0
        while waitpid(child, &status, 0) == -1 && errno == EINTR {}
        unlink(recordPath)
        close(fd)
        return (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
    }

    typealias Identity = (pid: pid_t, start: Int64)

    private static func writeRecord(_ path: String, supervisor: Identity, child: Identity?) {
        let text = "\(supervisor.pid) \(supervisor.start) \(child?.pid ?? 0) \(child?.start ?? 0)\n"
        let staging = path + ".\(getpid())"
        guard (try? text.write(toFile: staging, atomically: false, encoding: .utf8)) != nil else { return }
        rename(staging, path)
    }

    private static func readRecord(_ path: String) -> (supervisor: Identity, child: Identity)? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let fields = text.split(separator: " ").compactMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard fields.count == 4 else { return nil }
        return ((pid_t(fields[0]), fields[1]), (pid_t(fields[2]), fields[3]))
    }

    /// Same pid *and* same start time: that very process is still running.
    private static func stillRunning(_ identity: Identity) -> Bool {
        guard identity.pid > 0, identity.start > 0 else { return false }
        return ProcessInspector.startTime(of: identity.pid) == identity.start
    }
}
