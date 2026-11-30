import Foundation
import Security

/// FR-66 agent mailbox (spec docs/superpowers/specs/2026-11-29-agent-messaging-design.md,
/// Codex sign-off 2026-11-29). Agents in enrolled panes post messages to each
/// other's inboxes; the recipient reads its own inbox. memterm never writes a
/// message into any terminal. The trust unit is an enrolled pane and the tools
/// running in it: a copied live token acts as its issuing pane until that
/// pane's generation is revoked.
///
/// Main-thread state (the app's socket server hops to main), so reservation,
/// consumption, cancel and pause are serialized by construction. Delivery is
/// a reservation: messages handed to a reply are marked read only when the
/// reply was fully written (`commit`), and return to the inbox otherwise
/// (`release`).
public final class AgentMailbox {
    public struct Limits: Sendable {
        public var maxBodyBytes = 4096
        public var maxUnread = 32
        public var expiry: TimeInterval = 3600
        public var pairInterval: TimeInterval = 5
        public var pairPerHour = 60
        public var globalPerHour = 300
        public var dedupeRetention: TimeInterval = 3600
        public var maxRequestIdLength = 128
        public init() {}
    }

    /// Refused sends are remembered for retry dedupe only up to this many;
    /// accepted ones are bounded by the global hourly cap.
    public static let maxRefusalRecords = 512
    public static let maxActivityRecords = 500

    public enum Refusal: String, Equatable, Sendable {
        case notEnrolled = "not enrolled"
        case noSuchRecipient = "no such recipient"
        case outOfScope = "recipient is in another workspace"
        case tooLarge = "message too large"
        case empty = "empty message"
        case rateLimited = "rate limit"
        case inboxFull = "recipient inbox full"
        case requestIdReused = "request id reused with a different message"
        case badRequestId = "request id too long"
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

    public struct Reservation: Equatable, Sendable {
        public let id: Int
        public let messages: [Message]
        public let consuming: Bool
    }

    /// Metadata only: never a body, never a token.
    public struct ActivityRecord: Equatable, Sendable, CustomStringConvertible {
        public let at: Date
        public let event: String
        public let sender: String
        public let recipient: String
        public let bytes: Int
        public var description: String { "\(event) \(sender)->\(recipient) \(bytes)B" }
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

    private struct StatusRecord {
        let senderPaneId: String
        let senderGeneration: Int
        var status: Status
        var at: Date
    }

    public let limits: Limits
    private let now: () -> Date
    private let random: (inout [UInt8]) -> Bool
    private var byToken: [String: Enrollment] = [:]
    private var tokenByPane: [String: String] = [:]
    private var generationByPane: [String: Int] = [:]
    private var queues: [String: [Queued]] = [:]                 // recipient pane id, FIFO
    private var reservations: [Int: (paneId: String, items: [Queued], consuming: Bool)] = [:]
    private var statuses: [String: StatusRecord] = [:]
    private var accepted: [String: Dedupe] = [:]                 // "pane|gen|requestId"
    private var refused: [String: Dedupe] = [:]
    private var refusedOrder: [String] = []
    private var pairSends: [String: [Date]] = [:]
    private var globalSends: [Date] = []
    private var nextId = 0
    private var nextReservation = 0
    private var lastExpiry = Date.distantPast
    public private(set) var activity: [ActivityRecord] = []
    /// Monotonic count of expired messages, whoever expired them; the server
    /// repaints badges when it moves.
    public private(set) var expiredCount = 0

    public init(limits: Limits = Limits(), now: @escaping () -> Date = Date.init,
                random: @escaping (inout [UInt8]) -> Bool = AgentMailbox.systemRandom) {
        self.limits = limits
        self.now = now
        self.random = random
    }

    public static func systemRandom(_ bytes: inout [UInt8]) -> Bool {
        SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess
    }

    // MARK: Enrollment

    /// Enrolls a freshly spawned pane shell (a new generation; the previous
    /// one is revoked). Nil, with nothing enrolled, if no secure random token
    /// can be made.
    public func enroll(paneId: String, workspaceId: String, label: String) -> String? {
        revoke(paneId: paneId)
        guard let token = makeToken() else { return nil }
        let generation = (generationByPane[paneId] ?? 0) + 1
        generationByPane[paneId] = generation
        byToken[token] = Enrollment(paneId: paneId, generation: generation,
                                    workspaceId: workspaceId, label: Self.sanitizedLabel(label))
        tokenByPane[paneId] = token
        return token
    }

