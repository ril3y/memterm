import Foundation
import Security

/// FR-66 agent mailbox (spec docs/superpowers/specs/2026-11-29-agent-messaging-design.md,
/// Codex sign-off 2026-11-29). Agents in enrolled panes post messages to each
/// other's inboxes; the recipient reads its own inbox. memterm never writes a
/// message into any terminal. The trust unit is an enrolled pane and the tools
/// running in it: a copied live token acts as its issuing pane until that
/// pane's generation is revoked.
///
/// Main-thread state (the app's socket server hops to main), so inbox
/// consumption, cancel and pause are serialized by construction.
public final class AgentMailbox {
    public struct Limits: Sendable {
        public var maxBodyBytes = 4096
        public var maxUnread = 32
        public var expiry: TimeInterval = 3600
        public var pairInterval: TimeInterval = 5
        public var pairPerHour = 60
        public var globalPerHour = 300
        public var dedupeRetention: TimeInterval = 3600
        public init() {}
    }

    public enum Refusal: String, Equatable, Sendable {
        case notEnrolled = "not enrolled"
        case noSuchRecipient = "no such recipient"
        case outOfScope = "recipient is in another workspace"
        case tooLarge = "message too large"
        case empty = "empty message"
        case rateLimited = "rate limit"
        case inboxFull = "recipient inbox full"
        case requestIdReused = "request id reused with a different message"
    }

    public enum SendResult: Equatable, Sendable {
        case queued(id: String)
        case refused(Refusal)
        public var isQueued: Bool { if case .queued = self { return true } else { return false } }
    }

    public enum Status: String, Equatable, Sendable {
        case queued, read, expired, cancelled, unknown
    }

    public struct Message: Equatable, Sendable {
        public let id: String
        public let senderHandle: String
        public let senderLabel: String
        public let body: String
        public let sentAt: Date
    }

    public struct Peer: Equatable, Sendable {
        public let handle: String
        public let label: String
    }

    private struct Enrollment {
        let paneId: String
        let generation: Int
        let workspaceId: String
        let label: String
    }

    private struct Queued {
        let message: Message
        let senderPaneId: String
        let senderGeneration: Int
        let senderWorkspaceId: String
        let recipientPaneId: String
        let recipientGeneration: Int
    }

    private struct Dedupe {
        let bodyDigest: Int
        let result: SendResult
        let at: Date
    }

    public let limits: Limits
    private let now: () -> Date
    private var byToken: [String: Enrollment] = [:]
    private var tokenByPane: [String: String] = [:]
    private var generationByPane: [String: Int] = [:]
    private var queues: [String: [Queued]] = [:]          // recipient pane id
    private var statuses: [String: (sender: String, status: Status, at: Date)] = [:]
    private var dedupe: [String: Dedupe] = [:]            // "pane|gen|requestId"
    private var pairSends: [String: [Date]] = [:]         // "sender>recipient"
    private var globalSends: [Date] = []
    private var nextId = 0

    public init(limits: Limits = Limits(), now: @escaping () -> Date = Date.init) {
        self.limits = limits
        self.now = now
    }

    // MARK: Enrollment

    /// Enrolls a freshly spawned pane shell; a pane enrolled before gets a new
    /// generation, which revokes its old token and cancels its old mail.
    public func enroll(paneId: String, workspaceId: String, label: String) -> String {
        revoke(paneId: paneId)
        let generation = (generationByPane[paneId] ?? 0) + 1
        generationByPane[paneId] = generation
        let token = Self.randomToken()
        byToken[token] = Enrollment(paneId: paneId, generation: generation,
                                    workspaceId: workspaceId, label: Self.sanitizedLabel(label))
        tokenByPane[paneId] = token
        return token
    }

    /// Revokes a pane's current generation (shell exit, restore, reopen,
    /// workspace move, messaging disabled). Mail to it is cancelled.
    public func revoke(paneId: String) {
        guard let token = tokenByPane.removeValue(forKey: paneId) else { return }
        byToken[token] = nil
        for queued in queues.removeValue(forKey: paneId) ?? [] {
            setStatus(queued.message.id, .cancelled)
        }
    }

    /// Kill switch: everything goes, nothing is enrolled.
    public func pause() {
        for paneId in Array(tokenByPane.keys) { revoke(paneId: paneId) }
        queues.removeAll()
        dedupe.removeAll()
        pairSends.removeAll()
        globalSends.removeAll()
    }

    public func isEnrolled(paneId: String) -> Bool { tokenByPane[paneId] != nil }

    /// The pane a token belongs to (for the server's per-pane waiters).
    public func paneId(forToken token: String) -> String? { byToken[token]?.paneId }

    // MARK: Requests

    public func list(token: String) -> [Peer]? {
        guard let me = byToken[token] else { return nil }
        return byToken.values
            .filter { $0.workspaceId == me.workspaceId }
            .sorted { $0.paneId < $1.paneId }
            .map { Peer(handle: $0.paneId, label: $0.label) }
    }

    public func send(token: String, to handle: String, body rawBody: String,
                     requestId: String?) -> SendResult {
        guard let sender = byToken[token] else { return .refused(.notEnrolled) }
        expire()
        let body = Self.sanitizedBody(rawBody)
        let dedupeKey = requestId.map { "\(sender.paneId)|\(sender.generation)|\($0)" }
        if let dedupeKey, let seen = dedupe[dedupeKey] {
            // An identical retry returns the original result before any quota.
            return seen.bodyDigest == Self.digest(handle, body) ? seen.result : .refused(.requestIdReused)
        }
        let result = admit(sender: sender, handle: handle, body: body)
        if let dedupeKey {
            dedupe[dedupeKey] = Dedupe(bodyDigest: Self.digest(handle, body), result: result, at: now())
        }
        return result
    }

