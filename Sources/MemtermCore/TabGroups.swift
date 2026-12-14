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

    /// Like `adding`, but the tabs land in the GIVEN order (a frozen
    /// multi-drag dropped on a collapsed label), at the end of the group.
    public static func appending(_ orderedIds: [String], to groupId: String,
                                 in entries: [TabGroupEntry]) -> [TabGroupEntry] {
        let moving = Set(orderedIds)
        let present = Set(entries.map(\.tabId))
        let movers = orderedIds.filter { present.contains($0) }
            .map { TabGroupEntry(tabId: $0, groupId: groupId) }
        guard !movers.isEmpty else { return entries }
        var rest = entries.filter { !moving.contains($0.tabId) }
        let insertAt = (rest.lastIndex { $0.groupId == groupId }).map { $0 + 1 } ?? rest.count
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

    /// A label drag: moves group `groupId`'s whole run, keeping its id, to
    /// the slot of pre-move index `index`. It never lands inside another
    /// group's run: moving right it goes after that run, moving left before.
    public static func movingGroup(_ groupId: String, toEntryIndex index: Int,
                                   in entries: [TabGroupEntry]) -> [TabGroupEntry] {
        let run = entries.filter { $0.groupId == groupId }
        guard let first = entries.firstIndex(where: { $0.groupId == groupId }), !run.isEmpty else { return entries }
        let movingRight = index > first
        var rest = entries.filter { $0.groupId != groupId }
        // The target entry (pre-move) and where it sits in `rest`.
        let clamped = min(max(index, 0), entries.count - 1)
        var insertAt: Int
        if entries[clamped].groupId == groupId {
            insertAt = first
        } else {
            let targetId = entries[clamped].tabId
            let pos = rest.firstIndex { $0.tabId == targetId } ?? rest.count
            insertAt = movingRight ? pos + 1 : pos
            if let other = rest.indices.contains(pos) ? rest[pos].groupId : nil {
                if movingRight {
                    while insertAt < rest.count, rest[insertAt].groupId == other { insertAt += 1 }
                } else {
                    while insertAt > 0, rest[insertAt - 1].groupId == other { insertAt -= 1 }
                }
            }
        }
        rest.insert(contentsOf: run, at: min(max(insertAt, 0), rest.count))
        return rest
    }

    /// A multi-tab drag ended with `anchor` (the dragged tab) in place: the
    /// whole `selection` lands there as one block in the selection's own
    /// order (its strip order when the drag began), then the drop rule
    /// decides membership for the block.
    public static func movingSelection(_ selection: [String], anchor: String,
                                       in entries: [TabGroupEntry]) -> [TabGroupEntry] {
        let picked = Set(selection)
        guard picked.contains(anchor), entries.contains(where: { $0.tabId == anchor }) else { return entries }
        let byId = Dictionary(entries.map { ($0.tabId, $0) }, uniquingKeysWith: { first, _ in first })
        let block = selection.compactMap { byId[$0] }
        var rest = entries.filter { !picked.contains($0.tabId) || $0.tabId == anchor }
        let at = rest.firstIndex { $0.tabId == anchor }!
        rest.replaceSubrange(at...at, with: block)
        return afterDrop(block.map(\.tabId), in: rest)
    }

    /// New Group's default name: "Group N" with the lowest unused N.
    public static func defaultName(existing: [String]) -> String {
        let taken = Set(existing)
        var n = 1
        while taken.contains("Group \(n)") { n += 1 }
        return "Group \(n)"
    }

    /// The first preset color no group uses yet (the first preset when all
    /// are). Presets in `avoid` are never a default (they stay pickable by
    /// hand), unless every preset is avoided.
    public static func nextColor(presets: [String], used: Set<String>, avoid: Set<String> = []) -> String {
        let allowed = presets.filter { !avoid.contains($0) }
        let pool = allowed.isEmpty ? presets : allowed
        return pool.first { !used.contains($0) } ?? pool.first ?? "#888888"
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