    /// Revokes a pane's current generation: its token stops working, mail to
    /// it and mail it sent that is still queued are cancelled.
    @discardableResult
    public func revoke(paneId: String) -> [Int] {
        guard let token = tokenByPane.removeValue(forKey: paneId) else { return [] }
        byToken[token] = nil
        for queued in queues.removeValue(forKey: paneId) ?? [] {
            setStatus(queued.message.id, .cancelled)
        }
        for (recipient, list) in queues {
            let (keep, drop) = list.partitioned { $0.senderPaneId != paneId }
            if !drop.isEmpty {
                queues[recipient] = keep
                for queued in drop { setStatus(queued.message.id, .cancelled) }
            }
        }
        // Deliveries in flight to this pane are aborted: their mail is
        // cancelled, and the caller (the server) drops those replies.
        var aborted: [Int] = []
        for (id, reservation) in reservations where reservation.paneId == paneId {
            reservations[id] = nil
            aborted.append(id)
            for queued in reservation.items { setStatus(queued.message.id, .cancelled) }
        }
        return aborted.sorted()
    }

    /// Kill switch: everything goes, nothing is enrolled.
    public func pause() {
        for paneId in Array(tokenByPane.keys) { revoke(paneId: paneId) }
        for (_, reservation) in reservations {
            for queued in reservation.items { setStatus(queued.message.id, .cancelled) }
        }
        queues.removeAll()
        reservations.removeAll()
        accepted.removeAll()
        refused.removeAll()
        refusedOrder.removeAll()
        pairSends.removeAll()
        globalSends.removeAll()
    }

    public func isEnrolled(paneId: String) -> Bool { tokenByPane[paneId] != nil }

    public func paneId(forToken token: String) -> String? { byToken[token]?.paneId }

    /// UI probe only (in-process, never logged): the live credential a pane's
    /// shell received, so a leg can open raw socket connections as that pane.
    public func tokenForProbe(paneId: String) -> String? { tokenByPane[paneId] }

    // MARK: Requests

    public func list(token: String) -> [Peer]? {
        guard let me = byToken[token] else { return nil }
        return byToken.values
            .filter { $0.workspaceId == me.workspaceId }
            .sorted { $0.paneId < $1.paneId }
            .map { Peer(handle: $0.paneId, label: $0.label) }
    }

    public func send(token: String, to handle: String, body: String, requestId: String?) -> SendResult {
        sendDetailed(token: token, to: handle, body: body, requestId: requestId).result
    }

    /// `newlyQueued` is false for a dedupe hit, so a server never wakes a
    /// waiter for a retry that queued nothing.
    public func sendDetailed(token: String, to handle: String, body rawBody: String,
                             requestId: String?) -> (result: SendResult, newlyQueued: Bool) {
        guard let sender = byToken[token] else { return (.refused(.notEnrolled), false) }
        if let requestId, requestId.count > limits.maxRequestIdLength { return (.refused(.badRequestId), false) }
        expireIfDue()
        let body = Self.sanitizedBody(rawBody)
        let digest = Self.digest(handle, body)
        let key = requestId.map { "\(sender.paneId)|\(sender.generation)|\($0)" }
        if let key, let seen = accepted[key] ?? refused[key] {
            return (seen.bodyDigest == digest ? seen.result : .refused(.requestIdReused), false)
        }
        let result = admit(sender: sender, handle: handle, body: body)
        if let key {
            let record = Dedupe(bodyDigest: digest, result: result, at: now())
            if result.isQueued {
                accepted[key] = record
            } else {
                refused[key] = record
                refusedOrder.append(key)
                while refusedOrder.count > Self.maxRefusalRecords {
                    refused[refusedOrder.removeFirst()] = nil
                }
            }
        }
        return (result, result.isQueued)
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
        guard unreadCount(paneId: recipient.paneId) < limits.maxUnread else { return .refused(.inboxFull) }
        guard let suffix = makeToken() else { return .refused(.rateLimited) }
        nextId += 1
        let id = "m\(nextId)-\(suffix.prefix(8))"
        let message = Message(id: id, senderHandle: sender.paneId, senderLabel: sender.label,
                              body: body, sentAt: t)
        queues[recipient.paneId, default: []].append(
            Queued(message: message, senderPaneId: sender.paneId, senderGeneration: sender.generation,
                   senderWorkspaceId: sender.workspaceId, recipientPaneId: recipient.paneId,
                   recipientGeneration: recipient.generation))
        pair.append(t)
        pairSends[pairKey] = pair
        globalSends.append(t)
        statuses[id] = StatusRecord(senderPaneId: sender.paneId, senderGeneration: sender.generation,
                                    status: .queued, at: t)
        log("queued", sender: sender.paneId, recipient: recipient.paneId, bytes: body.utf8.count)
        return .queued(id: id)
    }