    private func admit(sender: Enrollment, handle: String, body: String) -> SendResult {
        guard !body.isEmpty else { return .refused(.empty) }
        guard body.utf8.count <= limits.maxBodyBytes else { return .refused(.tooLarge) }
        guard let recipientToken = tokenByPane[handle], let recipient = byToken[recipientToken] else {
            return .refused(.noSuchRecipient)
        }
        guard recipient.workspaceId == sender.workspaceId else { return .refused(.outOfScope) }
        let t = now()
        let pairKey = "\(sender.paneId)>\(recipient.paneId)"
        let hourAgo = t.addingTimeInterval(-3600)
        var pair = (pairSends[pairKey] ?? []).filter { $0 > hourAgo }
        globalSends = globalSends.filter { $0 > hourAgo }
        if let last = pair.last, t.timeIntervalSince(last) < limits.pairInterval { return .refused(.rateLimited) }
        if pair.count >= limits.pairPerHour || globalSends.count >= limits.globalPerHour {
            return .refused(.rateLimited)
        }
        guard (queues[recipient.paneId]?.count ?? 0) < limits.maxUnread else { return .refused(.inboxFull) }
        nextId += 1
        let id = "m\(nextId)-\(Self.randomToken().prefix(8))"
        let message = Message(id: id, senderHandle: sender.paneId, senderLabel: sender.label,
                              body: body, sentAt: t)
        queues[recipient.paneId, default: []].append(
            Queued(message: message, senderPaneId: sender.paneId, senderGeneration: sender.generation,
                   senderWorkspaceId: sender.workspaceId, recipientPaneId: recipient.paneId,
                   recipientGeneration: recipient.generation))
        pair.append(t)
        pairSends[pairKey] = pair
        globalSends.append(t)
        statuses[id] = (sender.paneId, .queued, t)
        return .queued(id: id)
    }

    /// The caller's own unread messages, oldest first; consumed unless `peek`.
    /// Every message is re-checked: sender still enrolled in the generation
    /// that sent it, and its issuing workspace still the recipient's.
    public func inbox(token: String, peek: Bool) -> [Message]? {
        guard let me = byToken[token] else { return nil }
        expire()
        let pending = queues[me.paneId] ?? []
        var deliverable: [Queued] = []
        var dropped: [Queued] = []
        for queued in pending {
            let senderOK = tokenByPane[queued.senderPaneId].flatMap { byToken[$0] }
                .map { $0.generation == queued.senderGeneration } ?? false
            if senderOK, queued.senderWorkspaceId == me.workspaceId,
               queued.recipientGeneration == me.generation {
                deliverable.append(queued)
            } else {
                dropped.append(queued)
            }
        }
        for queued in dropped { setStatus(queued.message.id, .cancelled) }
        if peek {
            queues[me.paneId] = deliverable
        } else {
            queues[me.paneId] = nil
            for queued in deliverable { setStatus(queued.message.id, .read) }
        }
        return deliverable.map(\.message)
    }

    public func status(token: String, id: String) -> Status {
        guard let me = byToken[token] else { return .unknown }
        expire()
        guard let entry = statuses[id], entry.sender == me.paneId else { return .unknown }
        return entry.status
    }

    /// Cancels a queued message the caller sent.
    @discardableResult
    public func cancel(token: String, id: String) -> Bool {
        guard let me = byToken[token], let entry = statuses[id], entry.sender == me.paneId,
              entry.status == .queued else { return false }
        for (pane, list) in queues {
            queues[pane] = list.filter { $0.message.id != id }
        }
        setStatus(id, .cancelled)
        return true
    }

    public func unreadCount(paneId: String) -> Int {
        expire()
        return queues[paneId]?.count ?? 0
    }

    // MARK: Housekeeping

    private func setStatus(_ id: String, _ status: Status) {
        guard let entry = statuses[id] else { return }
        statuses[id] = (entry.sender, status, now())
    }

    private func expire() {
        let t = now()
        for (pane, list) in queues {
            let (keep, old) = list.reduce(into: ([Queued](), [Queued]())) { acc, q in
                if t.timeIntervalSince(q.message.sentAt) > limits.expiry { acc.1.append(q) } else { acc.0.append(q) }
            }
            if !old.isEmpty {
                queues[pane] = keep
                for q in old { setStatus(q.message.id, .expired) }
            }
        }
        let horizon = t.addingTimeInterval(-limits.dedupeRetention)
        dedupe = dedupe.filter { $0.value.at > horizon }
        // Outcomes outlive the messages they describe, so a sender can still
        // learn "expired" or "cancelled" after the message itself is gone.
        let statusHorizon = t.addingTimeInterval(-2 * limits.expiry)
        statuses = statuses.filter { $0.value.status == .queued || $0.value.at > statusHorizon }
    }

    // MARK: Helpers

    static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Control characters other than newline and tab are dropped.
    static func sanitizedBody(_ body: String) -> String {
        String(String.UnicodeScalarView(body.unicodeScalars.filter { scalar in
            scalar == "\n" || scalar == "\t" || !CharacterSet.controlCharacters.contains(scalar)
        }))
    }

    static func sanitizedLabel(_ label: String) -> String {
        String(sanitizedBody(label).replacingOccurrences(of: "\n", with: " ").prefix(64))
    }

    private static func digest(_ handle: String, _ body: String) -> Int {
        var hasher = Hasher()
        hasher.combine(handle)
        hasher.combine(body)
        return hasher.finalize()
    }
}
