import Foundation

/// A Restore Sessions request's live cancellation (Codex review
/// 2026-12-13): cancelling and admitting a send are serialized, so once
/// `cancel()` returns no further revive is sent for that request.
public final class RestoreCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// True if a send may go now; false once cancelled.
    public func admit() -> Bool { !isCancelled }
}

/// What one Restore Sessions run did on a host.
public struct HostRestoreReport: Equatable, Sendable {
    public var revived: [String] = []          // started and seen running
    public var shells: [String] = []           // open at a prompt, nothing running
    public var missingFolders: [String] = []
    public var exitedRightAway: [String] = []
    public var unconfirmed: [String] = []      // sent, but no confirmation came back
    public var notTried: [String] = []         // the connection changed first
    public var cancelled: [String] = []        // cancelled before being sent
    public var olderKeeper = false
    public var inventoryUnreadable = false
    /// The host answered with its saved sessions (or for good, as an older
    /// or unreadable keeper does): the request is finished, never replayed.
    public var finished = false
    /// At least one revive was sent.
    public var sentAny = false

    public init() {}
}

/// One Restore Sessions run (founder decision 2026-12-08), with the host
/// calls injected so it is testable without a host.
public enum HostRestoreRun {
    /// - list: the keeper's list (nil: no answer).
    /// - revive: sends one revive; nil when no answer came back.
    /// - stillCurrent: the connection this request was made on is still the live one.
    /// - settle: the pause before checking that started agents are running.
    public static func perform(skipping closed: Set<String>,
                               cancellation: RestoreCancellation,
                               stillCurrent: () -> Bool,
                               list: () -> HostHolder.Listing?,
                               revive: (String) -> HostHolder.Revive?,
                               settle: () -> Void) -> HostRestoreReport {
        var report = HostRestoreReport()
        guard stillCurrent(), let listing = list() else { return report }  // nothing asked
        report.finished = true
        guard listing.version >= HostHolder.safeReviveVersion else {
            report.olderKeeper = true
            return report
        }
        guard listing.inventoryReadable else {
            report.inventoryUnreadable = true
            return report
        }
        var started: [(id: String, kind: String, name: String)] = []
        for gone in listing.gone where !closed.contains(gone.id) {
            let name = gone.name.flatMap { $0.isEmpty ? nil : $0 }
                ?? "\(gone.kind) in \((gone.cwd as NSString).lastPathComponent)"
            guard cancellation.admit() else {
                report.cancelled.append(name)
                continue
            }
            guard stillCurrent() else {
                report.notTried.append(name)
                continue
            }
            report.sentAny = true
            guard let result = revive(gone.id) else {
                report.unconfirmed.append(name)
                continue
            }
            switch result {
            case .started: started.append((gone.id, gone.kind, name))
            case .running: break
            case .shell: report.shells.append(name)
            case .folderMissing(let cwd): report.missingFolders.append("\(name) (\(cwd))")
            }
        }
        guard !started.isEmpty else { return report }
        settle()
        let after = list()
        for agent in started {
            switch HostHolder.launchOutcome(id: agent.id, kind: agent.kind, after: after) {
            case .running: report.revived.append(agent.name)
            case .exited: report.exitedRightAway.append(agent.name)
            case .unknown: report.unconfirmed.append(agent.name)
            }
        }
        return report
    }
}