    /// Takes the caller's deliverable messages, oldest first, out of reach of
    /// other readers until `commit` (read; a peek puts them back) or `release`
    /// (back to the front of the inbox). Each message is re-checked: sender
    /// still enrolled in the generation that sent it, issuing workspace still
    /// the recipient's, recipient generation unchanged.
    public func reserveInbox(token: String, peek: Bool) -> Reservation? {
        guard let me = byToken[token] else { return nil }
        expireIfDue()
        // One consuming delivery per pane at a time, so a rollback can put
        // its messages back in front without reordering anything.
        if !peek, hasConsumingReservation(paneId: me.paneId) {
            nextReservation += 1
            return Reservation(id: nextReservation, messages: [], consuming: true)
        }
        var deliverable: [Queued] = []
        for queued in queues[me.paneId] ?? [] {
            let senderOK = tokenByPane[queued.senderPaneId].flatMap { byToken[$0] }
                .map { $0.generation == queued.senderGeneration } ?? false
            if senderOK, queued.senderWorkspaceId == me.workspaceId,
               queued.recipientGeneration == me.generation {
                deliverable.append(queued)
            } else {
                setStatus(queued.message.id, .cancelled)
            }
        }
        queues[me.paneId] = nil
        nextReservation += 1
        // An empty read holds nothing: storing it would block later reads.
        if !deliverable.isEmpty {
            reservations[nextReservation] = (me.paneId, deliverable, !peek)
        }
        return Reservation(id: nextReservation, messages: deliverable.map(\.message), consuming: !peek)
    }

    /// The reply carrying a reservation was fully written. Returns the pane,
    /// so the server can serve mail that arrived meanwhile.
    @discardableResult
    public func commit(_ id: Int) -> String? {
        guard let reservation = reservations.removeValue(forKey: id) else { return nil }
        if reservation.consuming {
            for queued in reservation.items {
                setStatus(queued.message.id, .read)
                log("read", sender: queued.senderPaneId, recipient: queued.recipientPaneId,
                    bytes: queued.message.body.utf8.count)
            }
        } else {
            putBack(reservation.items, for: reservation.paneId)
        }
        return reservation.paneId
    }

    /// The reply never arrived: the messages go back, in order, ahead of newer
    /// mail. Returns the pane, so the server can wake its other waiters.
    @discardableResult
    public func release(_ id: Int) -> String? {
        guard let reservation = reservations.removeValue(forKey: id) else { return nil }
        putBack(reservation.items, for: reservation.paneId)
        return reservation.paneId
    }

    public func hasConsumingReservation(paneId: String) -> Bool {
        reservations.values.contains { $0.paneId == paneId && $0.consuming }
    }

    /// Mail a reader could take right now (excludes deliveries in flight):
    /// the inbox wait predicate. `unreadCount` is for badges and capacity.
    public func deliverableCount(paneId: String) -> Int {
        hasConsumingReservation(paneId: paneId) ? 0 : (queues[paneId]?.count ?? 0)
    }

    private func putBack(_ items: [Queued], for paneId: String) {
        guard !items.isEmpty, tokenByPane[paneId] != nil else { return }
        queues[paneId] = items + (queues[paneId] ?? [])
    }

    /// Reserve and commit in one step (tests, and callers that cannot fail).
    public func inbox(token: String, peek: Bool) -> [Message]? {
        guard let reservation = reserveInbox(token: token, peek: peek) else { return nil }
        commit(reservation.id)
        return reservation.messages
    }

    public func status(token: String, id: String) -> Status {
        guard let me = byToken[token] else { return .unknown }
        expireIfDue()
        guard let record = statuses[id], record.senderPaneId == me.paneId,
              record.senderGeneration == me.generation else { return .unknown }
        return record.status
    }

