import Foundation

/// What survives a reboot on a host (helper slice 1, 2026-12-07): one line per
/// checked folder, from the helper's `storage` answers, plus a headline when
/// something important sits on RAM storage.
public struct HostStorageReport: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let label: String
        public let path: String
        public let fstype: String?
        public let unusable: String?

        public init(label: String, path: String, fstype: String?, unusable: String?) {
            self.label = label
            self.path = path
            self.fstype = fstype
            self.unusable = unusable
        }

        public var storageClass: HostStorageClass {
            unusable != nil ? .unverified : HostStorageClass.classify(fstype: fstype)
        }
    }

    public let entries: [Entry]

    public init(entries: [Entry]) { self.entries = entries }

    public var lines: [String] {
        entries.map { entry in
            let verdict: String
            if let unusable = entry.unusable {
                verdict = "not usable (\(unusable))"
            } else {
                switch entry.storageClass {
                case .volatile: verdict = "RAM storage, lost on reboot"
                case .persistentCandidate, .persistent: verdict = "disk (\(entry.fstype ?? "?")), likely kept"
                case .unverified: verdict = entry.fstype.map { "\($0), can't tell" } ?? "can't tell"
                }
            }
            return "\(entry.label) (\(entry.path)): \(verdict)"
        }
    }

    /// e.g. "Codex sessions are on RAM storage"; nil when nothing is.
    public var headline: String? {
        let volatile = entries.filter { $0.unusable == nil && $0.storageClass == .volatile }.map(\.label)
        guard !volatile.isEmpty else { return nil }
        let names = volatile.count == 1 ? volatile[0]
            : volatile.dropLast().joined(separator: ", ") + " and " + volatile.last!
        return "\(names) \(volatile.count == 1 ? "is" : "are") on RAM storage"
    }
}
