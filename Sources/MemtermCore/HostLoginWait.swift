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
        guard let parent = lock.supervisorParent, parent > 1 else { return .orphan }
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
