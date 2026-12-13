import Foundation

/// Restore Sessions requests per host (founder decision 2026-12-08; Codex
/// review 2026-12-13). A request is taken by exactly one reconciliation.
/// Once the host has answered with its saved sessions the request is
/// finished, even if there was nothing to start, so a later poll never acts
/// without a fresh request. A request goes back in the queue only when
/// nothing was asked of the host, its attempt is still the live connection,
/// it wasn't cancelled meanwhile, and no newer request exists. Requests
/// older than `lifetime` are dropped, never acted on by a later connect.
public struct HostRestoreQueue: Sendable {
    public struct Request: Equatable, Sendable {
        public let id: UUID
        public let asked: Date
        /// Live: the run checks it before every send.
        public let cancellation: RestoreCancellation

        public static func == (a: Request, b: Request) -> Bool { a.id == b.id }
    }

    public enum Outcome: Sendable {
        /// The host answered (anything from "started three" to "nothing to
        /// do"); `sentAny` when at least one revive went out.
        case finished(sentAny: Bool)
        /// Nothing was asked of the host (no answer, connection changed first).
        case notAsked
    }

    public var lifetime: TimeInterval = 300
    private var queued: [String: Request] = [:]
    private var inFlight: [String: Request] = [:]

    public init() {}

    public mutating func request(_ host: String, now: Date = Date()) {
        queued[host] = Request(id: UUID(), asked: now, cancellation: RestoreCancellation())
    }

    public func isQueued(_ host: String) -> Bool { queued[host] != nil }

    /// Hands the queued request to one reconciliation; nil when there is
    /// none or it has expired (an expired one is dropped).
    public mutating func take(_ host: String, now: Date = Date()) -> Request? {
        guard let request = queued.removeValue(forKey: host) else { return nil }
        guard now.timeIntervalSince(request.asked) <= lifetime else { return nil }
        inFlight[host] = request
        return request
    }

    /// The person cancelled, or the connect attempt failed: the queued
    /// request goes, one being worked on sends nothing more from now on and
    /// is never re-queued.
    public mutating func cancel(_ host: String) {
        queued[host] = nil
        inFlight[host]?.cancellation.cancel()
    }

    /// Ends a taken request. Returns true when its report should be shown:
    /// always when something was sent (even if cancelled after), never for a
    /// cancelled request that sent nothing.
    public mutating func complete(_ host: String, _ request: Request, outcome: Outcome,
                                  attemptStillCurrent: Bool) -> Bool {
        if inFlight[host] == request { inFlight[host] = nil }
        let wasCancelled = request.cancellation.isCancelled
        switch outcome {
        case .finished(let sentAny):
            return sentAny || !wasCancelled
        case .notAsked:
            if !wasCancelled, attemptStillCurrent, queued[host] == nil { queued[host] = request }
            return false
        }
    }
}
