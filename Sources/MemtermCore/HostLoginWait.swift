import Foundation

/// A Hosts tab waiting for another tab's login (one login per host at a time,
/// `memterm --hosts-lock`) says *which* tab holds it, and Enter takes the
/// person there. A login no tab owns any more (its supervisor or its tab's
/// shell died while ssh lingered: a phantom) can be ended from the waiting
/// tab with Enter, so a stuck login never blocks a host for good.
///
/// The wrapper and the app talk through files in the pane's private wake
/// folder (0700, owned by this user):
/// - `blocked`: the wrapper is waiting on the lock (it removes it after).
/// - `holder`: one line the app writes, shown after "Waiting for the
///   <host> login ".
/// - `goto`: the wrapper's request, made when Enter is pressed there.
public enum HostLoginWait {
    public static let blockedFile = "blocked"
    public static let holderFile = "holder"
    public static let gotoFile = "goto"

    public enum Holder: Equatable, Sendable {
        /// One of this app's tabs is logging in.
        case tab(paneId: String)
        /// Some other live process runs it (another copy of memterm): never
        /// ended from here.
        case otherCopy
        /// No tab owns it any more.
        case orphan
        /// Nothing recorded (yet), or nothing of it is running.
        case unknown
    }

    /// What the lock's record says, checked against the live processes.
    public struct LockState: Equatable, Sendable {
        public var supervisorAlive: Bool
        /// The supervisor's parent: a pane's wrapper shell when a tab runs it.
        public var supervisorParent: Int32?
        public var childAlive: Bool

        public init(supervisorAlive: Bool, supervisorParent: Int32?, childAlive: Bool) {
            self.supervisorAlive = supervisorAlive
            self.supervisorParent = supervisorParent
            self.childAlive = childAlive
        }
    }

    /// `paneOwning`: the pane whose wrapper shell has that pid, if it is ours.
    public static func classify(_ lock: LockState?, paneOwning: (Int32) -> String?) -> Holder {
        guard let lock else { return .unknown }
        guard lock.supervisorAlive else { return lock.childAlive ? .orphan : .unknown }
        // Codex review 2026-12-27 §5: no parent pid means the lookup failed
        // (sysctl) or the supervisor just exited, which is not evidence that
        // no tab owns it; only a supervisor reparented to launchd is a phantom.
        guard let parent = lock.supervisorParent else { return .unknown }
        guard parent > 1 else { return .orphan }
        if let pane = paneOwning(parent) { return .tab(paneId: pane) }
        return .otherCopy
    }

    /// The text after "Waiting for the <host> login ".
    public static func describe(_ holder: Holder, tabName: String?, workspaceName: String?) -> String {
        switch holder {
        case .tab:
            let tab = clean(tabName ?? "", limit: 60)
            let space = clean(workspaceName ?? "", limit: 40)
            return "in the tab \u{201C}\(tab)\u{201D}" + (space.isEmpty ? "" : " (\(space))") + ". Press Enter to go there."
        case .orphan:
            return "that no tab owns any more (it may be stuck). Press Enter to end it and log in here."
        case .otherCopy:
            return "in another copy of memterm. Finish or close it there."
        case .unknown:
            return "in another tab..."
        }
    }

    /// Printable and on one line: C0, DEL and C1 controls and line breaks
    /// removed, cut to `limit` characters with an ellipsis.
    static func clean(_ text: String, limit: Int) -> String {
        let kept = String(String.UnicodeScalarView(text.unicodeScalars.filter { scalar in
            !(scalar.value < 0x20 || (0x7f...0x9f).contains(scalar.value) || scalar.properties.generalCategory == .lineSeparator
              || scalar.properties.generalCategory == .paragraphSeparator)
        }))
        return kept.count > limit ? String(kept.prefix(limit - 1)) + "\u{2026}" : kept
    }
}

// MARK: Ending a phantom login (Codex review 2026-12-27 §5)

extension HostLoginWait {
    /// A process as the lock's record names it: pid and start time.
    public struct ProcessIdentity: Equatable, Sendable {
        public var pid: Int32
        public var start: Int64
        public init(pid: Int32, start: Int64) {
            self.pid = pid
            self.start = start
        }
    }

    /// The lock's record: its supervisor and, once started, the ssh child.
    public struct LockRecord: Equatable, Sendable {
        public var supervisor: ProcessIdentity
        public var child: ProcessIdentity?
        public init(supervisor: ProcessIdentity, child: ProcessIdentity?) {
            self.supervisor = supervisor
            self.child = child
        }
    }

    /// What ending a phantom needs from the system (the app passes the real
    /// reads and kill; tests pass fakes).
    public struct OrphanEndSystem {
        /// The lock's record as it is now (nil: missing or unreadable).
        public var readRecord: () -> LockRecord?
        /// The record's processes checked against the live ones.
        public var lockState: (LockRecord) -> LockState
        /// Running now with the same pid and start time.
        public var isLive: (ProcessIdentity) -> Bool
        /// memterm's ssh for this host (its control socket).
        public var isLoginChild: (ProcessIdentity) -> Bool
        /// memterm's lock supervisor for this host.
        public var isLoginSupervisor: (ProcessIdentity) -> Bool
        public var signal: (_ pid: Int32, _ signal: Int32) -> Void
        public var pause: (TimeInterval) -> Void

        public init(readRecord: @escaping () -> LockRecord?,
                    lockState: @escaping (LockRecord) -> LockState,
                    isLive: @escaping (ProcessIdentity) -> Bool,
                    isLoginChild: @escaping (ProcessIdentity) -> Bool,
                    isLoginSupervisor: @escaping (ProcessIdentity) -> Bool,
                    signal: @escaping (Int32, Int32) -> Void,
                    pause: @escaping (TimeInterval) -> Void) {
            self.readRecord = readRecord
            self.lockState = lockState
            self.isLive = isLive
            self.isLoginChild = isLoginChild
            self.isLoginSupervisor = isLoginSupervisor
            self.signal = signal
            self.pause = pause
        }
    }

    /// Ends the phantom login the person saw: `observed` is the exact record
    /// the waiting tab classified as `.orphan`. It is acted on only while the
    /// lock still holds that same record and it still classifies as a
    /// phantom; targets come from it alone (a replacement login that started
    /// since is never chosen), and right before each signal the record and
    /// the target's pid + start time are checked again. Asked to stop, then
    /// killed after two seconds if that same process is still there.
    /// Returns the processes that were asked to stop.
    @discardableResult
    public static func endOrphan(observed: LockRecord, _ system: OrphanEndSystem) -> [ProcessIdentity] {
        guard system.readRecord() == observed,
              classify(system.lockState(observed), paneOwning: { _ in nil }) == .orphan else { return [] }
        var targets: [ProcessIdentity] = []
        if let child = observed.child, system.isLive(child), system.isLoginChild(child) {
            targets.append(child)
        }
        if system.isLive(observed.supervisor), system.isLoginSupervisor(observed.supervisor) {
            targets.append(observed.supervisor)
        }
        var asked: [ProcessIdentity] = []
        for target in targets {
            // A changed record (a replacement login, or this one finishing
            // after the previous signal) stops here.
            guard system.readRecord() == observed else { break }
            guard system.isLive(target) else { continue }
            system.signal(target.pid, SIGTERM)
            asked.append(target)
        }
        guard !asked.isEmpty else { return [] }
        system.pause(2)
        for target in asked where system.isLive(target) {
            system.signal(target.pid, SIGKILL)
        }
        return asked
    }
}
