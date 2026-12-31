import SwiftUI
import SwiftTerm
import MemtermRemoteApp
import MemtermRemoteKit

/// Cursor-addressed applications paint into a copy of the Mac grid. Its rows
/// become selectable, wrapping text on the phone. The emulator has no PTY.
///
/// Rows that scroll out of the phone's emulator are kept as frozen text above
/// the live rows, so the readable history is never shorter than what arrived.
/// Following new output is a mode the person controls: dragging up leaves it,
/// returning to the bottom (or sending input) resumes it. A repaint never
/// re-enters it on its own, even when a redraw briefly shortens the text.
/// TEMPORARY device diagnostics (2026-12-05): appended to Documents/mtdbg.log.
func mtdbg(_ line: String) {
    guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
    let url = dir.appendingPathComponent("mtdbg.log")
    let data = Data((String(format: "%.3f ", Date().timeIntervalSince1970) + line + "\n").utf8)
    if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile(); handle.write(data); try? handle.close()
    } else {
        try? data.write(to: url)
    }
}

struct TerminalViewHost: UIViewRepresentable {
    let session: HostSession
    let paneId: String
    /// Bumped by the screen when the person sends input: show the latest output.
    var followRequest = 0
    /// Told when newer output is waiting below a person who is reading.
    var onWaitingOutput: (Bool) -> Void = { _ in }
    /// False while typed input is still being sent (see TerminalInputQueue).
    var canScrollApp: () -> Bool = { true }

    /// Reports size changes (the keyboard opening or closing) so a reader that
    /// is following can keep the newest line in view. TextKit 1 with
    /// contiguous layout, so `contentSize` is measured, not estimated, and
    /// "the bottom" is a real place to scroll to.
    final class ReaderTextView: UITextView {
        var onResize: (() -> Void)?
        private let storage: NSTextStorage
        private var lastSize = CGSize.zero

        init() {
            storage = NSTextStorage()
            let layout = NSLayoutManager()
            storage.addLayoutManager(layout)
            let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
            layout.addTextContainer(container)
            super.init(frame: .zero, textContainer: container)
            // UITextView re-enables it during init.
            layoutManager.allowsNonContiguousLayout = false
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.size != lastSize else { return }
            lastSize = bounds.size
            onResize?()
        }
    }

    final class Reader: NSObject, TerminalDelegate, UITextViewDelegate, UIGestureRecognizerDelegate {
        var terminal: Terminal?
        var history = ""
        weak var view: UITextView?
        weak var placeholder: UILabel?
        var paint: DispatchWorkItem?
        /// Rows of scrollback the phone's emulator holds; at least what the
        /// Mac sends on attach, so a first screen is never trimmed on arrival.
        let scrollback: Int
        /// Off while the person reads above the newest output.
        private(set) var following = true
        /// Where that person left the view; restored after every repaint.
        private var readingOffset: CGFloat?
        /// Length of the text kept above the emulator's rows: the Mac's plain
        /// history plus every row that has scrolled out of the emulator.
        private var frozen = 0
        /// Leading emulator rows that continue a frozen line: never repainted.
        private var skipTop = 0
        private var lastTotal = 0
        /// The emulator's count of rows its ring has pushed out. Overflow
        /// raises it by exactly the rows dropped; an erase of the scrollback
        /// (ED 3) resets it to zero.
        private var lastTrimmed = 0
        /// The normal screen's frozen text, set aside while an alternate
        /// screen (vim, a full-screen TUI) is shown, as the Mac shows it.
        private var savedFrozen: NSAttributedString?
        private var inAlternate = false
        private var savedSkipTop = 0
        /// Spots CSI ... J with first parameter 3 across chunk boundaries.
        private var eraseScanner = EraseScrollbackScanner()
        /// A CSI 3 J on the normal screen since the last paint.
        private var scrollbackErased = false
        /// The frozen text is trimmed, oldest first, past this many UTF-16
        /// units, whether or not the person is reading it.
        let frozenLimit: Int
        /// True while the reader itself moves the view, so the scroll
        /// delegate never mistakes it for the person.
        private var adjusting = false
        /// Where the reader last put the view. If the view is anywhere else
        /// at the next paint, the person moved it (UIKit also shifts the
        /// offset while text changes, so that is captured before editing).
        private var lastSetOffset: CGFloat?
        var followRequest = 0
        /// Newer output arrived while the person was reading; it is shown when
        /// they return to the latest (the view holds still until then).
        private(set) var waitingOutput = false {
            didSet { if waitingOutput != oldValue { onWaitingOutput?(waitingOutput) } }
        }
        var onWaitingOutput: ((Bool) -> Void)?
        /// A finger is on the glass, or a swipe is still coasting.
        private var touching = false
        /// The Mac's row number of the oldest row shown (nil: nothing older
        /// to ask for), and whether a page is on its way.
        private(set) var historyStart: Int?
        private var requestingHistory = false
        /// Asks the Mac for the rows before the given row.
        var onRequestHistory: ((Int) -> Void)?

