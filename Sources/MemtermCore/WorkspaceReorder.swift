import Foundation

/// Dragging a workspace chip to a new place in the switcher (founder ask
/// 2026-12-07), along the bar's axis (x on top, y in the sidebar).
public enum WorkspaceReorder {
    /// The index the dragged chip takes: one past every other chip whose
    /// midpoint the pointer has passed.
    public static func targetIndex(midpoints: [Double], pointer: Double, dragged: Int) -> Int {
        midpoints.enumerated().filter { $0.offset != dragged && $0.element < pointer }.count
    }

    public static func moved<T>(_ items: [T], from: Int, to: Int) -> [T] {
        guard items.indices.contains(from) else { return items }
        var items = items
        let item = items.remove(at: from)
        items.insert(item, at: min(max(0, to), items.count))
        return items
    }

    /// The full switcher order after the bar's visible chips were dragged
    /// into `visibleInNewOrder`: hidden workspaces keep their slots.
    public static func merge(all: [String], visibleInNewOrder: [String]) -> [String] {
        let visible = Set(visibleInNewOrder)
        var next = visibleInNewOrder.makeIterator()
        return all.map { visible.contains($0) ? (next.next() ?? $0) : $0 }
    }
}
