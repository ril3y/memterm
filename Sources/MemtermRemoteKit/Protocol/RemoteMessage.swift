import Foundation

// Remote-attach inner protocol (decision doc 2026-09-19): the end-to-end
// encrypted message a phone client and this host exchange, carried inside a
// RemoteEnvelope's payload. A Node relay and a future TypeScript web client
// speak the same JSON, so the "t" tag values and field names below are a
// cross-language contract, not an implementation detail — do not rename
// without updating relay/ and the web client in lockstep.
public enum RemoteMessage: Equatable {
    case list
    /// `appScroll`: the viewer understands `scrollMode` and may send
    /// `scroll` (a Mac that predates them ignores the field).
    case attach(paneId: String, includeHistory: Bool = false, styled: Bool = false, appScroll: Bool = false)
    case detach
    case input(Data)
    case resize(cols: Int, rows: Int)
    case newTab(workspaceId: String)
    case unlock(workspaceId: String, passphrase: String)
    case tree(RemoteTree)
    /// `historyStart`: the Mac's row number of the oldest history row the
    /// screen carries, so the viewer can ask for rows before it.
    case screen(cols: Int, rows: Int, bytes: Data, history: String? = nil, palette: [UInt32]? = nil,
                historyStart: Int? = nil)
    /// Viewer → Mac: plain history rows older than row `before`.
    case historyRequest(before: Int)
    /// Mac → viewer: rows `start..<before` as plain text (empty when there
    /// is nothing older; `start == before` then).
    case historyPage(before: Int, start: Int, text: String)
    /// Viewer → Mac: one piece of an image to paste into the attached pane
    /// (`RemoteImageAssembler` puts them back together).
    /// `paneId`: the pane it was sent to; the Mac drops chunks for any
    /// pane other than the one attached now.
    case imageChunk(paneId: String, id: String, index: Int, count: Int, bytes: Data)
    case output(Data)
    case treeChanged
    case refused(reason: String)
    case resized(cols: Int, rows: Int)
    /// Mac → viewer (only one that attached with `appScroll`): whether a
    /// swipe over the attached pane should go to the program in it, as the
    /// Mac's own wheel does (it tracks the mouse, or it is a full-screen
    /// program on the alternate screen). Sent on attach and on each change.
    case scrollMode(app: Bool)
    /// Viewer → Mac: wheel steps for the program in the attached pane,
    /// positive toward older output. The Mac encodes them with the pane's
    /// real modes at delivery, or drops them if the program no longer wants
    /// the wheel.
    case scroll(lines: Int)

    /// The most wheel steps one `scroll` message may carry.
    public static let maxScrollLines = 100

    /// The wire tag, for logs (never the payload).
    public var tag: String {
        switch self {
        case .list: return "list"
        case .attach: return "attach"
        case .detach: return "detach"
        case .input: return "input"
        case .resize: return "resize"
        case .newTab: return "newTab"
        case .unlock: return "unlock"
        case .tree: return "tree"
        case .screen: return "screen"
        case .output: return "output"
        case .treeChanged: return "tree-changed"
        case .refused: return "refused"
        case .resized: return "resized"
        case .scrollMode: return "scroll-mode"
        case .scroll: return "scroll"
        case .historyRequest: return "history-request"
        case .historyPage: return "history-page"
        case .imageChunk: return "image-chunk"
        }
    }

    // JSONEncoder/JSONDecoder's default Data strategy is base64, which is
    // exactly the wire contract ("b" fields are base64 strings) — so the
    // wire struct's `b: Data?` gets the encoding for free.
    private struct Wire: Codable {
        var t: String
        var paneId: String?
        var styled: Bool?
        var palette: [UInt32]?
        var includeHistory: Bool?
        var history: String?
        var historyStart: Int?
        var before: Int?
        var start: Int?
        var imageId: String?
        var index: Int?
        var count: Int?
        var b: Data?
        var cols: Int?
        var rows: Int?
        var workspaceId: String?
        var passphrase: String?
        var tree: RemoteTree?
        var reason: String?
        var appScroll: Bool?
        var app: Bool?
        var lines: Int?

        init(
            t: String,
            paneId: String? = nil,
            b: Data? = nil,
            cols: Int? = nil,
            rows: Int? = nil,
            workspaceId: String? = nil,
            passphrase: String? = nil,
            tree: RemoteTree? = nil,
            reason: String? = nil
        ) {
            self.t = t
            self.paneId = paneId
            self.b = b
            self.cols = cols
            self.rows = rows
            self.workspaceId = workspaceId
            self.passphrase = passphrase
            self.tree = tree
            self.reason = reason
        }
    }

