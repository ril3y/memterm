import Foundation

// FR-25/FR-27: what a restored pane carries forward until the user replaces it.
//
// A restored pane starts as a bare shell, so the 2 s capture poll sees no
// foreground job and would clear the "was running" snapshot; likewise a pane
// that fell back from an unavailable cwd (an external drive not yet mounted at
// login) would journal the fallback folder. Either way, restoring and quitting
// without touching the pane erased the memory, so the next launch lost the ⌘R
// offer and the folder. The carry keeps journaling the restored values until
// the user supersedes them: running an agent (a new offer) or moving to another
// folder.

public struct RestoredCarry: Equatable {
    /// The restored snapshot, while no live adapter has replaced it.
    public private(set) var snapshot: SnapshotRow?
    /// The saved cwd that was unavailable at restore, and where the shell
    /// actually started instead.
    public private(set) var savedCwd: String?
    public private(set) var fallbackCwd: String?

    public init(snapshot: SnapshotRow? = nil, savedCwd: String? = nil, fallbackCwd: String? = nil) {
        self.snapshot = (snapshot?.adapter.isEmpty ?? true) ? nil : snapshot
        if let savedCwd, let fallbackCwd, savedCwd != fallbackCwd {
            self.savedCwd = savedCwd
            self.fallbackCwd = Self.real(fallbackCwd)
        }
    }

    public enum SnapshotDecision: Equatable {
        case journalLive
        case journalCarried(SnapshotRow)
        case clear
    }

    /// `liveAdapter`: nil when no foreground job runs, "" for a job no adapter
    /// recognizes, else the adapter name.
    public mutating func snapshotDecision(liveAdapter: String?) -> SnapshotDecision {
        if let live = liveAdapter, !live.isEmpty {
            snapshot = nil
            return .journalLive
        }
        if let snapshot { return .journalCarried(snapshot) }
        return liveAdapter == nil ? .clear : .journalLive
    }

    /// Drops the cwd carry once the shell is somewhere other than the fallback.
    public mutating func observe(cwd: String) {
        if fallbackCwd != nil, Self.real(cwd) != fallbackCwd {
            savedCwd = nil
            fallbackCwd = nil
        }
    }

    /// The cwd to journal for an observed shell cwd.
    public func journalCwd(observed: String?) -> String? {
        if let savedCwd, let observed, Self.real(observed) == fallbackCwd { return savedCwd }
        return observed
    }

    /// The kernel reports resolved paths (/private/tmp for /tmp), so compare
    /// real paths. realpath(3), not resolvingSymlinksInPath, which strips
    /// /private back off.
    public static func real(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
