import Darwin
import Foundation

/// SwiftTerm's forkpty hands back each tab's pty master without
/// close-on-exec, and the child does not close other descriptors before
/// execve. Unmarked, every shell memterm starts later inherits every open
/// tab's master: a closed tab's terminal stays open in its siblings, its
/// shell never gets a hangup, and after enough of them the machine runs out
/// of ptys (verify run 2026-12-14). It would also hold a helper's pipe
/// writer and delay the EOF that helper's child waits for.
///
/// Rule: a terminal starts only through `startTerminal` (sweep, start, mark
/// the new master), and a helper pipe is made only through `makePipe`
/// (create, mark). Both take one lock, so no descriptor can be created
/// between a sweep and the fork it protects. Helper I/O and waits stay
/// outside the lock.
public enum PtyDescriptors {
    private static let spawnLock = NSLock()

    /// Sets FD_CLOEXEC on `fd`. False when the descriptor is not open or the
    /// flag could not be set.
    @discardableResult
    public static func closeOnExec(_ fd: Int32) -> Bool {
        guard fd >= 0 else { return false }
        let flags = fcntl(fd, F_GETFD)
        guard flags >= 0 else { return false }
        return fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0
    }

    /// Marks every open descriptor from 3 up close-on-exec. False when the
    /// list could not be read or a descriptor that is still open could not be
    /// marked (one that closed while the list was read is fine).
    @discardableResult
    public static func closeOnExecAll(from lowest: Int32 = 3) -> Bool {
        let pid = getpid()
        let stride = MemoryLayout<proc_fdinfo>.stride
        var capacity = max(64, Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)) / stride + 64)
        for _ in 0..<4 {
            var infos = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
            let bytes = infos.withUnsafeMutableBytes { buffer in
                Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count)))
            }
            guard bytes > 0 else { return false }
            // A full buffer may have cut the list short: read it again, bigger.
            if bytes >= capacity * stride { capacity *= 2; continue }
            var ok = true
            for info in infos.prefix(bytes / stride) where info.proc_fd >= lowest {
                if closeOnExec(info.proc_fd) { continue }
                // Closed since the list was read: nothing to protect.
                if fcntl(info.proc_fd, F_GETFD) < 0, errno == EBADF { continue }
                ok = false
            }
            return ok
        }
        return false
    }

    /// Starts a terminal: every open descriptor marked first, then `start`
    /// (which forks and returns the new master, or nil), then the new master
    /// marked. False when the sweep or the mark failed: the terminal may have
    /// been given something it should not hold, and the caller says so.
    @discardableResult
    public static func startTerminal(_ start: () -> Int32?) -> Bool {
        spawnLock.lock()
        defer { spawnLock.unlock() }
        let swept = closeOnExecAll()
        guard let master = start(), master >= 0 else { return swept }
        return closeOnExec(master) && swept
    }

    /// A pipe whose two ends are already close-on-exec; nil when it could not
    /// be made or protected. `afterCreate` is a test seam between the two.
    public static func makePipe(afterCreate: () -> Void = {}) -> (read: Int32, write: Int32)? {
        spawnLock.lock()
        defer { spawnLock.unlock() }
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return nil }
        afterCreate()
        guard closeOnExec(ends[0]), closeOnExec(ends[1]) else {
            close(ends[0]); close(ends[1])
            return nil
        }
        return (ends[0], ends[1])
    }
}
