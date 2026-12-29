import Foundation

/// Owns a closed pane's shell once SwiftTerm lets go of it (Codex review
/// 2026-12-27, findings §1: the live app held 108 shells and 108 pty masters
/// for 52 panes, plus 11 zombies). SwiftTerm's LocalProcess.terminate()
/// closes its DispatchIO gracefully while a read is outstanding, sends
/// SIGTERM (an interactive zsh ignores it), and cancels its own exit watcher
/// before anything reaps. So the shell kept running, the slave stayed open,
/// the read never ended and the master was never closed; a shell that did
/// exit became a zombie nobody waited for.
///
/// After terminate(), the pane hands the pid to this reaper:
/// - one owner per pid: a pid already owned is not adopted again;
/// - a signal only ever goes to a child that waitpid says is still ours and
///   not yet reaped (an unreaped pid can't be reused), so a shell that already
///   exited — SwiftTerm reaps it on a normal exit — is never signalled;
/// - SIGHUP first (and SIGCONT, so a stopped shell sees it), as closing a
///   terminal does: zsh exits and hangs up its jobs, and when the session
///   leader exits the kernel hangs up the pty's foreground group;
/// - SIGKILL only if that same unreaped child is still running after `grace`;
/// - waitpid (EINTR retried) on this reaper's own queue until reaped, so it
///   doesn't depend on the pane, its view or SwiftTerm's LocalProcess.
/// Once the shell is gone the slave side closes, SwiftTerm's pending read
/// ends, and its DispatchIO cleanup closes the master.
public final class ChildReaper: @unchecked Sendable {
    public static let shared = ChildReaper()

    public enum Adoption: Equatable, Sendable {
        /// Not a pid a shell could have (0, 1 or negative): nothing done.
        case refused
        /// Another adoption already owns it: nothing done.
        case alreadyOwned
        /// waitpid says it isn't ours (already reaped, or never our child):
        /// nothing signalled.
        case notOurs
        /// It had already exited: reaped now, nothing signalled.
        case reaped
        /// Running: hung up, and owned here until reaped.
        case hungUp
    }

    /// How an owned pid ended, for tests and diagnostics.
    public struct Outcome: Equatable, Sendable {
        public var pid: pid_t
        public var killed: Bool
        /// false: ownership was lost (ECHILD) instead.
        public var reaped: Bool

        public init(pid: pid_t, killed: Bool, reaped: Bool) {
            self.pid = pid
            self.killed = killed
            self.reaped = reaped
        }
    }

    private struct Entry {
        var killAt: TimeInterval
        var killed = false
        var interval: TimeInterval
    }

    private let grace: TimeInterval
    private let poll: TimeInterval
    private let signal: @Sendable (pid_t, Int32) -> Int32
    private let queue = DispatchQueue(label: "memterm.child-reaper")
    /// Confined to `queue`.
    private var owned: [pid_t: Entry] = [:]
    /// Called on the reaper's queue when an owned pid is finished.
    public var onFinish: (@Sendable (Outcome) -> Void)?

    public init(grace: TimeInterval = 2, poll: TimeInterval = 0.1,
                signal: @escaping @Sendable (pid_t, Int32) -> Int32 = { kill($0, $1) }) {
        self.grace = grace
        self.poll = poll
        self.signal = signal
    }

    /// Takes over `pid`, a child of this process that SwiftTerm no longer
    /// watches. Safe on any thread.
    @discardableResult
    public func adopt(_ pid: pid_t) -> Adoption {
        // kill(0) is our own group, kill(-1) everything we may signal, 1 is launchd.
        guard pid > 1 else { return .refused }
        return queue.sync {
            if owned[pid] != nil { return .alreadyOwned }
            switch observe(pid) {
            case .exited: return .reaped
            case .lost: return .notOurs
            case .running:
                _ = signal(pid, SIGHUP)
                _ = signal(pid, SIGCONT)
                owned[pid] = Entry(killAt: now() + grace, interval: poll)
                schedule(pid)
                return .hungUp
            }
        }
    }

    /// Pids owned and not yet reaped.
    public var ownedPids: [pid_t] { queue.sync { owned.keys.sorted() } }

    private enum State { case running, exited, lost }

    /// Running (unreaped and ours), exited (reaped now), or lost (ECHILD).
    private func observe(_ pid: pid_t) -> State {
        var status: Int32 = 0
        while true {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { return .exited }
            if result == 0 { return .running }
            if errno == EINTR { continue }
            return .lost
        }
    }

    private func schedule(_ pid: pid_t) {
        guard let entry = owned[pid] else { return }
        queue.asyncAfter(deadline: .now() + entry.interval) { [self] in check(pid) }
    }

    private func check(_ pid: pid_t) {
        guard var entry = owned[pid] else { return }
        let state = observe(pid)
        switch state {
        case .exited, .lost:
            owned[pid] = nil
            onFinish?(Outcome(pid: pid, killed: entry.killed, reaped: state == .exited))
        case .running:
            if !entry.killed, now() >= entry.killAt {
                // Still the same child: it hasn't been reaped, so its pid is still ours.
                _ = signal(pid, SIGKILL)
                entry.killed = true
            } else if entry.killed {
                // Past SIGKILL only an uninterruptible wait holds it; check less often.
                entry.interval = min(entry.interval * 2, 5)
            }
            owned[pid] = entry
            schedule(pid)
        }
    }

    private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
}
