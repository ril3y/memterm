import Foundation

/// Founder report 2026-12-16 ("memterm is lagging"): the 2 s capture ran
/// `Adapters.codexSessionId(forCwd:)` for every Codex pane on the main
/// thread, and each call walked all of ~/.codex/sessions (1 GB+, hundreds of
/// files), sorted it, and re-parsed up to 64 first lines of 20 KB+ JSON.
///
/// A rollout's first line (session_meta: cwd and id) never changes once
/// written, so it is read once and kept. The directory walk is shared by
/// every pane and repeated at most once per `listingLifetime`; a session
/// Codex starts is found within that time. Same answer as the uncached
/// lookup: the newest rollout (of the `codexRolloutScanLimit` newest) whose
/// recorded cwd is exactly `cwd`.
public final class CodexRolloutIndex: @unchecked Sendable {
    public static let shared = CodexRolloutIndex()

    struct Meta: Equatable {
        let cwd: String
        let id: String
    }

    private enum FirstLine {
        case meta(Meta)
        case other
    }

    private struct Listing {
        let at: TimeInterval
        let newestFirst: [(url: URL, identity: UInt64?)]
    }

    /// A parsed first line, valid for the file identity it was read from
    /// (Codex review: a file atomically replaced at the same path is new).
    private struct Known {
        let identity: UInt64?
        let firstLine: FirstLine
    }

    public let listingLifetime: TimeInterval
    private let clock: () -> TimeInterval
    private let lock = NSLock()
    private var listings: [String: Listing] = [:]
    /// Per sessions dir: rollout path → its parsed (complete) first line.
    private var firstLines: [String: [String: Known]] = [:]
    private var walkCount = 0
    private var readCount = 0

    /// The walk (a seam: tests stand in a filesystem without identities).
    private let lister: (URL) -> [(url: URL, identity: UInt64?)]

    public init(listingLifetime: TimeInterval = 5,
                clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                lister: @escaping (URL) -> [(url: URL, identity: UInt64?)] = { Adapters.codexRolloutsNewestFirst(in: $0) }) {
        self.listingLifetime = listingLifetime
        self.clock = clock
        self.lister = lister
    }

    public func sessionId(forCwd cwd: String, sessionsDir: URL) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let key = sessionsDir.standardizedFileURL.path
        for file in listing(sessionsDir, key: key).prefix(Adapters.codexRolloutScanLimit) {
            if case .meta(let meta)? = firstLine(file.url, identity: file.identity, key: key),
               meta.cwd == cwd { return meta.id }
        }
        return nil
    }

    // Test seams.
    public var walks: Int { lock.lock(); defer { lock.unlock() }; return walkCount }
    public var firstLineReads: Int { lock.lock(); defer { lock.unlock() }; return readCount }
    public var cachedFirstLines: Int {
        lock.lock(); defer { lock.unlock() }
        return firstLines.values.reduce(0) { $0 + $1.count }
    }

    private func listing(_ dir: URL, key: String) -> [(url: URL, identity: UInt64?)] {
        let now = clock()
        if let listing = listings[key], now - listing.at < listingLifetime { return listing.newestFirst }
        walkCount += 1
        let newest = lister(dir)
        listings[key] = Listing(at: now, newestFirst: newest)
        // Forget rollouts that are gone (deleted or archived by Codex).
        let present = Set(newest.map(\.url.path))
        firstLines[key] = firstLines[key]?.filter { present.contains($0.key) }
        return newest
    }

    private func firstLine(_ url: URL, identity: UInt64?, key: String) -> FirstLine? {
        // No identity, no cache (Codex review): a path alone cannot tell a
        // replaced file from the one that was read.
        if let identity, let known = firstLines[key]?[url.path], known.identity == identity {
            return known.firstLine
        }
        readCount += 1
        guard let read = Adapters.codexFirstLine(of: url) else { return nil }
        let parsed: FirstLine = Adapters.codexSessionMeta(read.line).map { .meta($0) } ?? .other
        // An unfinished line (Codex still writing it) is read again next time.
        if read.complete, identity != nil {
            firstLines[key, default: [:]][url.path] = Known(identity: identity, firstLine: parsed)
        } else {
            firstLines[key]?[url.path] = nil
        }
        return parsed
    }
}
