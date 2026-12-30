import Foundation

/// The tabs selected, in order, with a position in that list: Back and
/// Forward (the mouse's side buttons, ⌘[ and ⌘]) move through it like a
/// browser's history (founder 2026-12-30). Ids are tab ids; one history for
/// the whole app, so going back can cross workspaces and windows.
public struct TabHistory: Equatable, Sendable {
    public private(set) var entries: [String] = []
    /// Where the person is in `entries` (-1 while empty).
    public private(set) var index = -1
    public let limit: Int

    public init(limit: Int = 100) {
        self.limit = max(1, limit)
    }

    /// A selection made any other way than Back/Forward: the forward part is
    /// dropped (as in a browser) and `id` becomes the newest entry.
    /// Reselecting the current tab changes nothing.
    public mutating func visit(_ id: String) {
        if entries.indices.contains(index), entries[index] == id { return }
        entries.removeSubrange((index + 1)...)
        entries.append(id)
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
        index = entries.count - 1
    }

    /// The nearest earlier tab that is still open, or nil (staying put).
    public mutating func back(isLive: (String) -> Bool) -> String? {
        step(-1, isLive: isLive)
    }

    /// The nearest later tab that is still open, or nil (staying put).
    public mutating func forward(isLive: (String) -> Bool) -> String? {
        step(1, isLive: isLive)
    }

    /// A closed tab leaves the history; its neighbours that then repeat
    /// each other merge, so Back never "goes" to the tab already shown.
    public mutating func forget(_ id: String) {
        var kept: [String] = []
        var newIndex = -1
        for (i, entry) in entries.enumerated() {
            if entry != id, kept.last != entry { kept.append(entry) }
            if i == index { newIndex = kept.count - 1 }
        }
        entries = kept
        index = kept.isEmpty ? -1 : min(max(newIndex, 0), kept.count - 1)
    }

    private mutating func step(_ direction: Int, isLive: (String) -> Bool) -> String? {
        var i = index + direction
        while entries.indices.contains(i) {
            if entries[i] != entries[safe: index], isLive(entries[i]) {
                index = i
                return entries[i]
            }
            i += direction
        }
        return nil
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
