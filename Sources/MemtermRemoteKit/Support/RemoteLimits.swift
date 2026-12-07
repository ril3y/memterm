import Foundation

/// How much a viewer's first screen may carry. The Mac reads at most
/// `historyLines` rows above the live screen; the phone keeps at least that
/// many rows in its own emulator so a first screen is never trimmed on arrival.
///
/// The byte allowances are bounded by the relay, which closes any socket that
/// sends a frame over 1 MiB (relay/src/server.ts `maxPayload`). A styled
/// screen is base64'd into the message and base64'd again into the envelope
/// (about 1.8x, plus "/" escaping in both JSON layers); a plain history is a
/// JSON string where "/" costs two bytes. `RemoteHistoryLimitTests` encodes
/// both worst cases through the real message and envelope encoders.
public enum RemoteLimits {
    public static let historyLines = 10_000
    /// The whole styled first screen: history, live rows, rendition, cursor.
    public static let styledFrameBytes = 448 * 1024
    public static let plainHistoryBytes = 256 * 1024
    /// A plain screen (sent beside a plain history of up to
    /// `plainHistoryBytes`), enforced by `RemoteScreenBudget.boundPlainRows`.
    public static let plainScreenBytes = 128 * 1024
}

/// Builds a styled first screen inside `RemoteLimits.styledFrameBytes`: the
/// live screen is budgeted first, then whole history rows are added from the
/// newest back until the allowance is spent, so a long history costs its
/// oldest rows, never the screen's colors or the newest history.
public enum RemoteScreenBudget {
    /// - Parameters:
    ///   - head: mode/clear sequences that start the screen.
    ///   - historyNewestFirst: complete history rows, each with its own line ending.
    ///   - body: the live rows, rendition and cursor.
    /// - Returns: the screen, or nil when the live screen alone does not fit
    ///   (the caller then sends a plain screen).
    public static func assemble(head: String, historyNewestFirst: [String], body: String,
                                limit: Int = RemoteLimits.styledFrameBytes) -> String? {
        var size = head.utf8.count + body.utf8.count
        guard size <= limit else { return nil }
        var kept: [String] = []
        for row in historyNewestFirst {
            size += row.utf8.count
            guard size <= limit else { break }
            kept.append(row)
        }
        return head + kept.reversed().joined() + body
    }

    /// How many of `historyNewestFirst` `assemble` keeps.
    public static func keptCount(head: String, historyNewestFirst: [String], body: String,
                                 limit: Int = RemoteLimits.styledFrameBytes) -> Int {
        var size = head.utf8.count + body.utf8.count
        guard size <= limit else { return 0 }
        var kept = 0
        for row in historyNewestFirst {
            size += row.utf8.count
            guard size <= limit else { break }
            kept += 1
        }
        return kept
    }

    /// Keeps a plain screen inside `limit` bytes. Each row is its separator
    /// plus its text; when the whole screen is too large, row texts are
    /// blanked from the top down (separators stay, and a soft-wrapped
    /// successor gets the line break the blanked text used to provide), so
    /// every kept row stays on its own grid row, the cursor position stays
    /// right, and the rows nearest the cursor survive.
    public static func boundPlainRows(_ rows: [(separator: String, text: String)],
                                      limit: Int = RemoteLimits.plainScreenBytes) -> String {
        var rows = rows
        var size = rows.reduce(0) { $0 + $1.separator.utf8.count + $1.text.utf8.count }
        var index = 0
        while size > limit && index < rows.count {
            size -= rows[index].text.utf8.count
            rows[index].text = ""
            // A soft-wrapped successor (no separator) relied on this row's
            // text to advance it a row; it now needs its own line break.
            if index + 1 < rows.count && rows[index + 1].separator.isEmpty {
                rows[index + 1].separator = "\r\n"
                size += 2
            }
            index += 1
        }
        return rows.map { $0.separator + $0.text }.joined()
    }
}

/// One page of older history for a viewer that scrolled to the top of what
/// it has: the newest rows before `before` that fit `limit` bytes (each row
/// costs its text plus a line break), starting at the beginning of a line
/// wherever the budget allows.
public enum RemoteHistoryPage {
    /// - Parameters:
    ///   - before: the oldest row the viewer already has; the page ends just above it.
    ///   - floor: the oldest row the Mac still holds.
    ///   - row: a Mac row by number (nil once rows run out).
    /// - Returns: `start`, the first row in the page (`== before` when there
    ///   is nothing older), and the rows oldest first.
    public static func take(before: Int, floor: Int, limit: Int = RemoteLimits.plainHistoryBytes,
                            row: (Int) -> (text: String, isWrapped: Bool)?)
        -> (start: Int, rows: [(text: String, isWrapped: Bool)]) {
        var taken: [(text: String, isWrapped: Bool)] = []
        var size = 0
        var index = before - 1
        var budgetSpent = false
        while index >= floor, let next = row(index) {
            size += next.text.utf8.count + 1
            guard size <= limit else { budgetSpent = true; break }
            taken.append(next)
            index -= 1
        }
        var kept = taken
        if budgetSpent {
            // The oldest row continues a line the budget cut off: start at
            // the next line instead, unless that would leave nothing.
            while let oldest = kept.last, oldest.isWrapped { kept.removeLast() }
            if kept.isEmpty { kept = taken }
        }
        return (before - kept.count, kept.reversed())
    }
}
