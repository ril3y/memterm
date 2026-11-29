import Foundation

// FR-25/FR-27: what a restored pane carries forward until the user replaces it.
//
// A restored pane starts as a bare shell, so the 2 s capture poll sees no
// foreground job and would clear the "was running" snapshot; likewise a pane
// that fell back from an unavailable cwd (an external drive not yet mounted at
// login) would journal the fallback folder. Either way, restoring and quitting
// without touching the pane erased the memory, so the next launch lost the ⌘R
// offer and the folder. The carry keeps journaling the restored values until
// the user supersedes them:
// - a live adapter detection replaces the carried snapshot;
// - leaving the folder the shell started in drops the saved-cwd carry, and
//   drops the snapshot too unless its offer is cwd-independent (an offer such
//   as `tail -f build.log` must not migrate to another folder);
// - Forget gestures reset the carry outright (app side).

public struct RestoredCarry: Equatable {
    /// The restored snapshot, while nothing has replaced it.
    public private(set) var snapshot: SnapshotRow?
    /// Whether the carried snapshot's offer means the same thing from any cwd.
    public private(set) var snapshotSurvivesCd = false
    /// Real path of the folder the restored shell started in.
    public private(set) var startedCwd: String?
    /// The saved cwd that was unavailable at restore (FR-25 fallback only).
    public private(set) var savedCwd: String?
    /// The offer restore armed for ⌘R in this session, while it is still
    /// valid here: its exact command (after FR-36 claims, which may have
    /// downgraded a UUID to `--continue`) and whether it survives a cd.
    public private(set) var armedCommand: String?
    public private(set) var armedSurvivesCd = false

    /// `startedCwd`: where the restored shell actually started (the FR-25
    /// fallback when the saved folder was missing). `savedCwd`: the saved
    /// folder, passed only when restore fell back from it.
    /// `armed`: the offer restore armed for ⌘R and the (post-claims)
    /// snapshot it was composed from.
    public init(snapshot: SnapshotRow? = nil,
                armed: (command: String, snapshot: SnapshotRow)? = nil,
                startedCwd: String? = nil, savedCwd: String? = nil) {
        if let snapshot, !snapshot.adapter.isEmpty {
            self.snapshot = snapshot
            self.snapshotSurvivesCd = Adapters.offerIsCwdIndependent(snapshot)
        }
        if let armed {
            self.armedCommand = armed.command
            self.armedSurvivesCd = Adapters.offerIsCwdIndependent(armed.snapshot)
        }
        self.startedCwd = startedCwd.map(Self.real)
        if let savedCwd, let startedCwd, savedCwd != startedCwd {
            self.savedCwd = savedCwd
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

    /// The shell's observed cwd: leaving the starting folder ends the
    /// saved-cwd carry and any cwd-dependent snapshot carry, for good.
    /// Returns the armed ⌘R command that just went stale, if any, so the app
    /// can disarm exactly that offer (and never a newer one from elsewhere).
    @discardableResult
    public mutating func observe(cwd: String) -> String? {
        guard let startedCwd, Self.real(cwd) != startedCwd else { return nil }
        savedCwd = nil
        if !snapshotSurvivesCd { snapshot = nil }
        self.startedCwd = nil
        let stale = armedSurvivesCd ? nil : armedCommand
        armedCommand = nil
        return stale
    }

    /// A newer offer replaced the armed one (e.g. the Claude panel staged a
    /// resume, possibly with identical text): restore no longer owns what ⌘R
    /// types, so a later cd must not disarm it. The journal carry is kept.
    public mutating func relinquishArmedOffer() {
        armedCommand = nil
    }

    /// Whether typing `pending` requires a verified cwd: it is restore's
    /// armed offer and that offer depends on the folder it started in.
    public func armedOfferNeedsCwd(_ pending: String?) -> Bool {
        guard let armedCommand, pending == armedCommand else { return false }
        return !armedSurvivesCd
    }

    /// The cwd to journal for an observed shell cwd.
    public func journalCwd(observed: String?) -> String? {
        if let savedCwd, let observed, Self.real(observed) == startedCwd { return savedCwd }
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
