import Darwin
import Foundation

/// SwiftTerm's forkpty hands back each tab's pty master without
/// close-on-exec, and the child does not close other descriptors before
/// execve. Unmarked, every shell memterm starts later inherits every open
/// tab's master: a closed tab's terminal stays open in its siblings, its
/// shell never gets a hangup, and after enough of them the machine runs out
/// of ptys (verify run 2026-12-14). Mark each master right after the start.
public enum PtyDescriptors {
    /// Sets FD_CLOEXEC on `fd`. False when the descriptor is not open.
    @discardableResult
    public static func closeOnExec(_ fd: Int32) -> Bool {
        guard fd >= 0 else { return false }
        let flags = fcntl(fd, F_GETFD)
        guard flags >= 0 else { return false }
        return fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0
    }

    /// Marks every open descriptor from 3 up close-on-exec. Runs right
    /// before each terminal start: SwiftTerm's child closes nothing before
    /// execve, so this is what keeps other tabs' masters (including one its
    /// reader still owns after an instant exit) and helper pipes out of the
    /// new shell. Every other child memterm starts passes what it needs by
    /// dup2, which clears the flag on the copy. Returns how many were open.
    @discardableResult
    public static func closeOnExecAll(from lowest: Int32 = 3) -> Int {
        let pid = getpid()
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return 0 }
        let stride = MemoryLayout<proc_fdinfo>.stride
        // Room for descriptors opened between the size query and the list.
        var infos = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 64)
        let bytes = infos.withUnsafeMutableBytes { buffer in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count))
        }
        guard bytes > 0 else { return 0 }
        var open = 0
        for info in infos.prefix(Int(bytes) / stride) {
            open += 1
            if info.proc_fd >= lowest { closeOnExec(info.proc_fd) }
        }
        return open
    }
}
