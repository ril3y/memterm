import Foundation

/// FR-69 (Hosts spec, "Publication protocol"): the on-host layout of the
/// shared store. Each workspace keeps immutable numbered revision files; a
/// writer stages a temp file on the same filesystem and hard-links it to the
/// next `rev-NNNNNNNNN.json` with exclusive create, so only one writer can
/// claim a revision and a winner is never replaced. The helper executes the
/// file operations; this type only names and validates the paths, so nothing
/// derived from record text or user input can steer a write elsewhere.
public struct HostStoreLayout: Equatable, Sendable {
    public static let keepRevisions = 2
    private static let revisionDigits = 9

    public let storeRoot: String

    public init(storeRoot: String) throws {
        guard Self.isSafeAbsolute(storeRoot) else { throw HostRecordError.invalid("store root") }
        self.storeRoot = storeRoot
    }

    public var workspacesDir: String { join(storeRoot, "hosts/v1/workspaces") }

    public func workspaceDir(_ workspaceId: String) throws -> String {
        guard HostRecord.isUUID(workspaceId) else { throw HostRecordError.invalid("workspace id") }
        return workspacesDir + "/" + workspaceId
    }

    public func revisionPath(_ workspaceId: String, revision: Int) throws -> String {
        guard (1...HostRecord.maxRevision).contains(revision) else { throw HostRecordError.invalid("revision") }
        return try workspaceDir(workspaceId) + "/" + Self.fileName(revision: revision)
    }

    public static func fileName(revision: Int) -> String {
        "rev-" + String(format: "%0\(revisionDigits)d", revision) + ".json"
    }

    /// Strict parse: anything else in the directory (temp files, notes) is
    /// not a revision.
    public static func revision(fromFileName name: String) -> Int? {
        let prefix = "rev-", suffix = ".json"
        guard name.hasPrefix(prefix), name.hasSuffix(suffix),
              name.utf8.count == prefix.utf8.count + revisionDigits + suffix.utf8.count else { return nil }
        let digits = name.dropFirst(prefix.count).dropLast(suffix.count)
        guard digits.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int(digits), n >= 1 else { return nil }
        return n
    }

    public static func latestRevision(in names: [String]) -> Int? {
        names.compactMap(revision(fromFileName:)).max()
    }

    /// Complete revision files older than the newest `keep`. The current
    /// revision is never prunable. When the current revision is a deletion
    /// tombstone, every earlier payload goes (explicit host delete purges
    /// prior revisions; only the minimal tombstone stays).
    public static func prunable(in names: [String], keep: Int = keepRevisions,
                                latestIsTombstone: Bool = false) -> [String] {
        let revs = names.compactMap { n in revision(fromFileName: n).map { (n, $0) } }.sorted { $0.1 > $1.1 }
        return revs.dropFirst(latestIsTombstone ? 1 : max(1, keep)).map(\.0)
    }

    private func join(_ a: String, _ b: String) -> String {
        a == "/" ? "/" + b : a + "/" + b
    }

    private static func isSafeAbsolute(_ p: String) -> Bool {
        guard p.hasPrefix("/"), p.utf8.count <= HostRecord.maxPathBytes else { return false }
        if p == "/" { return true }
        guard !p.hasSuffix("/") else { return false }
        guard !p.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else { return false }
        let parts = p.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        return parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}
