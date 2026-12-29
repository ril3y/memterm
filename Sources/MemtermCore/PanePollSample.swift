import Foundation

/// One pane's capture from a 2 s kernel poll tick (FR-13/14), handed to
/// `StateStore.journalPollTick` together with the rest of the tick so the
/// store can skip what is unchanged and commit the rest at once (Codex
/// review 2026-12-27 §4).
public struct PanePollSample: Equatable {
    /// What the tick decided for the pane's `pane_snapshot` row.
    public enum Snapshot: Equatable {
        case clear
        case upsert(exe: String, argv: [String], pid: pid_t, procStart: Int64,
                    adapter: String, adapterState: [String: String])
    }

    public var paneId: String
    /// nil: no cwd was read this tick (the row is left alone).
    public var cwd: String?
    public var cwdSource: String
    /// nil: the tick made no snapshot decision (the row is left alone).
    public var snapshot: Snapshot?

    public init(paneId: String, cwd: String? = nil, cwdSource: String = "",
                snapshot: Snapshot? = nil) {
        self.paneId = paneId
        self.cwd = cwd
        self.cwdSource = cwdSource
        self.snapshot = snapshot
    }
}
