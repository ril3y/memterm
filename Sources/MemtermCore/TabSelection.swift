/// FR-67: the tab strip's multi-selection, beside the selected (active) tab.
/// An empty set means "just the active tab". ⌘-click toggles (the first one
/// also takes the active tab), ⇧-click selects the visible range from the
/// active tab, a plain click clears (after mouse-up when it lands inside a
/// multi-selection, so the press can drag the whole selection).

public enum TabPress: Sendable { case plain, command, shift }

public struct TabSelection: Equatable, Sendable {
    public private(set) var ids: [String] = []

    public init() {}

    /// Returns true when the clear waits for `mouseUpWithoutDrag`.
    @discardableResult
    public mutating func press(_ tabId: String, kind: TabPress, activeTabId: String?,
                               visibleOrder: [String]) -> Bool {
        switch kind {
        case .plain:
            if ids.count >= 2, ids.contains(tabId) { return true }
            ids = []
        case .command:
            var set = ids
            if set.isEmpty, let active = activeTabId, active != tabId { set.append(active) }
            if let i = set.firstIndex(of: tabId) { set.remove(at: i) } else { set.append(tabId) }
            ids = Self.sorted(set, by: visibleOrder)
        case .shift:
            guard let active = activeTabId, let from = visibleOrder.firstIndex(of: active),
                  let to = visibleOrder.firstIndex(of: tabId) else {
                ids = [tabId]
                return false
            }
            ids = Array(visibleOrder[min(from, to)...max(from, to)])
        }
        return false
    }

    public mutating func mouseUpWithoutDrag(_ tabId: String) {
        ids = []
    }

    /// Call whenever the strip's order or visibility changes: the selection
    /// becomes the visible sequence filtered to what was selected, so it
    /// stays in strip order and loses closed or hidden tabs.
    public mutating func refresh(visibleOrder: [String]) {
        let selected = Set(ids)
        ids = visibleOrder.filter { selected.contains($0) }
    }

    public mutating func clear() { ids = [] }

    /// Finder's rule: a right-click inside the selection acts on all of it,
    /// outside it on that tab alone.
    public func targets(forContextClickOn tabId: String) -> [String] {
        ids.contains(tabId) ? ids : [tabId]
    }

    private static func sorted(_ ids: [String], by order: [String]) -> [String] {
        let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        return ids.sorted { (rank[$0] ?? Int.max) < (rank[$1] ?? Int.max) }
    }
}
