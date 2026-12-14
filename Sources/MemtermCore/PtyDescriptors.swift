import Darwin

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
}