        init(scrollback: Int = RemoteLimits.historyLines, frozenLimit: Int = 2_000_000) {
            self.scrollback = scrollback
            self.frozenLimit = frozenLimit
        }

        func attach(to view: UITextView) {
            self.view = view
            view.delegate = self
            (view as? ReaderTextView)?.onResize = { [weak self] in self?.keepPlace() }
            let pan = UIPanGestureRecognizer(target: self, action: #selector(appPan(_:)))
            pan.delegate = self
            view.addGestureRecognizer(pan)
        }

        // MARK: Scrolling a full-screen app

        /// Wheel steps for the program in the pane (positive: older output).
        var onAppScroll: ((Int) -> Void)?
        /// The Mac says the program wants the wheel (it knows the program's
        /// real mouse modes; the phone's emulator, built from a snapshot,
        /// does not).
        var appScrollActive: () -> Bool = { false }
        /// This drag belongs to the program: decided when it begins and kept
        /// to its end, so one drag never both scrolls the phone and the app.
        private var dragOwnedByApp = false
        private var panRemainder: CGFloat = 0
        /// The attachment and scroll mode this drag began under; anything
        /// else by its next movement ends it (a reattach, or the Mac
        /// switching the program's wheel off and on again).
        var dragToken: () -> AnyHashable = { 0 }
        private var dragBeganUnder: AnyHashable?

        /// Whether a drag that starts now goes to the program: the Mac says
        /// so, and it is mostly vertical.
        static func dragGoesToApp(appScrollActive: Bool, velocity: CGPoint) -> Bool {
            appScrollActive && abs(velocity.y) > abs(velocity.x)
        }

        /// Whole wheel steps in `travel` points, keeping the remainder.
        static func steps(travel: CGFloat, lineHeight: CGFloat) -> (steps: Int, remainder: CGFloat) {
            let height = max(lineHeight, 8)
            let steps = Int(travel / height)
            return (steps, travel - CGFloat(steps) * height)
        }

        @objc private func appPan(_ pan: UIPanGestureRecognizer) {
            guard let view else { return }
            switch pan.state {
            case .began:
                panRemainder = 0
                pan.setTranslation(.zero, in: view)
                dragOwnedByApp = Self.dragGoesToApp(appScrollActive: appScrollActive(),
                                                    velocity: pan.velocity(in: view))
                // The phone's own scrolling sits this drag out.
                dragBeganUnder = dragOwnedByApp ? dragToken() : nil
                if dragOwnedByApp { view.panGestureRecognizer.isEnabled = false }
            case .changed:
                guard dragOwnedByApp else { return }
                // The Mac may have said the program stopped wanting the wheel.
                guard appScrollActive(), dragToken() == dragBeganUnder else { endAppDrag(); return }
                let (steps, remainder) = Self.steps(travel: panRemainder + pan.translation(in: view).y,
                                                    lineHeight: (view.font ?? baseFont).lineHeight)
                pan.setTranslation(.zero, in: view)
                panRemainder = remainder
                // A finger moving down shows what came before: positive.
                if steps != 0 { onAppScroll?(steps) }
            default:
                endAppDrag()
            }
        }

        private func endAppDrag() {
            if dragOwnedByApp { view?.panGestureRecognizer.isEnabled = true }
            dragOwnedByApp = false
            dragBeganUnder = nil
            panRemainder = 0
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        private var palette = [UIColor](repeating: .label, count: 256)
        /// ANSI 0–15 for a light background.
        static let lightBasic: [UIColor] = [
            0x000000, 0xB3261E, 0x1E7A1E, 0x7A5C00, 0x1F4FC2, 0x9B2C9B, 0x0B6E78, 0x4A4A4A,
            0x6E6E6E, 0xD0342C, 0x2A8F2A, 0x8F6B00, 0x2F62E0, 0xB03AB0, 0x0E7F8A, 0x1C1C1C,
        ].map { UIColor(red: CGFloat(($0 >> 16) & 255) / 255, green: CGFloat(($0 >> 8) & 255) / 255,
                        blue: CGFloat($0 & 255) / 255, alpha: 1) }
        private var readingPalette = false
        private var rows: [(line: BufferLine, generation: UInt64, wrapped: Bool, end: Int)] = []
        private var reset = true
        private var attributes: [Attribute: [NSAttributedString.Key: Any]] = [:]

        func send(source: Terminal, data: ArraySlice<UInt8>) {
            // Read the emulator's own generated 256-color table once, before
            // feeding remote bytes. No terminal reply is forwarded to the Mac.
            guard readingPalette else { return }
            let reply = String(decoding: data, as: UTF8.self)
            let fields = reply.split(separator: ";")
            guard fields.count == 3, let index = Int(fields[1]), palette.indices.contains(index),
                  let color = SwiftTerm.Color.parse(String(fields[2].prefix(while: { $0.isHexDigit || "rgb:/".contains($0) }))) else { return }
            let dark = UIColor(red: CGFloat(color.red) / 65535, green: CGFloat(color.green) / 65535,
                               blue: CGFloat(color.blue) / 65535, alpha: 1)
            // The 16 basic colors come from the Mac's (dark) theme; on a light
            // background use darker versions so white, yellow and cyan text
            // stay readable. Other colors are left as the program chose them.
            if index < Self.lightBasic.count {
                let light = Self.lightBasic[index]
                palette[index] = UIColor { $0.userInterfaceStyle == .light ? light : dark }
            } else {
                palette[index] = dark
            }
        }
        func isProcessTrusted(source: Terminal) -> Bool { false }

        func replace(cols: Int, rows: Int, bytes: Data, history: String?, baseColors: [UInt32]? = nil,
                     historyStart: Int? = nil) {
            self.historyStart = historyStart
            requestingHistory = false
            mtdbg("MTDBG replace cols=\(cols) rows=\(rows) bytes=\(bytes.count) history=\(history?.count ?? -1) following=\(following)")
            let options = TerminalOptions(cols: min(1000, max(2, cols)),
                                          rows: min(400, max(2, rows)), scrollback: scrollback)
            terminal = Terminal(delegate: self, options: options)
            if let baseColors, baseColors.count == 16 {
                terminal?.installPalette(colors: baseColors.map {
                    SwiftTerm.Color(red8: UInt16(($0 >> 16) & 255), green8: UInt16(($0 >> 8) & 255), blue8: UInt16($0 & 255))
                })
            }
            readingPalette = true
            for index in palette.indices { terminal?.feed(text: "\u{1b}]4;\(index);?\u{7}") }
            readingPalette = false
            self.rows.removeAll()
            attributes.removeAll()
            reset = true
            let prior = NSMutableAttributedString(string: history ?? "")
            Self.compactDividers(in: prior)
            self.history = prior.string
            frozen = self.history.utf16.count
            skipTop = 0
            lastTotal = 0
            lastTrimmed = 0
            savedFrozen = nil
            savedSkipTop = 0
            inAlternate = false
            eraseScanner = EraseScrollbackScanner()
            scrollbackErased = false
            append(bytes)
        }

        func append(_ bytes: Data) {
            guard let terminal else { return }
            // Find each "erase scrollback" (ED with first parameter 3, in any
            // spelling: CSI 3 J, CSI 03 J, CSI 3;1 J) as it is parsed, even
            // when split across chunks: feed up to its final byte, then note
            // it if it erased the normal screen's scrollback (in the
            // alternate screen it erases nothing the phone keeps).
            let array = Array(bytes)
            var start = 0
            for (i, byte) in array.enumerated() {
                guard eraseScanner.step(byte) else { continue }
                mtdbg("MTDBG ED3 alt=\(terminal.isCurrentBufferAlternate) chunk=\(array.count)")
                terminal.feed(byteArray: Array(array[start...i]))
                start = i + 1
                if !terminal.isCurrentBufferAlternate {
                    scrollbackErased = true
                    historyStart = nil // the Mac's older rows went with it
                }
            }
            if start < array.count { terminal.feed(byteArray: Array(array[start...])) }
            guard paint == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                self?.paint = nil
                self?.render()
            }
            paint = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
        }

        private func ink(_ color: Attribute.Color, foreground: Bool, bold: Bool) -> UIColor {
            switch color {
            case .defaultColor: return foreground ? .label : .systemBackground
            case .defaultInvertedColor: return foreground ? .systemBackground : .label
            case .ansi256(let code): return palette[Int(code) + (foreground && bold && code < 7 ? 8 : 0)]
            case let .trueColor(r, g, b):
                return UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
            }
        }

        private func style(_ cell: Attribute, font: UIFont) -> [NSAttributedString.Key: Any] {
            if let cached = attributes[cell] { return cached }
            let bold = cell.style.contains(.bold)
            var fg = ink(cell.fg, foreground: true, bold: bold)
            var bg = ink(cell.bg, foreground: false, bold: false)
            if cell.style.contains(.inverse) { swap(&fg, &bg) }
            if cell.style.contains(.dim) { fg = fg.withAlphaComponent(0.65) }
            var traits = font.fontDescriptor.symbolicTraits
            if bold { traits.insert(.traitBold) }
            if cell.style.contains(.italic) { traits.insert(.traitItalic) }
            let styledFont = font.fontDescriptor.withSymbolicTraits(traits).map { UIFont(descriptor: $0, size: font.pointSize) } ?? font
            var result: [NSAttributedString.Key: Any] = [.font: styledFont, .foregroundColor: cell.style.contains(.invisible) ? bg : fg]
            if cell.bg != .defaultColor || cell.style.contains(.inverse) { result[.backgroundColor] = bg }
            if cell.style.contains(.underline) { result[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if cell.style.contains(.crossedOut) { result[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if attributes.count < 1024 { attributes[cell] = result }
            return result
        }

        private lazy var baseFont = view?.font ?? UIFont.preferredFont(forTextStyle: .body)

        // A full-width TUI rule can occupy six visual lines in the phone's
        // wrapping text view. Work only on complete separator lines so code,
        // table corners, and inline runs in a command stay literal.
        private static let divider = try! NSRegularExpression(
            pattern: #"(?m)^ *[─━]+(?: +[^─━\r\n]+? +[─━]+)? *$"#)
        private static let longStroke = try! NSRegularExpression(pattern: #"[─━]{24,}"#)

        private static func compactDividers(in text: NSMutableAttributedString) {
            let string = text.string
            guard string.contains("─") || string.contains("━") else { return }
            let range = NSRange(location: 0, length: text.length)
            for rule in divider.matches(in: string, range: range).reversed() {
                for stroke in longStroke.matches(in: string, range: rule.range).reversed() {
                    // Removing only surplus cells preserves the label's colors.
                    text.deleteCharacters(in: NSRange(location: stroke.range.location + 6,
                                                      length: stroke.range.length - 6))
                }
            }
        }

        /// Brings the cached rows and frozen text in line with what the
        /// emulator did since the last paint:
        /// - ring overflow: the rows it pushed out become frozen text;
        /// - an erase of the scrollback (ED 3): everything above the screen
        ///   goes, frozen text included, as it does on the Mac;
        /// - a switch to the alternate screen sets the normal screen's frozen
        ///   text aside; switching back restores it.
        private func reconcile(_ terminal: Terminal, view: UITextView, total: Int) {
            let trimmed = terminal.buffer.totalLinesTrimmed
            let erased = scrollbackErased
            scrollbackErased = false
            defer { lastTrimmed = trimmed; lastTotal = total }
            let alternate = terminal.isCurrentBufferAlternate
            if alternate != inAlternate {
                inAlternate = alternate
                if alternate {
                    // An erase just before the switch already cleared it.
                    savedFrozen = erased ? NSAttributedString()
                        : view.textStorage.attributedSubstring(from: NSRange(location: 0, length: frozen))
                    savedSkipTop = erased ? 0 : skipTop
                    rows.removeAll()
                    skipTop = 0
                    replaceText(in: NSRange(location: 0, length: view.textStorage.length), with: NSAttributedString(), view: view)
                    frozen = 0
                } else {
                    let restored = erased ? NSAttributedString() : (savedFrozen ?? NSAttributedString())
                    savedFrozen = nil
                    replaceText(in: NSRange(location: 0, length: view.textStorage.length), with: restored, view: view)
                    frozen = restored.length
                    // The normal screen's leading rows may continue a frozen
                    // line; they stay skipped, as before the visit.
                    skipTop = erased ? 0 : savedSkipTop
                    rows = (0..<skipTop).compactMap { row in
                        terminal.bufferLine(atRow: row).map { ($0, $0.generation, $0.isWrapped, frozen) }
                    }
                    skipTop = rows.count
                }
                return
            }
            if erased || trimmed < lastTrimmed || total < lastTotal {
                historyStart = nil
                rows.removeAll()
                skipTop = 0
                replaceText(in: NSRange(location: 0, length: view.textStorage.length), with: NSAttributedString(), view: view)
                frozen = 0
                return
            }
            let dropped = trimmed - lastTrimmed
            guard dropped > 0, !rows.isEmpty else { return }
            guard dropped < rows.count else {
                // The whole ring turned over between paints: keep all that
                // was shown; rows that came and went unseen are lost.
                frozen = max(frozen, rows[rows.count - 1].end)
                rows.removeAll()
                skipTop = 0
                return
            }
            // Freeze whole logical lines: a line wrapped across the emulator's
            // top is kept entire, and its remaining rows are skipped.
            var end = dropped - 1
            while end + 1 < rows.count && rows[end + 1].wrapped { end += 1 }
            frozen = max(frozen, rows[end].end)
            rows.removeFirst(dropped)
            skipTop = max(0, skipTop - dropped, end + 1 - dropped)
        }

        private func replaceText(in range: NSRange, with text: NSAttributedString, view: UITextView) {
            adjusting = true
            view.textStorage.replaceCharacters(in: range, with: text)
            adjusting = false
        }

        private func setOffset(_ y: CGFloat, on view: UIScrollView) {
            guard abs(view.contentOffset.y - y) > 0.25 else { lastSetOffset = view.contentOffset.y; return }
            mtdbg("MTDBG setOffset from \(view.contentOffset.y) to \(y) following=\(following) reading=\(String(describing: readingOffset)) size=\(view.contentSize.height) h=\(view.bounds.height) drag=\(view.isDragging)")
            adjusting = true
            view.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            adjusting = false
            lastSetOffset = view.contentOffset.y
        }

        func render() {
            guard let view, let terminal else { return }
            // While the person reads (or touches the view) nothing under them
            // changes: a TUI such as Claude Code rewrites its whole screen in
            // place, so no scroll offset could keep their place. The emulator
            // keeps absorbing output; it is shown when they return.
            if !reset && (!following || touching) {
                waitingOutput = true
                return
            }
            waitingOutput = false
            var total = 0
            while terminal.bufferLine(atRow: total) != nil { total += 1 }
            mtdbg("MTDBG paint total=\(total) trimmed=\(terminal.buffer.totalLinesTrimmed) alt=\(terminal.isCurrentBufferAlternate) frozen=\(frozen) len=\(view.textStorage.length)")
            if reset {
                // An erase before the first paint takes the Mac's plain
                // history with it, exactly as it would after.
                // (The flag is only set for an erase parsed on the normal
                // screen, whichever screen is current now.)
                if scrollbackErased {
                    history = ""
                    frozen = 0
                }
                scrollbackErased = false
                if terminal.isCurrentBufferAlternate {
                    // First paint lands on an alternate screen: the normal
                    // history waits aside until the program leaves it.
                    savedFrozen = NSAttributedString(string: history, attributes: [.font: baseFont, .foregroundColor: UIColor.label])
                    savedSkipTop = 0
                    history = ""
                    frozen = 0
                }
                lastTotal = total
                lastTrimmed = terminal.buffer.totalLinesTrimmed
                inAlternate = terminal.isCurrentBufferAlternate
            } else {
                reconcile(terminal, view: view, total: total)
            }
            var count = total
            var firstChanged = 0
            while firstChanged < min(count, rows.count), let line = terminal.bufferLine(atRow: firstChanged),
                  rows[firstChanged].line === line, rows[firstChanged].generation == line.generation,
                  rows[firstChanged].wrapped == line.isWrapped {
                firstChanged += 1
            }
            while count > skipTop, terminal.bufferLine(atRow: count - 1)?.getTrimmedLength() == 0 { count -= 1 }
            count = max(count, skipTop)
            firstChanged = min(firstChanged, count)
            guard reset || firstChanged < count || rows.count != count else { return }
            // Each cached end belongs to a whole logical line. If one of
            // its wrapped rows changed or disappeared, rebuild from its start.
            while firstChanged > skipTop &&
                    ((firstChanged < rows.count && rows[firstChanged].wrapped) ||
                     terminal.bufferLine(atRow: firstChanged)?.isWrapped == true) {
                firstChanged -= 1
            }
            firstChanged = max(firstChanged, skipTop)
            var offset = view.contentOffset
            if !following, lastSetOffset.map({ abs($0 - offset.y) > 0.5 }) ?? true {
                // The person moved the view since our last paint: that is
                // where they are reading now.
                readingOffset = offset.y
            }
            var selection = view.selectedRange
            let base: [NSAttributedString.Key: Any] = [.font: baseFont, .foregroundColor: UIColor.label]
            let prefix = reset ? 0 : (firstChanged > 0 ? rows[firstChanged - 1].end : frozen)
            let suffix = NSMutableAttributedString(string: reset ? history : "", attributes: base)
            rows.removeSubrange(firstChanged..<rows.count)
            var index = firstChanged
            while index < count {
                let start = index
                let logical = NSMutableAttributedString(string: "")
                repeat {
                    guard let line = terminal.bufferLine(atRow: index) else { break }
                    line.forEachTextRun(in: terminal, trimRight: true) { text, attr in
                        logical.append(NSAttributedString(string: text, attributes: self.style(attr, font: self.baseFont)))
                    }
                    index += 1
                } while index < count && terminal.bufferLine(atRow: index)?.isWrapped == true
                guard index > start else { break }
                Self.compactDividers(in: logical)
                if start > 0 || frozen > 0 {
                    suffix.append(NSAttributedString(string: "\n", attributes: base))
                }
                suffix.append(logical)
                for row in start..<index {
                    if let line = terminal.bufferLine(atRow: row) {
                        rows.append((line, line.generation, line.isWrapped, prefix + suffix.length))
                    }
                }
            }
            reset = false
            Self.linkify(suffix)
            replaceText(in: NSRange(location: prefix, length: view.textStorage.length - prefix), with: suffix, view: view)
            if let cut = trimFrozen() {
                // The text above everyone's place got shorter by `cut.height`.
                offset.y = max(0, offset.y - cut.height)
                readingOffset = readingOffset.map { max(0, $0 - cut.height) }
                if selection.location >= cut.length {
                    selection.location -= cut.length
                } else {
                    selection = NSRange(location: 0, length: 0)
                }
                view.selectedRange = selection
            }
            placeholder?.text = "This pane has no visible text yet."
            placeholder?.isHidden = view.textStorage.length > 0
            if NSMaxRange(selection) <= min(prefix, view.textStorage.length) { view.selectedRange = selection }
            Self.measure(view)
            if touching {
                // Never fight a finger on the glass.
                setOffset(min(offset.y, Self.bottom(of: view)), on: view)
            } else if following && selection.length == 0 {
                setOffset(Self.bottom(of: view), on: view)
            } else {
                setOffset(min(readingOffset ?? offset.y, Self.bottom(of: view)), on: view)
            }
        }

        /// Drops the oldest frozen text once it passes `frozenLimit`, keeping
        /// the newest four fifths, cut at a line boundary when there is one.
        /// Returns how much text went and the height it took up, so the
        /// caller can keep the person's place.
        private func trimFrozen() -> (length: Int, height: CGFloat)? {
            guard let view, frozen > frozenLimit else { return nil }
            let keep = frozenLimit * 4 / 5
            let text = view.textStorage.string as NSString
            let from = frozen - keep
            let newline = text.range(of: "\n", options: [], range: NSRange(location: from, length: keep))
            let cut = newline.location == NSNotFound ? from : newline.location + 1
            Self.measure(view)
            let before = Self.top(ofCharacter: cut, in: view)
            replaceText(in: NSRange(location: 0, length: cut), with: NSAttributedString(), view: view)
            frozen -= cut
            for i in rows.indices { rows[i].end -= cut }
            Self.measure(view)
            return (cut, max(0, before - Self.top(ofCharacter: 0, in: view)))
        }

        private static func top(ofCharacter index: Int, in view: UITextView) -> CGFloat {
            guard view.textLayoutManager == nil, view.textStorage.length > 0 else { return 0 }
            let glyph = view.layoutManager.glyphIndexForCharacter(at: min(index, view.textStorage.length - 1))
            return view.layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
        }

        /// UITextView turns non-contiguous layout back on and updates
        /// contentSize lazily, so its height can be an estimate well short of
        /// the text. Lay out all of it first: "the bottom" must be real.
        static func measure(_ view: UITextView) {
            // Only on a TextKit 1 view (ReaderTextView): asking a TextKit 2
            // view for its layoutManager would switch it over mid-flight.
            if view.textLayoutManager == nil {
                view.layoutManager.allowsNonContiguousLayout = false
                view.layoutManager.ensureLayout(for: view.textContainer)
            }
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }

        private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

        /// Marks web addresses so a tap opens them (the text view's own
        /// detection does not rerun when its storage is edited in place).
        static func linkify(_ text: NSMutableAttributedString) {
            guard let linkDetector, text.length > 0 else { return }
            linkDetector.enumerateMatches(in: text.string, range: NSRange(location: 0, length: text.length)) { match, _, _ in
                guard let match, let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
                text.addAttribute(.link, value: url, range: match.range)
            }
        }

        static func bottom(of view: UIScrollView) -> CGFloat {
            max(-view.adjustedContentInset.top,
                view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
        }

        /// Scrolls to the newest output and follows it again.
        func followLatest() {
            mtdbg("MTDBG followLatest")
            following = true
            readingOffset = nil
            render()
            keepPlace()
        }

        /// After a size change: a follower stays on the newest line (the
        /// keyboard must not cover the prompt); a reader keeps their place.
        func keepPlace() {
            guard let view, !touching else { return }
            Self.measure(view)
            let bottom = Self.bottom(of: view)
            setOffset(following ? bottom : min(readingOffset ?? view.contentOffset.y, bottom), on: view)
        }

        // MARK: The person's own scrolling decides whether to follow.

        /// Near the top of what the phone has: ask the Mac for the page before
        /// it (one at a time; never on the alternate screen, never past the
        /// memory cap).
        private func requestOlderHistoryIfNeeded(_ scrollView: UIScrollView) {
            guard let start = historyStart, !requestingHistory, !inAlternate, frozen < frozenLimit * 4 / 5,
                  scrollView.contentOffset.y < max(scrollView.bounds.height, 200) else { return }
            requestingHistory = true
            onRequestHistory?(start)
        }

        /// A page of older rows from the Mac: it goes above everything, and
        /// the view shifts by its height so the text being read stays put.
        func prependHistory(before: Int, start: Int, text: String) {
            guard let view, before == historyStart, !inAlternate else { return }
            requestingHistory = false
            historyStart = start < before ? start : nil
            guard !text.isEmpty else { return }
            let base: [NSAttributedString.Key: Any] = [.font: baseFont, .foregroundColor: UIColor.label]
            let page = NSMutableAttributedString(string: text, attributes: base)
            Self.compactDividers(in: page)
            Self.linkify(page)
            if view.textStorage.length > 0 { page.append(NSAttributedString(string: "\n", attributes: base)) }
            Self.measure(view)
            let oldHeight = view.contentSize.height
            let offset = view.contentOffset.y
            replaceText(in: NSRange(location: 0, length: 0), with: page, view: view)
            frozen += page.length
            for i in rows.indices { rows[i].end += page.length }
            history = page.string + history
            Self.measure(view)
            let grew = view.contentSize.height - oldHeight
            readingOffset = readingOffset.map { $0 + grew }
            setOffset(offset + grew, on: view)
        }

        /// Decided only when a gesture is over, never mid-swipe: letting go
        /// at the bottom follows again (and shows what arrived meanwhile);
        /// letting go anywhere else holds the view still.
        private func noteReadingPosition(_ scrollView: UIScrollView) {
            touching = false
            if let view = scrollView as? UITextView { Self.measure(view) }
            let was = following
            following = scrollView.contentOffset.y >= Self.bottom(of: scrollView) - 24
            readingOffset = following ? nil : scrollView.contentOffset.y
            if was != following { mtdbg("MTDBG user following=\(following) at \(scrollView.contentOffset.y) bottom=\(Self.bottom(of: scrollView))") }
            if following && waitingOutput {
                render()
                keepPlace()
            }
            requestOlderHistoryIfNeeded(scrollView)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            // A swipe toward the top asks early, so the page is usually there
            // before the person runs out of text.
            guard !adjusting, touching else { return }
            requestOlderHistoryIfNeeded(scrollView)
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            touching = true
            following = false
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { noteReadingPosition(scrollView) }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            noteReadingPosition(scrollView)
        }

        func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
            noteReadingPosition(scrollView)
        }
    }

    func makeCoordinator() -> Reader { Reader() }

    /// A minimal CSI recognizer for "erase saved lines" (ED 3): ESC [ then
    /// numeric parameters, then J, with no private marker or intermediate.
    /// Its state survives chunk boundaries; anything else resets it.
    struct EraseScrollbackScanner {
        private enum State { case ground, escape, csi }
        private var state = State.ground
        private var first = 0
        private var inFirst = true
        private var plain = true
        private var length = 0

        /// Feeds one byte; true when it completes an ED 3.
        mutating func step(_ byte: UInt8) -> Bool {
            switch state {
            case .ground:
                if byte == 0x1b { state = .escape }
            case .escape:
                if byte == 0x5b {
                    state = .csi; first = 0; inFirst = true; plain = true; length = 0
                } else {
                    state = byte == 0x1b ? .escape : .ground
                }
            case .csi:
                length += 1
                switch byte {
                case 0x30...0x39:
                    if inFirst { first = min(first * 10 + Int(byte - 0x30), 10_000) }
                case 0x3b, 0x3a:
                    inFirst = false
                case 0x3c...0x3f, 0x20...0x2f:
                    plain = false      // private marker or intermediate byte
                case 0x40...0x7e:
                    state = .ground
                    return byte == 0x4a && plain && first == 3
                case 0x1b:
                    state = .escape
                case 0x18, 0x1a:
                    state = .ground    // CAN / SUB cancel the sequence
                default:
                    break              // C0 controls execute inside a CSI
                }
                if length > 64 { state = .ground }
            }
            return false
        }
    }

    static func makeTextView() -> UITextView {
        let view = ReaderTextView()
        view.backgroundColor = .systemBackground
        view.textColor = .label
        view.isEditable = false
        view.isSelectable = true
        view.alwaysBounceVertical = true
        // Web addresses in the output open when tapped.
        view.dataDetectorTypes = [.link]
        // Dragging the output pushes the keyboard down, as in Messages.
        view.keyboardDismissMode = .interactive
        view.textContainer.widthTracksTextView = true
        view.textContainer.lineBreakMode = .byWordWrapping
        view.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 14, right: 10)
        view.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 14, weight: .regular))
        view.adjustsFontForContentSizeCategory = true
        view.accessibilityLabel = "Terminal output"
        return view
    }

    func makeUIView(context: Context) -> UITextView {
        mtdbg("MTDBG makeUIView pane=\(paneId)")
        let view = Self.makeTextView()
        let reader = context.coordinator
        reader.attach(to: view)
        let report = onWaitingOutput
        // Deferred: a paint can run inside a SwiftUI update.
        reader.onWaitingOutput = { waiting in DispatchQueue.main.async { report(waiting) } }
        let placeholder = UILabel()
        placeholder.text = "Waiting for the Mac’s screen…"
        placeholder.textColor = .secondaryLabel
        placeholder.font = .preferredFont(forTextStyle: .callout)
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.centerXAnchor.constraint(equalTo: view.frameLayoutGuide.centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: view.frameLayoutGuide.centerYAnchor)
        ])
        reader.placeholder = placeholder
        session.onScreen = { [weak reader, weak session] in
            reader?.replace(cols: $0, rows: $1, bytes: $2, history: $3, baseColors: session?.screenPalette,
                            historyStart: session?.screenHistoryStart)
        }
        session.onHistoryPage = { [weak reader] in reader?.prependHistory(before: $0, start: $1, text: $2) }
        reader.onRequestHistory = { [weak session] in session?.requestHistory(before: $0) }
        // A swipe over a program that wants the wheel scrolls that program
        // (Claude Code and Codex keep their history inside them).
        reader.appScrollActive = { [weak session] in session?.appScroll ?? false }
        let canScroll = canScrollApp
        reader.onAppScroll = { [weak session] in
            // Never between a typed line and its Enter.
            guard canScroll() else { return }
            session?.scroll(lines: $0)
        }
        reader.dragToken = { [weak session] in
            AnyHashable([session?.attachmentGeneration ?? -1, session?.appScrollGeneration ?? -1])
        }
        session.onOutput = { [weak reader] in reader?.append($0) }
        DispatchQueue.main.async { [weak reader] in
            guard reader?.view != nil else { return }
            session.attach(paneId: paneId)
        }
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        guard context.coordinator.followRequest != followRequest else { return }
        context.coordinator.followRequest = followRequest
        context.coordinator.followLatest()
    }
    static func dismantleUIView(_ view: UITextView, coordinator: Reader) {
        coordinator.paint?.cancel()
        coordinator.view = nil
    }
}
