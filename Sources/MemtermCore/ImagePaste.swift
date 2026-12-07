import Foundation

/// Pasting images into agents (founder ask 2026-12-07). Claude Code and Codex
/// read an image from the clipboard of the machine they run on, which a
/// terminal cannot reach, but both attach an image whose file path is pasted
/// into their prompt. So memterm pastes a path: an image on the clipboard is
/// saved to a file first, and files copied in Finder paste their own paths.
/// Nothing is run; the path is typed as a paste and the user decides.
public enum ImagePaste {
    public enum Kind: Equatable {
        /// An ordinary text paste.
        case text
        /// Files copied in Finder: their escaped paths.
        case paths([String])
        /// An image with no text: save it, then paste its path.
        case image
    }

    public static func classify(hasText: Bool, fileURLs: [URL], hasImage: Bool) -> Kind {
        let files = fileURLs.filter(\.isFileURL)
        if !files.isEmpty { return .paths(files.map { escapePath($0.path) }) }
        if hasText { return .text }
        return hasImage ? .image : .text
    }

    /// Backslash-escapes every character a POSIX shell treats specially, as
    /// a Finder drag into a terminal does; both agents accept this form.
    public static func escapePath(_ path: String) -> String {
        let special = Set(#" '"()&$;*?[]!#~|<>{}`\"#)
        var out = ""
        for character in path {
            if special.contains(character) { out.append("\\") }
            out.append(character)
        }
        return out
    }

    /// A path safe to type into a terminal: no C0/C1 controls, DEL, line
    /// or paragraph separators, or bidirectional overrides (Codex review
    /// 2026-12-07: a Finder name may legally hold a line break).
    public static func isSafePath(_ path: String) -> Bool {
        !path.isEmpty && path.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return !(v < 0x20 || (0x7F...0x9F).contains(v) || v == 0x2028 || v == 0x2029
                     || (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v))
        }
    }

    /// The text for pasting these paths, or nil (refuse the whole paste)
    /// if any of them is unsafe.
    public static func pasteText(forPaths paths: [String]) -> String? {
        guard !paths.isEmpty, paths.allSatisfy(isSafePath) else { return nil }
        return paths.map(escapePath).joined(separator: " ")
    }

    private static let start = "\u{1b}[200~"
    private static let end = "\u{1b}[201~"

    /// The bytes for a paste: wrapped in bracketed-paste markers when the
    /// program asked for them, so an agent sees a paste rather than typing.
    /// An end marker inside the text is removed so it cannot end the paste early.
    public static func payload(_ text: String, bracketed: Bool) -> Data {
        guard bracketed else { return Data(text.utf8) }
        return Data((start + text.replacingOccurrences(of: end, with: "") + end).utf8)
    }

    /// A saved image's file name: no spaces, distinct within one second.
    public static func fileName(date: Date, counter: Int) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "paste-\(formatter.string(from: date))-\(counter).png"
    }

    /// The name a file gets in a host's store: its own name made shell- and
    /// path-safe, plus a tag so two pastes of one name never collide.
    public static func remoteFileName(forLocalPath path: String,
                                      tag: String = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased()) -> String {
        let name = (path as NSString).lastPathComponent
        let ext = String((name as NSString).pathExtension.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(8))
        let stemSource = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var stem = String(stemSource.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "_" }
            .prefix(64))
        if stem.isEmpty { stem = "file" }
        return stem + "-" + tag + (ext.isEmpty ? "" : "." + ext)
    }
}
