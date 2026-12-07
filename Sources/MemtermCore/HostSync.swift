import Foundation

/// FR-69 (Hosts spec 2026-12-04, "The two copies and concurrent writers"):
/// the decision a Mac makes on reconnect from its acknowledged revision, any
/// pending local change, and what the host currently holds. No clock-based
/// winner and no silent overwrite: anything ambiguous is a conflict that keeps
/// both versions.
public struct HostSyncRevision: Equatable, Sendable {
    public var revision: Int
    public var digest: String
    public init(revision: Int, digest: String) {
        self.revision = revision
        self.digest = digest
    }
}

/// A local change not yet acknowledged by the host.
public struct HostSyncPending: Equatable, Sendable {
    public var changeId: String
    /// Digest of the record bytes this change will publish (or published).
    public var digest: String
    public init(changeId: String, digest: String) {
        self.changeId = changeId
        self.digest = digest
    }
}

public struct HostSyncLocal: Equatable, Sendable {
    public var acked: HostSyncRevision?
    public var pending: HostSyncPending?
    public init(acked: HostSyncRevision?, pending: HostSyncPending?) {
        self.acked = acked
        self.pending = pending
    }
}

public struct HostSyncLatest: Equatable, Sendable {
    public var revision: Int
    public var digest: String
    public var changeId: String
    public var deleted: Bool
    public init(revision: Int, digest: String, changeId: String, deleted: Bool) {
        self.revision = revision
        self.digest = digest
        self.changeId = changeId
        self.deleted = deleted
    }
}

public enum HostSyncObservation: Equatable, Sendable {
    case missing
    case latest(HostSyncLatest)
}

public enum HostSyncConflict: Equatable, Sendable {
    /// Both this Mac and another writer changed the workspace.
    case bothChanged
    /// Same revision number, different bytes.
    case divergent
    /// The host holds an older revision than this Mac acknowledged (e.g. a
    /// NAS restored from backup or a power-loss rollback).
    case rolledBack
    /// The record this Mac acknowledged is gone.
    case missingOnHost
    /// Another writer deleted the workspace while this Mac has unpublished
    /// edits: publication stops; the local version stays for Keep as copy.
    case deletedWhileEditing
}

public enum HostSyncAction: Equatable, Sendable {
    case upToDate
    case fetch(revision: Int)
    case publish(revision: Int, parentDigest: String?)
    /// A publish that landed earlier but whose acknowledgement was lost.
    case acknowledge(revision: Int, digest: String)
    case conflict(HostSyncConflict)
    /// The workspace was deleted on the host and this Mac has nothing
    /// unpublished: stop writing and offer to drop the local copy.
    case deletedOnHost
    /// No revision number is left; only Keep as copy can continue.
    case revisionsExhausted
}

public enum HostSync {
    public static func reconcile(local: HostSyncLocal, host: HostSyncObservation) -> HostSyncAction {
        guard case .latest(let latest) = host else {
            if local.acked != nil { return .conflict(.missingOnHost) }
            return local.pending == nil ? .upToDate : .publish(revision: 1, parentDigest: nil)
        }
        let dirty = local.pending != nil
        // Our own change already landed: idempotent retry.
        if let pending = local.pending, latest.changeId == pending.changeId, latest.digest == pending.digest {
            return .acknowledge(revision: latest.revision, digest: latest.digest)
        }
        func deleted() -> HostSyncAction { dirty ? .conflict(.deletedWhileEditing) : .deletedOnHost }
        guard let acked = local.acked else {
            // Never acknowledged anything here, yet the host has a record.
            if latest.deleted { return deleted() }
            return dirty ? .conflict(.bothChanged) : .fetch(revision: latest.revision)
        }
        // History checks come before deletion: a tombstone older than what
        // this Mac acknowledged, or at the same number with other bytes, is
        // a rollback/divergence, not a clean delete.
        if latest.revision < acked.revision { return .conflict(.rolledBack) }
        if latest.revision == acked.revision {
            guard latest.digest == acked.digest else { return .conflict(.divergent) }
            if latest.deleted { return deleted() }
            guard dirty else { return .upToDate }
            guard acked.revision < HostRecord.maxRevision else { return .revisionsExhausted }
            return .publish(revision: acked.revision + 1, parentDigest: acked.digest)
        }
        if latest.deleted { return deleted() }
        return dirty ? .conflict(.bothChanged) : .fetch(revision: latest.revision)
    }
}

extension HostRecord {
    /// "Keep local as copy": the same layout, folders, groups and agent
    /// references under new workspace, tab, group and slot ids, as revision 1.
    public func independentCopy(nameSuffix: String, writerId: String, changeId: String, savedAt: Int64,
                                newId: () -> String) -> HostRecord {
        var slotMap: [String: String] = [:]
        for slot in slots { slotMap[slot.id] = newId() }
        var groupMap: [String: String] = [:]
        for group in workspace.groups { groupMap[group.id] = newId() }
        func remap(_ node: HostSplitNode) -> HostSplitNode {
            switch node {
            case .slot(let id): return .slot(slotMap[id] ?? id)
            case .split(let v, let f, let a, let b): return .split(vertical: v, fraction: f, first: remap(a), second: remap(b))
            }
        }
        let tabs = workspace.tabs.map {
            HostTab(id: newId(), name: $0.name, groupId: $0.groupId.map { groupMap[$0] ?? $0 }, root: remap($0.root))
        }
        let groups = workspace.groups.map {
            HostTabGroup(id: groupMap[$0.id] ?? $0.id, name: $0.name, color: $0.color, collapsed: $0.collapsed)
        }
        let newSlots = slots.map { s -> HostPaneSlot in
            var c = s
            c.id = slotMap[s.id] ?? s.id
            return c
        }
        var name = workspace.name + nameSuffix
        while name.utf8.count > HostRecord.maxNameBytes { name.removeLast() }
        return HostRecord(storeId: storeId, workspaceId: newId(), revision: 1, parentDigest: nil, writerId: writerId,
                          changeId: changeId, savedAt: savedAt, state: .active,
                          workspace: HostWorkspace(name: name, tabs: tabs,
                                                   selectedSlot: workspace.selectedSlot.map { slotMap[$0] ?? $0 },
                                                   groups: groups),
                          slots: newSlots)
    }
}