    /// Cancels a queued message the caller (this generation) sent.
    @discardableResult
    public func cancel(token: String, id: String) -> Bool {
        guard let me = byToken[token] else { return false }
        expireNow()
        guard let record = statuses[id], record.senderPaneId == me.paneId,
              record.senderGeneration == me.generation, record.status == .queued else { return false }
        var found = false
        for (pane, list) in queues {
            let (keep, drop) = list.partitioned { $0.message.id != id }
            if !drop.isEmpty { queues[pane] = keep; found = true }
        }
        guard found else { return false }   // reserved for delivery right now
        setStatus(id, .cancelled)
        log("cancelled", sender: me.paneId, recipient: "", bytes: 0)
        return true
    }

    /// Unread mail for a pane (queued plus reserved-but-not-yet-delivered).
    public func unreadCount(paneId: String) -> Int {
        let reserved = reservations.values.filter { $0.paneId == paneId && $0.consuming }
            .reduce(0) { $0 + $1.items.count }
        return (queues[paneId]?.count ?? 0) + reserved
    }

    public var dedupeRecordCount: Int { accepted.count + refused.count }

    // MARK: Housekeeping

    private func expireIfDue() {
        guard now().timeIntervalSince(lastExpiry) >= 1 else { return }
        expireNow()
    }

    /// Expires old mail and old records; true when any queued mail expired
    /// (the app repaints unread counts then).
    @discardableResult
    public func expireNow() -> Bool {
        let t = now()
        lastExpiry = t
        var changed = false
        for (pane, list) in queues {
            let (keep, old) = list.partitioned { t.timeIntervalSince($0.message.sentAt) <= limits.expiry }
            if !old.isEmpty {
                queues[pane] = keep
                changed = true
                expiredCount += old.count
                for queued in old {
                    setStatus(queued.message.id, .expired)
                    log("expired", sender: queued.senderPaneId, recipient: pane, bytes: 0)
                }
            }
        }
        let horizon = t.addingTimeInterval(-limits.dedupeRetention)
        accepted = accepted.filter { $0.value.at > horizon }
        refusedOrder.removeAll { key in
            guard let record = refused[key], record.at > horizon else { refused[key] = nil; return true }
            return false
        }
        // Outcomes outlive the messages they describe.
        let statusHorizon = t.addingTimeInterval(-2 * limits.expiry)
        statuses = statuses.filter { $0.value.status == .queued || $0.value.at > statusHorizon }
        return changed
    }

    private func setStatus(_ id: String, _ status: Status) {
        guard var record = statuses[id] else { return }
        record.status = status
        record.at = now()
        statuses[id] = record
    }

    private func log(_ event: String, sender: String, recipient: String, bytes: Int) {
        activity.append(ActivityRecord(at: now(), event: event, sender: sender, recipient: recipient, bytes: bytes))
        if activity.count > Self.maxActivityRecords { activity.removeFirst(activity.count - Self.maxActivityRecords) }
    }

    // MARK: Helpers

    private func makeToken() -> String? {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard random(&bytes) else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Control characters other than newline and tab are dropped.
    static func sanitizedBody(_ body: String) -> String {
        String(String.UnicodeScalarView(body.unicodeScalars.filter { scalar in
            scalar == "\n" || scalar == "\t" || !CharacterSet.controlCharacters.contains(scalar)
        }))
    }

    public static func sanitizedLabel(_ label: String) -> String {
        String(sanitizedBody(label).replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ").prefix(64))
    }

    private static func digest(_ handle: String, _ body: String) -> Int {
        var hasher = Hasher()
        hasher.combine(handle)
        hasher.combine(body)
        return hasher.finalize()
    }
}

private extension Array {
    func partitioned(_ keep: (Element) -> Bool) -> (keep: [Element], drop: [Element]) {
        var k: [Element] = [], d: [Element] = []
        for element in self { if keep(element) { k.append(element) } else { d.append(element) } }
        return (k, d)
    }
}

/// FR-66: connections are named by a never-reused id, not by their file
/// descriptor (which the system reuses), so a late reply can only reach the
/// connection it was meant for.
public struct AgentConnectionTable {
    private var fds: [UInt64: Int32] = [:]
    private var next: UInt64 = 0
    public init() {}
    public mutating func open(fd: Int32) -> UInt64 {
        next += 1
        fds[next] = fd
        return next
    }
    public func fd(for id: UInt64) -> Int32? { fds[id] }
    public mutating func close(_ id: UInt64) { fds[id] = nil }
    public var count: Int { fds.count }
}
