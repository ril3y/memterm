import CryptoKit
import Foundation

/// FR-69 (Hosts spec 2026-12-04): one revision of a managed workspace as kept
/// in the host account's private store (`<store>/hosts/v1/workspaces/<uuid>/`)
/// and cached on each enrolled Mac.
///
/// What is NOT here, by design: scrollback, shell history, terminal input,
/// agent messages, environment, credentials, SSH options, runnable command
/// strings and Mac-local metadata (local pane ids, colors of other accounts'
/// tabs). A resume command is rebuilt on the Mac by Adapters from the agent
/// kind and validated session id; the host never supplies command text.
public struct HostRecord: Codable, Equatable, Sendable {
    public static let formatMajor = 1
    public static let formatMinor = 0
    public static let maxRecordBytes = 256 * 1024
    public static let maxSlots = 128
    public static let maxTabs = 128
    public static let maxGroups = 64
    public static let maxSplitDepth = 16
    public static let maxNameBytes = 256
    public static let maxPathBytes = 4096
    /// Revision numbers share the filename's nine digits (HostStoreLayout).
    public static let maxRevision = 999_999_999

    public enum State: String, Codable, Sendable { case active, archived, deleted }

    public var formatMajor: Int
    public var formatMinor: Int
    public var storeId: String
    public var workspaceId: String
    public var revision: Int
    /// Hex SHA-256 of the exact published bytes of the revision this one
    /// replaces; nil only for revision 1.
    public var parentDigest: String?
    /// The Mac installation that wrote this revision.
    public var writerId: String
    /// Idempotency key: a retried publish of the same change is recognized.
    public var changeId: String
    /// Display only (seconds since 1970). Never used to pick a winner.
    public var savedAt: Int64
    public var state: State
    public var workspace: HostWorkspace
    public var slots: [HostPaneSlot]

    public init(storeId: String, workspaceId: String, revision: Int, parentDigest: String?, writerId: String,
                changeId: String, savedAt: Int64, state: State, workspace: HostWorkspace, slots: [HostPaneSlot]) {
        self.formatMajor = Self.formatMajor
        self.formatMinor = Self.formatMinor
        self.storeId = storeId
        self.workspaceId = workspaceId
        self.revision = revision
        self.parentDigest = parentDigest
        self.writerId = writerId
        self.changeId = changeId
        self.savedAt = savedAt
        self.state = state
        self.workspace = workspace
        self.slots = slots
    }

    /// A deletion marker: no payload, kept so stale writers can't resurrect
    /// the workspace. `parentDigest` is the digest of the published bytes of
    /// `record`.
    public static func tombstone(of record: HostRecord, parentDigest: String, writerId: String,
                                 changeId: String, savedAt: Int64) throws -> HostRecord {
        guard record.revision < maxRevision else { throw HostRecordError.revisionsExhausted }
        return HostRecord(storeId: record.storeId, workspaceId: record.workspaceId, revision: record.revision + 1,
                          parentDigest: parentDigest, writerId: writerId, changeId: changeId, savedAt: savedAt,
                          state: .deleted, workspace: HostWorkspace(name: "", tabs: [], selectedSlot: nil, groups: []),
                          slots: [])
    }

    // MARK: Canonical encoding

    /// Byte-stable encoding: sorted keys, slots ordered by id. A writer
    /// publishes exactly these bytes, so the digest of the file equals the
    /// digest of the record it wrote.
    public func canonicalBytes() throws -> Data {
        var copy = self
        copy.slots.sort { $0.id < $1.id }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(copy)
    }

    public func digest() throws -> String {
        Self.digest(of: try canonicalBytes())
    }

