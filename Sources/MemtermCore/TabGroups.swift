/// FR-67: tab groups inside a workspace. A group is a name, a color and a
/// collapsed flag; membership lives on each tab. The rules here keep a
/// group's tabs adjacent in strip order whatever produced the order.

public struct TabGroup: Equatable, Sendable {
    public static let nameLimit = 40

    public var id: String
    public var workspaceId: String
    public var name: String
    public var color: String
    public var collapsed: Bool

    public init(id: String, workspaceId: String, name: String, color: String, collapsed: Bool = false) {
        self.id = id
        self.workspaceId = workspaceId
        self.name = String(name.prefix(Self.nameLimit))
        self.color = color
        self.collapsed = collapsed
    }
}

/// One tab in strip order, with its group (nil = ungrouped).
public struct TabGroupEntry: Equatable, Sendable {
    public var tabId: String
    public var groupId: String?

    public init(tabId: String, groupId: String?) {
        self.tabId = tabId
        self.groupId = groupId
    }
}

/// One window's tabs, for the cross-window repair.
public struct TabGroupWindow: Equatable, Sendable {
    public var workspaceId: String
    public var entries: [TabGroupEntry]

    public init(workspaceId: String, entries: [TabGroupEntry]) {
        self.workspaceId = workspaceId
        self.entries = entries
    }
}

public enum TabGroupOrder {
    /// Restore / merge repair across windows: a tab keeps a group only if
    /// the group exists and belongs to the tab's own workspace; then the
    /// first window holding a group keeps it and later windows' tabs are
    /// ungrouped (one group is never drawn twice). Each window comes back
    /// contiguous.
    public static func repairedAcrossWindows(_ windows: [TabGroupWindow],
                                             groups: [String: TabGroup]) -> [[TabGroupEntry]] {
        var owner: [String: Int] = [:]
        return windows.enumerated().map { index, window in
            let known = Set(groups.values.filter { $0.workspaceId == window.workspaceId }.map(\.id))
            var entries = window.entries.map { entry -> TabGroupEntry in
                guard let g = entry.groupId, known.contains(g) else {
                    return TabGroupEntry(tabId: entry.tabId, groupId: nil)
                }
                return entry
            }
            for i in entries.indices {
                guard let g = entries[i].groupId else { continue }
                if let first = owner[g], first != index {
                    entries[i].groupId = nil
                } else {
                    owner[g] = index
                }
            }
            return normalized(entries, known: known)
        }
    }

    /// Ungroups any tab whose group is not in `known`, then gathers each
    /// group's members to the position of its first member (relative order
    /// kept). The repair applied on restore and after every mutation.
    public static func normalized(_ entries: [TabGroupEntry], known: Set<String>) -> [TabGroupEntry] {
        let cleaned = entries.map { entry -> TabGroupEntry in
            guard let g = entry.groupId, known.contains(g) else {
                return TabGroupEntry(tabId: entry.tabId, groupId: nil)
            }
            return entry
        }
        var members: [String: [TabGroupEntry]] = [:]
        for entry in cleaned { if let g = entry.groupId { members[g, default: []].append(entry) } }
        var emitted = Set<String>()
        var result: [TabGroupEntry] = []
        for entry in cleaned {
            guard let g = entry.groupId else { result.append(entry); continue }
            guard emitted.insert(g).inserted else { continue }
            result.append(contentsOf: members[g] ?? [])
        }
        return result
    }

    /// Moves `tabIds` (taken in strip order) into `groupId`. With existing
    /// members they go to the end of the group's run; otherwise a new group
    /// forms where the first of them sits (pushed past any other group's run
    /// it would otherwise split).
    public static func adding(_ tabIds: [String], to groupId: String, in entries: [TabGroupEntry]) -> [TabGroupEntry] {
        let moving = Set(tabIds)
        let movers = entries.filter { moving.contains($0.tabId) }
            .map { TabGroupEntry(tabId: $0.tabId, groupId: groupId) }
        guard !movers.isEmpty else { return entries }
        var rest = entries.filter { !moving.contains($0.tabId) }
        let insertAt: Int
        if let last = rest.lastIndex(where: { $0.groupId == groupId }) {
            insertAt = last + 1
        } else {
            let firstIndex = entries.firstIndex { moving.contains($0.tabId) }!
            var index = entries[..<firstIndex].filter { !moving.contains($0.tabId) }.count
            // Never land inside another group's run.
            if index > 0, index < rest.count, let g = rest[index].groupId, rest[index - 1].groupId == g {
                while index < rest.count, rest[index].groupId == g { index += 1 }
            }
            insertAt = index
        }
        rest.insert(contentsOf: movers, at: insertAt)
        return normalized(rest, known: groupIds(rest))
    }

    /// Ungroups `tabIds`; each lands immediately after its former group's
    /// remaining run.
    public static func removing(_ tabIds: [String], in entries: [TabGroupEntry]) -> [TabGroupEntry] {
        let leaving = Set(tabIds)
        var result: [TabGroupEntry] = []
        var index = 0
        while index < entries.count {
            guard let g = entries[index].groupId else { result.append(entries[index]); index += 1; continue }
            var end = index
            while end < entries.count, entries[end].groupId == g { end += 1 }
            let run = entries[index..<end]
            result.append(contentsOf: run.filter { !leaving.contains($0.tabId) })
            result.append(contentsOf: run.filter { leaving.contains($0.tabId) }
                .map { TabGroupEntry(tabId: $0.tabId, groupId: nil) })
            index = end
        }
        return result
    }

    /// The drop rule, applied after a drag has placed `moved` contiguously:
    /// between two members of one group joins it; at the edge of the movers'
    /// own group stays in it; anywhere else leaves.
    public static func afterDrop(_ moved: [String], in entries: [TabGroupEntry]) -> [TabGroupEntry] {
        let movingSet = Set(moved)
        let indices = entries.indices.filter { movingSet.contains(entries[$0].tabId) }
        guard let first = indices.first, let last = indices.last else { return entries }
        let before = first > 0 ? entries[first - 1].groupId : nil
        let after = last + 1 < entries.count ? entries[last + 1].groupId : nil
        let own = Set(indices.map { entries[$0].groupId })
        let target: String?
        if let before, before == after {
            target = before
        } else if own.count == 1, let g = own.first ?? nil, before == g || after == g {
            target = g
        } else {
            target = nil
        }
        var result = entries
        for i in indices { result[i].groupId = target }
        return normalized(result, known: groupIds(result))
    }

    public static func liveGroupIds(_ entries: [TabGroupEntry]) -> Set<String> { groupIds(entries) }

    public static func isContiguous(_ entries: [TabGroupEntry]) -> Bool {
        var closed = Set<String>()
        var current: String?
        for entry in entries {
            if entry.groupId != current {
                if let current { closed.insert(current) }
                if let g = entry.groupId, closed.contains(g) { return false }
                current = entry.groupId
            }
        }
        return true
    }

    private static func groupIds(_ entries: [TabGroupEntry]) -> Set<String> {
        Set(entries.compactMap(\.groupId))
    }
}
