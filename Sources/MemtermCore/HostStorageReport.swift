import Foundation

/// What survives a reboot on a host (helper slice 1, Codex review 2026-12-07):
/// one line per checked folder, saying what was actually measured (the
/// folder itself, what it resolves to, or the nearest existing ancestor if it
/// isn't created yet), plus a headline when something sits on RAM storage.
public struct HostStorageReport: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let label: String
        public let path: String
        public let resolved: String?
        public let exists: Bool?
        public let fstype: String?
        public let unusable: String?
        public let failed: Bool

        public init(label: String, path: String, resolved: String?, exists: Bool?, fstype: String?, unusable: String?) {
            self.label = label
            self.path = path
            self.resolved = resolved
            self.exists = exists
            self.fstype = fstype
            self.unusable = unusable
            self.failed = false
        }

        private init(unavailable label: String, path: String) {
            self.label = label
            self.path = path
            resolved = nil
            exists = nil
            fstype = nil
            unusable = nil
            failed = true
        }

        /// A check that didn't run or didn't answer.
        public static func unavailable(label: String, path: String) -> Entry { Entry(unavailable: label, path: path) }

        public var storageClass: HostStorageClass {
            failed || unusable != nil ? .unverified : HostStorageClass.classify(fstype: fstype)
        }
    }

    public let entries: [Entry]
    /// Set on a report kept from an earlier connection.
    public let historicalSince: String?

    public init(entries: [Entry], historicalSince: String? = nil) {
        self.entries = entries
        self.historicalSince = historicalSince
    }

    public func historical(since: String) -> HostStorageReport {
        HostStorageReport(entries: entries, historicalSince: since)
    }

    public var lines: [String] {
        (historicalSince.map { ["From the last connection (\($0)):"] } ?? []) + entries.map { entry in
            var where_ = entry.path
            if entry.exists == false, let resolved = entry.resolved {
                where_ += ", not created yet; measured at \(resolved)"
            } else if let resolved = entry.resolved, resolved != entry.path {
                where_ += ", which is \(resolved)"
            }
            let verdict: String
            if entry.failed {
                verdict = "couldn't check"
            } else if let unusable = entry.unusable {
                verdict = "not usable (\(unusable))"
            } else {
                switch entry.storageClass {
                case .volatile: verdict = "RAM storage, lost on reboot"
                case .persistentCandidate, .persistent: verdict = "disk (\(entry.fstype ?? "?")), likely kept"
                case .unverified: verdict = entry.fstype.map { "\($0), can't tell" } ?? "can't tell"
                }
            }
            return "\(entry.label) (\(where_)): \(verdict)"
        }
    }

    /// e.g. "Codex sessions are on RAM storage"; nil when nothing is.
    /// Qualified for folders not created yet (only an ancestor was
    /// measured) and for a report from an earlier connection.
    public var headline: String? {
        func names(_ list: [String]) -> String {
            list.count == 1 ? list[0] : list.dropLast().joined(separator: ", ") + " and " + list.last!
        }
        let volatile = entries.filter { !$0.failed && $0.unusable == nil && $0.storageClass == .volatile }
        let measured = volatile.filter { $0.exists != false }.map(\.label)
        let estimated = volatile.filter { $0.exists == false }.map(\.label)
        var parts: [String] = []
        if !measured.isEmpty { parts.append("\(names(measured)) \(measured.count == 1 ? "is" : "are") on RAM storage") }
        if !estimated.isEmpty { parts.append("\(names(estimated)) would be (not created yet)") }
        guard !parts.isEmpty else { return nil }
        if measured.isEmpty { parts[0] = parts[0].replacingOccurrences(of: " would be (not created yet)", with: " would be on RAM storage (not created yet)") }
        return (historicalSince == nil ? "" : "Last connection: ") + parts.joined(separator: "; ")
    }
}
