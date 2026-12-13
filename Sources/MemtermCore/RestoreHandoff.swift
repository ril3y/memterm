import Foundation

/// Restore All's hand-off to a pane's own zsh (founder decision 2026-12-08;
/// Codex review 2026-12-13). memterm writes one record into the shell's
/// private pipe; the shell checks its line and folder, reports `armed`,
/// memterm answers with one marker byte, and the shell reports `ran` or
/// `skipped`. Every report carries the hand-off's id, so a report nobody
/// asked for, or one for an older hand-off, changes nothing.
public struct RestoreHandoff: Equatable, Sendable {
    public let id: String
    /// The resume offer this hand-off is for: cleared only if still armed.
    public let command: String
    /// The pane's human input count at hand-off: the marker is sent only if
    /// nothing was typed since.
    public let inputCount: Int

    public init(id: String = UUID().uuidString, command: String, inputCount: Int) {
        self.id = id
        self.command = command
        self.inputCount = inputCount
    }

    /// The marker byte (Ctrl-]) answering `armed`.
    public static let marker = "\u{1d}"

    /// What the shell said, from `OSC 7502 ; restore=<state>;id=<id>`.
    public enum Report: Equatable, Sendable {
        case widgetReady
        case armed(id: String)
        case ran(id: String)
        case skipped(id: String)
    }

    public static func parse(_ payload: String) -> Report? {
        if payload == "restore-widget=1" { return .widgetReady }
        let parts = payload.split(separator: ";", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[1].hasPrefix("id="), parts[0].hasPrefix("restore=") else { return nil }
        let id = String(parts[1].dropFirst(3))
        guard isValidId(id) else { return nil }
        switch parts[0] {
        case "restore=armed": return .armed(id: id)
        case "restore=ran": return .ran(id: id)
        case "restore=skipped": return .skipped(id: id)
        default: return nil
        }
    }

    static func isValidId(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    /// What a report asks the pane to do.
    public struct Effect: Equatable, Sendable {
        public var sendMarker = false
        /// Clear the pane's resume offer if it is still exactly this one.
        public var clearOffer: String?
        /// The hand-off is over (ran or skipped).
        public var finished = false
        public init(sendMarker: Bool = false, clearOffer: String? = nil, finished: Bool = false) {
            self.sendMarker = sendMarker
            self.clearOffer = clearOffer
            self.finished = finished
        }
    }

    /// The effect of `report` for a pane whose current hand-off is
    /// `pending` (nil when none) and whose input count is `inputCount` now.
    /// Reports for no hand-off or another one do nothing.
    public static func effect(of report: Report, pending: RestoreHandoff?, inputCount: Int) -> Effect {
        guard let pending else { return Effect() }
        switch report {
        case .widgetReady:
            return Effect()
        case .armed(let id):
            guard id == pending.id else { return Effect() }
            return Effect(sendMarker: inputCount == pending.inputCount)
        case .ran(let id):
            guard id == pending.id else { return Effect() }
            return Effect(clearOffer: pending.command, finished: true)
        case .skipped(let id):
            guard id == pending.id else { return Effect() }
            return Effect(finished: true)
        }
    }

    /// Writes this hand-off into the shell's pipe at `path`: one record,
    /// `<id>\n<folder>\n<command>\n`, in a single write the shell reads
    /// whole. False when nothing was delivered (no shell reading, not a FIFO
    /// of this user, the reader went away, too long). A reader that goes
    /// away mid-write is EPIPE here, never a SIGPIPE that would end memterm.
    public func send(toPipe path: String, folder: String) -> Bool {
        guard !folder.contains("\n"), !command.contains("\n"), Self.isValidId(id) else { return false }
        let bytes = Array("\(id)\n\(folder)\n\(command)\n".utf8)
        guard bytes.count < 512 else { return false }  // PIPE_BUF: one atomic write
        let fd = open(path, O_WRONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return Self.write(bytes, toFifo: fd)
    }

    /// The write itself, on an open descriptor (separate so a test can take
    /// the reader away between open and write).
    public static func write(_ bytes: [UInt8], toFifo fd: Int32) -> Bool {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFIFO, info.st_uid == getuid(),
              fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else { return false }
        let written = bytes.withUnsafeBytes { Foundation.write(fd, $0.baseAddress, $0.count) }
        return written == bytes.count
    }
}

/// A pane's resume offer together with Restore All's hand-off for it (Codex
/// review 2026-12-13). Any assignment of the offer, even the same text (an
/// extension staging `claude --continue` again), ends the hand-off: the old
/// hand-off's reports then send no marker and clear nothing.
public struct RestoreOfferSlot: Equatable, Sendable {
    public var offer: String? {
        didSet { handoff = nil }
    }
    public var handoff: RestoreHandoff?

    public init(offer: String? = nil) { self.offer = offer }

    /// Applies a shell report; returns true when the marker byte is to be sent.
    public mutating func receive(_ report: RestoreHandoff.Report, inputCount: Int) -> Bool {
        let effect = RestoreHandoff.effect(of: report, pending: handoff, inputCount: inputCount)
        if let ran = effect.clearOffer, offer == ran { offer = nil }
        if effect.finished { handoff = nil }
        return effect.sendMarker
    }
}