    public static func digest(of bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Ingress

    public struct Version: Equatable, Sendable {
        public let major: Int
        public let minor: Int
    }

    /// Reads only the format version, so a record this build can't edit can
    /// still be shown with a version notice (its bytes kept opaque).
    public static func peekVersion(_ bytes: Data) -> Version? {
        struct Header: Decodable { let formatMajor: Int; let formatMinor: Int }
        guard bytes.count <= maxRecordBytes,
              let h = try? JSONDecoder().decode(Header.self, from: bytes) else { return nil }
        return Version(major: h.formatMajor, minor: h.formatMinor)
    }

    /// What a reader must already know about a file before applying it.
    public struct Expectation: Equatable, Sendable {
        public var storeId: String
        public var workspaceId: String
        /// The revision named by the file, when read by name.
        public var revision: Int?
        public init(storeId: String, workspaceId: String, revision: Int?) {
            self.storeId = storeId
            self.workspaceId = workspaceId
            self.revision = revision
        }
    }

    /// The single ingress for record bytes: refuses an unknown major and any
    /// newer minor (Codable would silently drop fields this build doesn't
    /// know, so re-publishing it would lose data), decodes, validates, checks
    /// the expected identity, and returns the digest of the exact bytes.
    public static func ingest(_ bytes: Data, expecting expected: Expectation) throws -> HostRecordFile {
        guard bytes.count <= maxRecordBytes else { throw HostRecordError.tooLarge(bytes.count) }
        guard let version = peekVersion(bytes) else { throw HostRecordError.malformed }
        guard version.major == formatMajor else { throw HostRecordError.unsupportedMajor(version.major) }
        guard version.minor <= formatMinor else { throw HostRecordError.newerMinor(version.minor) }
        let record: HostRecord
        do { record = try JSONDecoder().decode(HostRecord.self, from: bytes) } catch { throw HostRecordError.malformed }
        try record.validate()
        guard record.storeId == expected.storeId, record.workspaceId == expected.workspaceId,
              expected.revision.map({ $0 == record.revision }) ?? true else {
            throw HostRecordError.identityMismatch
        }
        return HostRecordFile(record: record, digest: digest(of: bytes))
    }

    // MARK: Validation

    public func validate() throws {
        guard formatMajor == Self.formatMajor else { throw HostRecordError.unsupportedMajor(formatMajor) }
        guard formatMinor <= Self.formatMinor else { throw HostRecordError.newerMinor(formatMinor) }
        for id in [storeId, workspaceId, writerId, changeId] { try Self.requireUUID(id) }
        guard (1...Self.maxRevision).contains(revision) else { throw HostRecordError.invalid("revision") }
        if revision == 1 {
            guard parentDigest == nil else { throw HostRecordError.invalid("parentDigest on revision 1") }
        } else {
            guard let p = parentDigest, Self.isHexDigest(p) else { throw HostRecordError.invalid("parentDigest") }
        }
        if state == .deleted {
            guard slots.isEmpty, workspace.tabs.isEmpty, workspace.groups.isEmpty, workspace.name.isEmpty,
                  workspace.selectedSlot == nil else {
                throw HostRecordError.invalid("tombstone carries a payload")
            }
            return try checkSize()
        }
        try Self.requireText(workspace.name, field: "workspace name")
        guard slots.count <= Self.maxSlots, workspace.tabs.count <= Self.maxTabs,
              workspace.groups.count <= Self.maxGroups else { throw HostRecordError.invalid("too many items") }
        var slotIds = Set<String>()
        for slot in slots {
            try Self.requireUUID(slot.id)
            guard slotIds.insert(slot.id).inserted else { throw HostRecordError.invalid("duplicate slot") }
            if let cwd = slot.cwd { try Self.requirePath(cwd) }
            if let name = slot.programName { try Self.requireText(name, field: "program name") }
            if let agent = slot.agent {
                try Self.requireUUID(agent.sessionId)
                // Only proof, never a guess, may name an exact session.
                guard slot.evidence.provesAgentSession else { throw HostRecordError.invalid("unproven agent claim") }
            }
            if let boot = slot.bootId { try Self.requireToken(boot, field: "boot id") }
        }
        var groupIds = Set<String>()
        for group in workspace.groups {
            try Self.requireUUID(group.id)
            guard groupIds.insert(group.id).inserted else { throw HostRecordError.invalid("duplicate group") }
            guard group.name.count <= TabGroup.nameLimit else { throw HostRecordError.invalid("group name") }
            try Self.requireText(group.name, field: "group name")
            guard Self.isHexColor(group.color) else { throw HostRecordError.invalid("group color") }
        }
        var tabIds = Set<String>()
        var usedGroups = Set<String>()
        var referenced = [String]()
        for tab in workspace.tabs {
            try Self.requireUUID(tab.id)
            guard tabIds.insert(tab.id).inserted else { throw HostRecordError.invalid("duplicate tab") }
            try Self.requireText(tab.name, field: "tab name")
            if let g = tab.groupId {
                guard groupIds.contains(g) else { throw HostRecordError.invalid("unknown group") }
                usedGroups.insert(g)
            }
            try Self.collect(tab.root, depth: 0, into: &referenced)
        }
        // As locally (FR-67), an empty group is dropped, not saved.
        guard usedGroups == groupIds else { throw HostRecordError.invalid("empty group") }
        guard referenced.count == Set(referenced).count else { throw HostRecordError.invalid("slot used twice") }
        guard Set(referenced) == slotIds else { throw HostRecordError.invalid("layout and slots disagree") }
        if let selected = workspace.selectedSlot {
            guard slotIds.contains(selected) else { throw HostRecordError.invalid("selected slot") }
        }
        try checkSize()
    }

    private func checkSize() throws {
        let size = try canonicalBytes().count
        guard size <= Self.maxRecordBytes else { throw HostRecordError.tooLarge(size) }
    }

    private static func collect(_ node: HostSplitNode, depth: Int, into ids: inout [String]) throws {
        guard depth <= maxSplitDepth else { throw HostRecordError.invalid("split depth") }
        switch node {
        case .slot(let id):
            ids.append(id)
        case .split(_, let fraction, let first, let second):
            guard fraction.isFinite, fraction > 0, fraction < 1 else { throw HostRecordError.invalid("fraction") }
            try collect(first, depth: depth + 1, into: &ids)
            try collect(second, depth: depth + 1, into: &ids)
        }
    }

    static func isUUID(_ s: String) -> Bool {
        s.utf8.count == 36 && UUID(uuidString: s) != nil
    }

    private static func requireUUID(_ s: String) throws {
        guard isUUID(s) else { throw HostRecordError.invalid("uuid") }
    }

    private static func isHexDigest(_ s: String) -> Bool {
        s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func isHexColor(_ s: String) -> Bool {
        let u = Array(s.utf8)
        return u.count == 7 && u[0] == 35 && u.dropFirst().allSatisfy {
            (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0)
        }
    }

    private static func hasControl(_ s: String) -> Bool {
        s.unicodeScalars.contains { $0.value < 0x20 || (0x7f...0x9f).contains($0.value) }
    }

    private static func requireText(_ s: String, field: String) throws {
        guard s.utf8.count <= maxNameBytes, !hasControl(s) else { throw HostRecordError.invalid(field) }
    }

    private static func requireToken(_ s: String, field: String) throws {
        let ok = !s.isEmpty && s.utf8.count <= 64 && s.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
        }
        guard ok else { throw HostRecordError.invalid(field) }
    }

    private static func requirePath(_ s: String) throws {
        guard s.hasPrefix("/"), s.utf8.count <= maxPathBytes, !hasControl(s) else {
            throw HostRecordError.invalid("path")
        }
    }
}

/// A validated record plus the digest of the exact bytes it was read from.
public struct HostRecordFile: Equatable, Sendable {
    public let record: HostRecord
    public let digest: String
}

public enum HostRecordError: Error, Equatable {
    case malformed
    case unsupportedMajor(Int)
    /// Written by a newer memterm: shown read-only, never re-published here.
    case newerMinor(Int)
    case tooLarge(Int)
    case invalid(String)
    /// The file isn't the store/workspace/revision the reader asked for.
    case identityMismatch
    case revisionsExhausted
}

public struct HostWorkspace: Codable, Equatable, Sendable {
    public var name: String
    public var tabs: [HostTab]
    public var selectedSlot: String?
    /// FR-67 groups owned by this workspace (only ones some tab names).
    public var groups: [HostTabGroup]