    public func encode() -> Data {
        let wire: Wire
        switch self {
        case .list:
            wire = Wire(t: "list")
        case .attach(let paneId, let includeHistory, let styled, let appScroll):
            var attach = Wire(t: "attach", paneId: paneId)
            if includeHistory { attach.includeHistory = true }
            if styled { attach.styled = true }
            if appScroll { attach.appScroll = true }
            wire = attach
        case .detach:
            wire = Wire(t: "detach")
        case .input(let data):
            wire = Wire(t: "input", b: data)
        case .resize(let cols, let rows):
            wire = Wire(t: "resize", cols: cols, rows: rows)
        case .newTab(let workspaceId):
            wire = Wire(t: "newTab", workspaceId: workspaceId)
        case .unlock(let workspaceId, let passphrase):
            wire = Wire(t: "unlock", workspaceId: workspaceId, passphrase: passphrase)
        case .tree(let tree):
            wire = Wire(t: "tree", tree: tree)
        case .screen(let cols, let rows, let bytes, let history, let palette, let historyStart):
            var screen = Wire(t: "screen", b: bytes, cols: cols, rows: rows)
            screen.history = history
            screen.palette = palette
            screen.historyStart = historyStart
            wire = screen
        case .historyRequest(let before):
            var request = Wire(t: "history-request")
            request.before = before
            wire = request
        case .imageChunk(let paneId, let id, let index, let count, let bytes):
            var chunk = Wire(t: "image-chunk", paneId: paneId, b: bytes)
            chunk.imageId = id
            chunk.index = index
            chunk.count = count
            wire = chunk
        case .historyPage(let before, let start, let text):
            var page = Wire(t: "history-page")
            page.before = before
            page.start = start
            page.history = text
            wire = page
        case .output(let data):
            wire = Wire(t: "output", b: data)
        case .treeChanged:
            wire = Wire(t: "tree-changed")
        case .refused(let reason):
            wire = Wire(t: "refused", reason: reason)
        case .resized(let cols, let rows):
            wire = Wire(t: "resized", cols: cols, rows: rows)
        case .scrollMode(let app):
            var mode = Wire(t: "scroll-mode")
            mode.app = app
            wire = mode
        case .scroll(let lines):
            var scroll = Wire(t: "scroll")
            scroll.lines = lines
            wire = scroll
        }
        // sortedKeys: Darwin's JSONEncoder does not promise the same key
        // order across two encodes of one value, and an unstable encoding
        // makes every byte comparison of a message a coin flip — it surfaced
        // as an intermittent "same length, different bytes" failure in an
        // ordering test (2026-10-01), and as a QR that differed between
        // mintings before that. Key order is irrelevant to every parser on
        // the wire, so pinning it costs nothing and makes records, logs and
        // tests reproducible.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(wire)) ?? Data()
    }

    public static func decode(_ data: Data) -> RemoteMessage? {
        guard let wire = try? JSONDecoder().decode(Wire.self, from: data) else { return nil }
        switch wire.t {
        case "list":
            return .list
        case "attach":
            guard let paneId = wire.paneId else { return nil }
            return .attach(paneId: paneId, includeHistory: wire.includeHistory == true, styled: wire.styled == true,
                           appScroll: wire.appScroll == true)
        case "detach":
            return .detach
        case "input":
            guard let b = wire.b else { return nil }
            return .input(b)
        case "resize":
            guard let cols = wire.cols, let rows = wire.rows else { return nil }
            return .resize(cols: cols, rows: rows)
        case "newTab":
            guard let workspaceId = wire.workspaceId else { return nil }
            return .newTab(workspaceId: workspaceId)
        case "unlock":
            guard let workspaceId = wire.workspaceId, let passphrase = wire.passphrase else { return nil }
            return .unlock(workspaceId: workspaceId, passphrase: passphrase)
        case "tree":
            guard let tree = wire.tree else { return nil }
            return .tree(tree)
        case "screen":
            guard let cols = wire.cols, let rows = wire.rows, let b = wire.b,
                  (wire.historyStart ?? 0) >= 0 else { return nil }
            return .screen(cols: cols, rows: rows, bytes: b, history: wire.history, palette: wire.palette,
                           historyStart: wire.historyStart)
        case "history-request":
            guard let before = wire.before, before >= 0 else { return nil }
            return .historyRequest(before: before)
        case "image-chunk":
            guard let paneId = wire.paneId, let id = wire.imageId, let index = wire.index, let count = wire.count, let b = wire.b,
                  count > 0, count <= RemoteImageAssembler.maxChunks, (0..<count).contains(index) else { return nil }
            return .imageChunk(paneId: paneId, id: id, index: index, count: count, bytes: b)
        case "history-page":
            guard let before = wire.before, let start = wire.start, let text = wire.history,
                  start >= 0, start <= before else { return nil }
            return .historyPage(before: before, start: start, text: text)
        case "output":
            guard let b = wire.b else { return nil }
            return .output(b)
        case "tree-changed":
            return .treeChanged
        case "refused":
            guard let reason = wire.reason else { return nil }
            return .refused(reason: reason)
        case "resized":
            guard let cols = wire.cols, let rows = wire.rows else { return nil }
            return .resized(cols: cols, rows: rows)
        case "scroll-mode":
            guard let app = wire.app else { return nil }
            return .scrollMode(app: app)
        case "scroll":
            // A range check, not abs(): abs(Int.min) traps.
            guard let lines = wire.lines, lines != 0, (-maxScrollLines...maxScrollLines).contains(lines) else { return nil }
            return .scroll(lines: lines)
        default:
            return nil
        }
    }
}