    public init(name: String, tabs: [HostTab], selectedSlot: String?, groups: [HostTabGroup] = []) {
        self.name = name
        self.tabs = tabs
        self.selectedSlot = selectedSlot
        self.groups = groups
    }
}

public struct HostTab: Codable, Equatable, Sendable {
    /// Stable across revisions and Macs.
    public var id: String
    public var name: String
    public var groupId: String?
    public var root: HostSplitNode

    public init(id: String, name: String, groupId: String? = nil, root: HostSplitNode) {
        self.id = id
        self.name = name
        self.groupId = groupId
        self.root = root
    }
}

public struct HostTabGroup: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var color: String
    public var collapsed: Bool

    public init(id: String, name: String, color: String, collapsed: Bool) {
        self.id = id
        self.name = name
        self.color = color
        self.collapsed = collapsed
    }
}

/// The managed panes of one tab: only this host account's slots (unary
/// splits left by local panes are collapsed before saving).
public indirect enum HostSplitNode: Codable, Equatable, Sendable {
    case slot(String)
    case split(vertical: Bool, fraction: Double, first: HostSplitNode, second: HostSplitNode)
}

/// How a slot's folder / agent was established (shown as fidelity).
public enum HostEvidence: String, Codable, Sendable {
    case shellCwd
    case openSessionFile
    case resumeArgument
    case sessionRegistry
    case unverified

    /// Evidence strong enough to name an exact agent session.
    public var provesAgentSession: Bool {
        switch self {
        case .openSessionFile, .resumeArgument, .sessionRegistry: return true
        case .shellCwd, .unverified: return false
        }
    }
}

/// Where an agent's own session files live, as classified on the host.
public enum HostStorageClass: String, Codable, Sendable {
    case persistent
    case persistentCandidate
    case volatile
    case unverified
}

public enum HostAgentKind: String, Codable, Sendable { case codex, claude }

public struct HostAgentRef: Codable, Equatable, Sendable {
    public var kind: HostAgentKind
    public var sessionId: String

    public init(kind: HostAgentKind, sessionId: String) {
        self.kind = kind
        self.sessionId = sessionId
    }
}

public struct HostPaneSlot: Codable, Equatable, Sendable {
    public var id: String
    /// Last confirmed absolute remote folder.
    public var cwd: String?
    /// Short display name of the foreground program, never its arguments.
    public var programName: String?
    /// Present only when the agent session was proven, not guessed.
    public var agent: HostAgentRef?
    public var observedAt: Int64
    public var evidence: HostEvidence
    /// The host's boot identity when this was observed, so another Mac can
    /// tell a same-boot drop from a reboot.
    public var bootId: String?
    /// Storage class of the agent's session files at observation time.
    public var providerStorage: HostStorageClass?

    public init(id: String, cwd: String?, programName: String?, agent: HostAgentRef?,
                observedAt: Int64, evidence: HostEvidence, bootId: String? = nil,
                providerStorage: HostStorageClass? = nil) {
        self.id = id
        self.cwd = cwd
        self.programName = programName
        self.agent = agent
        self.observedAt = observedAt
        self.evidence = evidence
        self.bootId = bootId
        self.providerStorage = providerStorage
    }
}
