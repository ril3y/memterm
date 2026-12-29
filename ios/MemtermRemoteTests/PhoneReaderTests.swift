import SwiftUI
import MemtermRemoteApp
import MemtermRemoteKit
import UIKit
import SwiftTerm
import XCTest
@testable import MemtermRemote

private final class SilentDelegate: TerminalDelegate {
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}

@MainActor
final class PhoneReaderTests: XCTestCase {
    func testLegacyScreenPaintsVisibleGlyphsInDarkMode() throws {
        let view = TerminalViewHost.makeTextView()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .dark
        let controller = UIViewController()
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        controller.view.addSubview(view)
        view.frame = CGRect(x: 0, y: 0, width: 340, height: 220)
        let reader = TerminalViewHost.Reader()
        reader.view = view
        reader.replace(cols: 100, rows: 30,
                       bytes: Data("\u{1b}[2J\u{1b}[HFirst response from the Mac\r\nSecond line\u{1b}[2;12H".utf8),
                       history: nil)
        reader.render()
        XCTAssertTrue(view.text.contains("First response"))
        XCTAssertEqual(view.traitCollection.userInterfaceStyle, .dark)
        let foreground = try XCTUnwrap(view.textStorage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor)
        XCTAssertEqual(foreground.resolvedColor(with: view.traitCollection),
                       UIColor.label.resolvedColor(with: view.traitCollection))
        let w = Int(view.bounds.width), h = Int(view.bounds.height)
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let bright = try pixels.withUnsafeMutableBytes { buffer -> Int in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: 4 * w, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            view.layer.render(in: context)
            return stride(from: 0, to: buffer.count, by: 4).filter {
                buffer[$0] > 140 && buffer[$0 + 1] > 140 && buffer[$0 + 2] > 140
            }.count
        }
        XCTAssertGreaterThan(bright, 100, "The transcript exists but its letters are invisible")
        XCTAssertLessThan(bright, w * h / 2, "Expected a dark reader background")
    }

    func testMountedPaneDisplaysFirstFrameAndLiveUpdate() async throws {
        let host = PairedHost(id: "fixture", publicKeySPKI: Data(), relay: URL(string: "wss://example.invalid")!,
                              name: "Mac", pairedAt: Date())
        let session = HostSession(host: host, signer: RemoteIdentity.generate()) { _, _ in
            fatalError("Offline rendering fixture must not open a connection")
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .dark
        let controller = UIHostingController(rootView: NavigationStack {
            TerminalScreen(session: session, paneId: "pane", title: "Chat")
        })
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        for _ in 0..<40 where session.phase != .attached(paneId: "pane") {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(session.phase, .attached(paneId: "pane"))
        let receive = try XCTUnwrap(session.onScreen)
        receive(120, 30, Data("\u{1b}[2J\u{1b}[HFirst chat line".utf8), nil)
        session.onOutput?(Data("\r\nSecond chat line".utf8))
        func outputView(_ view: UIView) -> UITextView? {
            if let view = view as? UITextView { return view }
            return view.subviews.lazy.compactMap(outputView).first
        }
        let output = try XCTUnwrap(outputView(controller.view))
        for _ in 0..<40 where !output.text.contains("Second chat line") {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(output.text.contains("First chat line\nSecond chat line"))
        XCTAssertGreaterThan(output.bounds.height, 100)
        XCTAssertGreaterThan(output.bounds.width, 100)
    }

    func testTerminalColorsSurviveAStyleOnlyRepaintAndReset() throws {
        let reader = TerminalViewHost.Reader()
        let view = TerminalViewHost.makeTextView()
        reader.view = view
        var palette = Array(repeating: UInt32(0), count: 16)
        palette[2] = 0x00ff00
        reader.replace(cols: 80, rows: 24, bytes: Data("\u{1b}[38;2;255;0;0mHello\u{1b}[0m!".utf8),
                       history: nil, baseColors: palette)
        reader.render()
        func assertColor(_ key: NSAttributedString.Key, at index: Int, rgb: [CGFloat], line: UInt = #line) throws {
            let value = try XCTUnwrap(view.textStorage.attribute(key, at: index, effectiveRange: nil) as? UIColor)
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, alpha: CGFloat = 0
            XCTAssertTrue(value.getRed(&r, green: &g, blue: &b, alpha: &alpha), line: line)
            for (actual, expected) in zip([r, g, b], rgb) {
                XCTAssertEqual(actual, expected, accuracy: 0.01, line: line)
            }
        }
        try assertColor(.foregroundColor, at: 0, rgb: [1, 0, 0])
        reader.append(Data("\r\u{1b}[32;48;2;0;0;255mHello".utf8))
        reader.render()
        XCTAssertEqual(view.text, "Hello!")
        try assertColor(.foregroundColor, at: 0, rgb: [0, 1, 0])
        try assertColor(.backgroundColor, at: 0, rgb: [0, 0, 1])
        XCTAssertNil(view.textStorage.attribute(.backgroundColor, at: 5, effectiveRange: nil))
        XCTAssertEqual(view.textStorage.attribute(.foregroundColor, at: 5, effectiveRange: nil) as? UIColor, .label)
    }

    func testPhoneCompactsClaudeFooterRulesButKeepsLabelAndLiteralText() throws {
        let reader = TerminalViewHost.Reader()
        let view = TerminalViewHost.makeTextView()
        reader.view = view
        let rule = String(repeating: "─", count: 132)
        let literal = "print(\"\(rule)\")"
        reader.replace(cols: 80, rows: 24, bytes: Data(
            (rule + " \u{1b}[31mlulu-claude\u{1b}[0m ─\r\n❯\r\n" + rule + "\r\n" + literal).utf8),
            history: "earlier\n" + rule)
        reader.render()
        XCTAssertEqual(view.text, "earlier\n──────\n────── lulu-claude ─\n❯\n──────\n" + literal)
        let label = (view.text as NSString).range(of: "lulu-claude")
        guard label.location != NSNotFound else { return XCTFail("Missing footer label") }
        XCTAssertNotEqual(view.textStorage.attribute(.foregroundColor, at: label.location, effectiveRange: nil) as? UIColor, .label)
        reader.append(Data("\u{1b}[2;54H!".utf8))
        reader.render()
        XCTAssertTrue(view.text.contains("!"), "a repaint inside a wrapped rule must redraw the whole logical line")
        XCTAssertTrue(view.text.hasSuffix(literal))
    }

    func testKeyboardSendsOnlyExplicitKeystrokes() {
        let keyboard = TerminalKeyboard.InputView()
        var received = Data()
        keyboard.send = { received.append($0) }
        XCTAssertTrue(received.isEmpty)
        keyboard.insertText("q")
        keyboard.insertText("\n")
        keyboard.deleteBackward()
        XCTAssertEqual(received, Data([0x71, 0x0d, 0x7f]))
    }

    func testNarrowPhoneWrapsAndKeepsReadingPositionDuringRedraw() {
        let reader = TerminalViewHost.Reader()
        let view = UITextView(frame: CGRect(x: 0, y: 0, width: 230, height: 320))
        view.font = .monospacedSystemFont(ofSize: 16, weight: .regular)
        view.isEditable = false
        reader.attach(to: view)
        let long = String(repeating: "abcdef ", count: 16)
        let history = (0..<80).map { "history row \($0)" }.joined(separator: "\n")
        reader.replace(cols: 120, rows: 24, bytes: Data(long.utf8), history: history)
        reader.render()
        XCTAssertTrue(view.text.hasPrefix("history row 0\n"))
        XCTAssertTrue(view.text.contains(long.trimmingCharacters(in: .whitespaces)))
        XCTAssertGreaterThan(view.contentOffset.y, 300, "first paint follows live output")
        XCTAssertLessThanOrEqual(view.contentSize.width, view.bounds.width)
        let first = view.position(from: view.beginningOfDocument, offset: history.utf16.count + 1)!
        let last = view.position(from: first, offset: long.utf16.count - 2)!
        XCTAssertGreaterThan(view.caretRect(for: last).minY, view.caretRect(for: first).minY)
        view.setContentOffset(CGPoint(x: 0, y: 150), animated: false)
        reader.scrollViewDidEndDragging(view, willDecelerate: false)
        reader.append(Data("\r\nnew output\u{1b}[6n".utf8))
        reader.render()
        XCTAssertEqual(view.contentOffset.y, 150, accuracy: 1)
        XCTAssertFalse(view.text.contains("new output"), "held still while reading")
        XCTAssertTrue(reader.waitingOutput)
        reader.followLatest()
        XCTAssertTrue(view.text.contains("new output"))
        XCTAssertEqual(reader.terminal?.cols, 120)
        view.frame.size.width = 500
        view.layoutIfNeeded()
        XCTAssertEqual(reader.terminal?.cols, 120)
        reader.replace(cols: 80, rows: 24, bytes: Data("different pane".utf8), history: nil)
        reader.render()
        XCTAssertEqual(view.text, "different pane")
    }

    // MARK: Reading position, scrollback and input (2026-12-05 phone report)

    private func makeReader(height: CGFloat = 320, scrollback: Int = 50,
                            frozenLimit: Int = 2_000_000) -> (TerminalViewHost.Reader, UITextView) {
        let reader = TerminalViewHost.Reader(scrollback: scrollback, frozenLimit: frozenLimit)
        let view = TerminalViewHost.makeTextView()
        view.frame = CGRect(x: 0, y: 0, width: 300, height: height)
        reader.attach(to: view)
        return (reader, view)
    }

    private func bottom(of view: UITextView) -> CGFloat {
        max(-view.adjustedContentInset.top,
            view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
    }

    /// The whole line of text at a point in the view, for "did the text under
    /// the finger move" checks (never nil or a single shared character).
    /// A point on screen in the middle of the line at `y`, so sub-pixel
    /// offset rounding cannot tip a probe onto a neighboring line.
    private func midLine(near y: CGFloat, in view: UITextView) -> CGFloat {
        let glyph = view.layoutManager.glyphIndex(for: CGPoint(x: 20, y: y - view.textContainerInset.top), in: view.textContainer)
        let rect = view.layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return rect.midY + view.textContainerInset.top - view.contentOffset.y
    }

    private func line(under y: CGFloat, in view: UITextView) -> String {
        let index = view.layoutManager.characterIndex(for: CGPoint(x: 20, y: y - view.textContainerInset.top),
                                                      in: view.textContainer, fractionOfDistanceBetweenInsertionPoints: nil)
        let text = view.text as NSString
        return text.substring(with: text.lineRange(for: NSRange(location: index, length: 0)))
            .trimmingCharacters(in: .newlines)
    }

    private func lines(_ range: Range<Int>) -> String {
        range.map { "line \($0)" }.joined(separator: "\r\n")
    }

    func testLinesThatScrollOutOfThePhoneEmulatorStayReadable() {
        let (reader, view) = makeReader(scrollback: 50)
        reader.replace(cols: 40, rows: 10, bytes: Data(lines(0..<30).utf8), history: nil)
        reader.render()
        for chunk in stride(from: 30, to: 200, by: 17) {
            reader.append(Data(("\r\n" + lines(chunk..<min(chunk + 17, 200))).utf8))
            reader.render()
        }
        XCTAssertEqual(view.text, (0..<200).map { "line \($0)" }.joined(separator: "\n"),
                       "every line, once, in order, although the emulator only holds 60")
    }

    func testAWrappedLineCrossingTheEmulatorsTopIsKeptWhole() {
        let (reader, view) = makeReader(scrollback: 4)
        let long = String(repeating: "w", count: 25)
        reader.replace(cols: 10, rows: 3, bytes: Data(("first\r\n" + long).utf8), history: nil)
        reader.render()
        // `long` wraps onto three rows. The emulator holds 7 rows: the first
        // append pushes out `first`, the second pushes out the first third
        // of `long`, leaving its other two rows at the emulator's top.
        reader.append(Data("\r\nnext\r\nlast\r\nmore\r\nend".utf8))
        reader.render()
        reader.append(Data("\r\nfin".utf8))
        reader.render()
        XCTAssertEqual(view.text, "first\n" + long + "\nnext\nlast\nmore\nend\nfin")
        reader.append(Data("\r\nx\r\ny\r\nz".utf8))
        reader.render()
        XCTAssertEqual(view.text, "first\n" + long + "\nnext\nlast\nmore\nend\nfin\nx\ny\nz")
    }

    func testClearingScrollbackOnTheMacClearsItOnThePhone() {
        let (reader, view) = makeReader(scrollback: 50)
        reader.replace(cols: 40, rows: 5, bytes: Data(lines(0..<20).utf8), history: nil)
        reader.render()
        reader.append(Data("\u{1b}[3J\u{1b}[2J\u{1b}[Hfresh".utf8))
        reader.render()
        XCTAssertFalse(view.text.contains("line 3\n"), "the phone mirrors the Mac's own scrollback")
        XCTAssertTrue(view.text.contains("fresh"))
    }

    func testReadingPositionSurvivesARedrawThatBrieflyShrinksTheTail() {
        let (reader, view) = makeReader(scrollback: 500)
        reader.replace(cols: 40, rows: 30, bytes: Data(lines(0..<120).utf8), history: nil)
        reader.render()
        XCTAssertEqual(view.contentOffset.y, bottom(of: view), accuracy: 1, "first paint follows")
        // The person drags up a little — less than the redraw below removes.
        let reading = bottom(of: view) - 60
        view.setContentOffset(CGPoint(x: 0, y: reading), animated: false)
        reader.scrollViewDidEndDragging(view, willDecelerate: false)
        // A TUI erases its last 20 rows, and a paint lands before it redraws them.
        reader.append(Data("\u{1b}[20A\r\u{1b}[J".utf8))
        reader.render()
        reader.append(Data((lines(200..<220) + "\r\n" + lines(220..<240)).utf8))
        reader.render()
        XCTAssertEqual(view.contentOffset.y, reading, accuracy: 1,
                       "new output must not pull a reader who scrolled up back to the bottom")
        // Back at the bottom, following resumes.
        view.setContentOffset(CGPoint(x: 0, y: bottom(of: view)), animated: false)
        reader.scrollViewDidEndDragging(view, willDecelerate: false)
        reader.append(Data(("\r\n" + lines(300..<340)).utf8))
        reader.render()
        XCTAssertEqual(view.contentOffset.y, bottom(of: view), accuracy: 1)
    }

    /// Device log 2026-12-05: Claude Code rewrites its whole screen in place
    /// while it talks, so the text above a reader changes height under them.
    /// Holding the scroll offset cannot keep their place; holding the text can.
    func testAReaderScrolledUpSeesNoChangeUntilTheyReturnToTheLatest() {
        let (reader, view) = makeReader(scrollback: 500)
        reader.replace(cols: 40, rows: 30, bytes: Data(lines(0..<60).utf8), history: nil)
        reader.render()
        let reading = bottom(of: view) - 200
        view.setContentOffset(CGPoint(x: 0, y: reading), animated: false)
        reader.scrollViewDidEndDragging(view, willDecelerate: false)
        let shown = view.text
        XCTAssertFalse(reader.waitingOutput)
        // The agent repaints the screen with longer, wrapping lines, then adds more.
        let long = (0..<30).map { "redrawn \($0) " + String(repeating: "x", count: 50) }.joined(separator: "\r\n")
        reader.append(Data(("\u{1b}[H\u{1b}[2J" + long + "\r\n" + lines(100..<140)).utf8))
        reader.render()
        XCTAssertEqual(view.text, shown, "nothing moves under someone reading")
        XCTAssertEqual(view.contentOffset.y, reading, accuracy: 1)
        XCTAssertTrue(reader.waitingOutput, "they are told there is newer output")
        // A drag that starts at the bottom also holds still while the finger is down.
        reader.followLatest()
        XCTAssertFalse(reader.waitingOutput)
        XCTAssertTrue(view.text.contains("line 139"))
        XCTAssertEqual(view.contentOffset.y, bottom(of: view), accuracy: 1)
        let held = view.text
        reader.scrollViewWillBeginDragging(view)
        reader.append(Data(("\r\n" + lines(200..<210)).utf8))
        reader.render()
        XCTAssertEqual(view.text, held, "a finger on the glass is never fought")
        // Letting go at the bottom resumes following and shows what arrived.
        reader.scrollViewDidEndDragging(view, willDecelerate: false)
        XCTAssertTrue(view.text.contains("line 209"))
        XCTAssertEqual(view.contentOffset.y, bottom(of: view), accuracy: 1)
    }

    /// Phone image paste (2026-12-07): a photo or copied image is shrunk to
    /// at most 2048 px on its long side and sent as a JPEG.
    func testImagesAreShrunkAndSentAsJPEG() throws {
        let big = UIGraphicsImageRenderer(size: CGSize(width: 4000, height: 1000),
                                          format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }())
            .image { context in UIColor.systemTeal.setFill(); context.fill(CGRect(x: 0, y: 0, width: 4000, height: 1000)) }
        let data = try XCTUnwrap(PhoneImage.prepare(big))
        XCTAssertTrue(data.starts(with: [0xFF, 0xD8, 0xFF]))
        let decoded = try XCTUnwrap(UIImage(data: data))
        XCTAssertEqual(decoded.size.width * decoded.scale, 2048, accuracy: 1)
        XCTAssertEqual(decoded.size.height * decoded.scale, 512, accuracy: 1)
        let small = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 50)).image { _ in }
        XCTAssertNotNil(PhoneImage.prepare(small))
    }

    func testLinksInTheOutputCanBeTapped() {
        let view = TerminalViewHost.makeTextView()
        XCTAssertTrue(view.dataDetectorTypes.contains(.link))
        XCTAssertFalse(view.isEditable, "links only open in a non-editable text view")
        XCTAssertTrue(view.isSelectable)
        let (reader, shown) = makeReader()
        reader.replace(cols: 40, rows: 5, bytes: Data("see https://example.com/a?b=1 now".utf8),
                       history: "docs at https://old.example.org", historyStart: 9)
        reader.render()
        let text = shown.text as NSString
        let live = text.range(of: "https://example.com/a?b=1")
        XCTAssertEqual(shown.textStorage.attribute(.link, at: live.location, effectiveRange: nil) as? URL,
                       URL(string: "https://example.com/a?b=1"))
        let old = text.range(of: "https://old.example.org")
        XCTAssertNotNil(shown.textStorage.attribute(.link, at: old.location, effectiveRange: nil))
        reader.prependHistory(before: 9, start: 0, text: "paged https://paged.example.net")
        let paged = (shown.text as NSString).range(of: "https://paged.example.net")
        XCTAssertNotNil(shown.textStorage.attribute(.link, at: paged.location, effectiveRange: nil))
    }

    func testScrollingTheOutputPushesTheKeyboardAway() {
        XCTAssertEqual(TerminalViewHost.makeTextView().keyboardDismissMode, .interactive)
    }

    /// Paging (2026-12-06): reaching the top asks the Mac for older rows,
    /// which land above without moving the text being read.
    func testReachingTheTopPagesInOlderHistoryWithoutMovingTheReader() {
        let (reader, view) = makeReader(height: 320, scrollback: 500)
        var asked: [Int] = []
        reader.onRequestHistory = { asked.append($0) }
        let mac = (0..<40).map { "mac \($0)" }.joined(separator: "\n")
        reader.replace(cols: 40, rows: 10, bytes: Data(lines(0..<10).utf8), history: mac, historyStart: 500)
        reader.render()
        view.setContentOffset(CGPoint(x: 0, y: 30), animated: false)
        reader.scrollViewDidEndDragging(view, willDecelerate: false)
        XCTAssertEqual(asked, [500], "near the top: ask for rows before the oldest one")
        reader.scrollViewDidEndDragging(view, willDecelerate: false)
        XCTAssertEqual(asked, [500], "one request at a time")
        let probe = midLine(near: view.contentOffset.y + 20, in: view)
        let before = line(under: view.contentOffset.y + probe, in: view)
        reader.prependHistory(before: 123, start: 0, text: "stale")
        XCTAssertFalse(view.text.contains("stale"), "a page for another position is ignored")
        let page = (0..<60).map { "older \($0)" }.joined(separator: "\n")
        reader.prependHistory(before: 500, start: 440, text: page)
        XCTAssertTrue(view.text.hasPrefix("older 0\n"))
        XCTAssertTrue(view.text.contains("older 59\nmac 0\n"))
        XCTAssertEqual(line(under: view.contentOffset.y + probe, in: view), before, "the reader's line stays put")
        view.setContentOffset(.zero, animated: false)
        reader.scrollViewDidEndDragging(view, willDecelerate: false)
        XCTAssertEqual(asked, [500, 440])
        reader.prependHistory(before: 440, start: 440, text: "")
        reader.scrollViewDidEndDragging(view, willDecelerate: false)
        XCTAssertEqual(asked, [500, 440], "the Mac has nothing older")
    }

    func testErasingScrollbackStopsPaging() {
        let (reader, view) = makeReader(height: 320, scrollback: 500)
        var asked: [Int] = []
        reader.onRequestHistory = { asked.append($0) }
        reader.replace(cols: 40, rows: 10, bytes: Data(lines(0..<30).utf8), history: nil, historyStart: 77)
        reader.render()
        reader.append(Data("\u{1b}[3J\u{1b}[2J\u{1b}[Hfresh".utf8))
        reader.render()
        view.setContentOffset(.zero, animated: false)
        reader.scrollViewDidEndDragging(view, willDecelerate: false)
        XCTAssertEqual(asked, [], "the Mac's rows before the erase are gone")
    }

    func testOpeningTheKeyboardKeepsTheLatestLineInView() {
        let (reader, view) = makeReader(height: 500, scrollback: 500)
        reader.replace(cols: 40, rows: 30, bytes: Data(lines(0..<120).utf8), history: nil)
        reader.render()
        view.frame.size.height = 220
        view.layoutIfNeeded()
        XCTAssertEqual(view.contentOffset.y, bottom(of: view), accuracy: 1, "the prompt stays above the keyboard")
        reader.append(Data("\r\n$ typed".utf8))
        reader.render()
        XCTAssertEqual(view.contentOffset.y, bottom(of: view), accuracy: 1, "and so does the echo of what you type")
    }

    func testSendingInputReturnsToTheLatestOutput() {
        let (reader, view) = makeReader(scrollback: 500)
        reader.replace(cols: 40, rows: 30, bytes: Data(lines(0..<120).utf8), history: nil)
        reader.render()
        view.setContentOffset(CGPoint(x: 0, y: 40), animated: false)
        reader.scrollViewDidEndDragging(view, willDecelerate: false)
        reader.followLatest()
        XCTAssertEqual(view.contentOffset.y, bottom(of: view), accuracy: 1)
    }

    func testComposerSendsTheLineThenEnterSeparately() {
        XCTAssertEqual(TerminalComposer.chunks(for: "ls -la"), [Data("ls -la".utf8), Data("\r".utf8)])
        XCTAssertEqual(TerminalComposer.chunks(for: ""), [Data("\r".utf8)])
        XCTAssertEqual(TerminalComposer.chunks(for: "two\nlines"), [Data("two lines".utf8), Data("\r".utf8)],
                       "a line is one submission, never several")
    }

    func testAReaderKeepsTheirPlaceWhileTheOldestRowsLeaveTheEmulator() {
        let (reader, view) = makeReader(height: 320, scrollback: 40)
        reader.replace(cols: 40, rows: 10, bytes: Data(lines(0..<45).utf8), history: nil)
        reader.render()
        // A swipe up that coasts to a stop: drag ends with deceleration, then
        // deceleration ends.
        let reading: CGFloat = 200
        view.setContentOffset(CGPoint(x: 0, y: reading), animated: false)
        reader.scrollViewDidEndDragging(view, willDecelerate: true)
        reader.scrollViewDidEndDecelerating(view)
        let probe = midLine(near: reading + 20, in: view)
        let visible = line(under: reading + probe, in: view)
        XCTAssertTrue(visible.hasPrefix("line "), visible)
        // Every one of these pushes the oldest emulator rows out of its ring.
        for chunk in stride(from: 45, to: 145, by: 10) {
            reader.append(Data(("\r\n" + lines(chunk..<chunk + 10)).utf8))
            reader.render()
            XCTAssertEqual(view.contentOffset.y, reading, accuracy: 1)
        }
        XCTAssertEqual(line(under: view.contentOffset.y + probe, in: view), visible,
                       "the text under the reader must not move while rows leave the emulator")
        XCTAssertTrue(view.text.hasPrefix("line 0\nline 1\n"))
    }

    func testClearingScrollbackAlsoClearsThePlainHistoryAndOverflowedRows() {
        let (reader, view) = makeReader(scrollback: 20)
        reader.replace(cols: 40, rows: 5, bytes: Data(lines(0..<10).utf8), history: "mac history 1\nmac history 2")
        reader.render()
        reader.append(Data(("\r\n" + lines(10..<60)).utf8))   // overflows the 25-row emulator
        reader.render()
        XCTAssertTrue(view.text.hasPrefix("mac history 1\n"))
        XCTAssertTrue(view.text.contains("line 0\n"))
        reader.append(Data("\u{1b}[3J\u{1b}[2J\u{1b}[Hfresh".utf8))
        reader.render()
        XCTAssertEqual(view.text, "fresh", "an erase on the Mac leaves nothing older on the phone")
        reader.append(Data("\r\nafter".utf8))
        reader.render()
        XCTAssertEqual(view.text, "fresh\nafter")
    }

    func testAlternateScreenHidesAndThenRestoresTheNormalHistory() {
        let (reader, view) = makeReader(scrollback: 20)
        reader.replace(cols: 40, rows: 5, bytes: Data(lines(0..<10).utf8), history: "mac history")
        reader.render()
        reader.append(Data(("\r\n" + lines(10..<40)).utf8))   // some rows overflow into frozen text
        reader.render()
        let normal: String = view.text ?? ""
        XCTAssertTrue(normal.hasPrefix("mac history\nline 0\n"))
        reader.append(Data("\u{1b}[?1049h\u{1b}[2J\u{1b}[Hvim screen".utf8))
        reader.render()
        XCTAssertEqual(view.text, "vim screen", "the alternate screen shows only itself, as on the Mac")
        reader.append(Data("\u{1b}[?1049l".utf8))
        reader.render()
        XCTAssertEqual(view.text, normal, "leaving it brings back the normal screen and its history")
        reader.append(Data("\r\nline 40".utf8))
        reader.render()
        XCTAssertEqual(view.text, normal + "\nline 40")
    }

    func testFrozenTextStaysBoundedWhileTheReaderIsScrolledUp() {
        let (reader, view) = makeReader(height: 320, scrollback: 200, frozenLimit: 3_000)
        reader.replace(cols: 40, rows: 10, bytes: Data(lines(0..<120).utf8), history: nil)
        reader.render()
        view.setContentOffset(CGPoint(x: 0, y: 300), animated: false)
        reader.scrollViewDidEndDragging(view, willDecelerate: false)
        for chunk in stride(from: 120, to: 2_000, by: 40) {
            reader.append(Data(("\r\n" + lines(chunk..<chunk + 40)).utf8))
            reader.render()
        }
        XCTAssertFalse(reader.following)
        XCTAssertTrue(view.text.hasSuffix("line 119"), "nothing is added under a reader")
        reader.followLatest()
        XCTAssertLessThan(view.textStorage.length, 3_000 + 2_400, "frozen text (plus the emulator's 210 rows) stays capped")
        XCTAssertTrue(view.text.hasSuffix("line 1999"), String(view.text.suffix(30)))
    }

    func testTrimmingKeepsTheTextUnderTheReader() {
        let (reader, view) = makeReader(height: 320, scrollback: 20, frozenLimit: 2_000)
        reader.replace(cols: 40, rows: 10, bytes: Data(lines(0..<30).utf8), history: nil)
        reader.render()
        for chunk in stride(from: 30, to: 200, by: 10) {
            reader.append(Data(("\r\n" + lines(chunk..<chunk + 10)).utf8))
            reader.render()
        }
        // Read somewhere in the newer part of the frozen text.
        let y = TerminalViewHost.Reader.bottom(of: view) - 600
        view.setContentOffset(CGPoint(x: 0, y: y), animated: false)
        reader.scrollViewDidEndDragging(view, willDecelerate: false)
        let probe = midLine(near: view.contentOffset.y + 20, in: view)
        let under = { self.line(under: view.contentOffset.y + probe, in: view) }
        let before = under()
        XCTAssertTrue(before.hasPrefix("line "), before)
        for chunk in stride(from: 200, to: 320, by: 10) {
            reader.append(Data(("\r\n" + lines(chunk..<chunk + 10)).utf8))
            reader.render()
        }
        XCTAssertEqual(under(), before, "what the reader was looking at did not move")
        reader.followLatest()
        XCTAssertTrue(view.text.hasSuffix("line 319"))
    }

    func testALongUnbrokenLineIsStillTrimmed() {
        let (reader, view) = makeReader(height: 320, scrollback: 5, frozenLimit: 2_000)
        let long = String(repeating: "x", count: 2_000)
        reader.replace(cols: 40, rows: 4, bytes: Data(long.utf8), history: nil)
        reader.render()
        for _ in 0..<6 {
            reader.append(Data(("\r\n" + long).utf8))
            reader.render()
        }
        XCTAssertLessThan(view.textStorage.length, 2_000 + 4 * 2_001 + 50)
    }

    func testInputIsSentInOrderAndCancelledOnLeaving() {
        let queue = TerminalInputQueue()
        var sent: [String] = []
        var timers: [() -> Void] = []
        queue.deliver = { sent.append(String(decoding: $0, as: UTF8.self)) }
        queue.schedule = { _, work in timers.append(work) }
        queue.enqueue(TerminalComposer.chunks(for: "A"), gap: 0.15)
        queue.enqueue(TerminalComposer.chunks(for: "B"), gap: 0.15)
        queue.enqueue([Data("\u{3}".utf8)])
        XCTAssertEqual(sent, ["A"])
        timers.removeFirst()()
        XCTAssertEqual(sent, ["A", "\r", "B"])
        timers.removeFirst()()
        XCTAssertEqual(sent, ["A", "\r", "B", "\r", "\u{3}"], "each Enter follows its own line; keys wait their turn")
        queue.enqueue(TerminalComposer.chunks(for: "C"), gap: 0.15)
        queue.cancel()
        timers.removeFirst()()
        XCTAssertEqual(sent.last, "C", "an Enter still pending when the pane is left is never sent")
        queue.enqueue([Data("d".utf8)])
        XCTAssertEqual(sent.last, "d", "the queue works again on the next attachment")
    }

    func testClearingScrollbackWithoutAnyOverflowClearsThePlainHistory() {
        let (reader, view) = makeReader(scrollback: 50)
        reader.replace(cols: 40, rows: 5, bytes: Data("short live line".utf8), history: "mac history 1\nmac history 2")
        reader.render()
        XCTAssertTrue(view.text.hasPrefix("mac history 1"))
        // Split across chunks, and painted only once at the end.
        reader.append(Data("\u{1b}[".utf8))
        reader.append(Data("3J\u{1b}[2J\u{1b}".utf8))
        reader.append(Data("[Hfresh".utf8))
        reader.render()
        XCTAssertEqual(view.text, "fresh")
    }

    func testCsi3JInsideTheAlternateScreenKeepsTheNormalHistory() {
        let (reader, view) = makeReader(scrollback: 50)
        reader.replace(cols: 40, rows: 5, bytes: Data("live".utf8), history: "mac history")
        reader.render()
        let normal: String = view.text ?? ""
        reader.append(Data("\u{1b}[?1049h\u{1b}[3J\u{1b}[2J\u{1b}[Htui".utf8))
        reader.render()
        XCTAssertEqual(view.text, "tui")
        reader.append(Data("\u{1b}[?1049l".utf8))
        reader.render()
        XCTAssertEqual(view.text, normal)
    }

    func testAlternateScreenRoundTripKeepsAWrappedLineThatStraddlesTheRing() {
        let (reader, view) = makeReader(scrollback: 4)
        let long = String(repeating: "w", count: 25)
        reader.replace(cols: 10, rows: 3, bytes: Data(("first\r\n" + long).utf8), history: nil)
        reader.render()
        reader.append(Data("\r\nnext\r\nlast\r\nmore\r\nend".utf8))
        reader.render()
        reader.append(Data("\r\nfin".utf8))   // part of `long` is now the emulator's top
        reader.render()
        let normal = "first\n" + long + "\nnext\nlast\nmore\nend\nfin"
        XCTAssertEqual(view.text, normal)
        reader.append(Data("\u{1b}[?1049h\u{1b}[Hfull screen".utf8))
        reader.render()
        XCTAssertEqual(view.text, "full screen")
        reader.append(Data("\u{1b}[?1049l".utf8))
        reader.render()
        XCTAssertEqual(view.text, normal, "the straddling line's rows are not shown twice")
        reader.append(Data("\r\nz".utf8))
        reader.render()
        XCTAssertEqual(view.text, normal + "\nz")
    }

    func testEraseIsRecognizedInEverySpellingAndBeforeTheFirstPaint() {
        do {
            let (reader, view) = makeReader(scrollback: 50)
            reader.replace(cols: 40, rows: 5, bytes: Data("live".utf8), history: "mac history")
            reader.render()
            reader.append(Data("\u{1b}[03J".utf8))   // zero-padded, no follow-up output
            reader.render()
            XCTAssertEqual(view.text, "live")
        }
        do {
            let (reader, view) = makeReader(scrollback: 50)
            reader.replace(cols: 40, rows: 5, bytes: Data("live".utf8), history: "mac history")
            reader.append(Data("\u{1b}[3J".utf8))    // before the first paint
            reader.render()
            XCTAssertEqual(view.text, "live")
        }
        var scanner = TerminalViewHost.EraseScrollbackScanner()
        func hits(_ text: String) -> Int { Array(text.utf8).filter { scanner.step($0) }.count }
        XCTAssertEqual(hits("\u{1b}[3J \u{1b}[03J \u{1b}[3;1J"), 3)
        XCTAssertEqual(hits("\u{1b}[J \u{1b}[2J \u{1b}[13J \u{1b}[?3J \u{1b}[3 J \u{1b}[3K \u{1b}[3\u{18}J"), 0)
    }

    /// A bounded plain screen keeps every retained row on its own grid row,
    /// even when the blanked rows were soft-wrapping into it.
    func testBoundedPlainScreenKeepsWrappedRowsInPlace() throws {
        let parts: [(separator: String, text: String)] = [("", "ABCD"), ("", "EFGH"), ("", "IJKL")]
        let screen = "\u{1b}[2J\u{1b}[H" + RemoteScreenBudget.boundPlainRows(parts, limit: 8) + "\u{1b}[3;4H"
        let terminal = Terminal(delegate: SilentDelegate(), options: TerminalOptions(cols: 4, rows: 3, scrollback: 0))
        terminal.feed(text: screen)
        func row(_ y: Int) -> String {
            terminal.getLine(row: y)?.translateToString(trimRight: true) ?? ""
        }
        XCTAssertEqual(row(2), "IJKL")
        terminal.feed(text: "\u{1b}[1DZ")
        XCTAssertEqual(row(2), "IJZL", "a cursor-relative edit lands on the retained text")
    }

    func testFirstPaintOnAnAlternateScreenHonorsAnEarlierEraseAndKeepsHistoryAside() {
        do {   // erase, then the alternate screen, all before the first paint
            let (reader, view) = makeReader(scrollback: 50)
            reader.replace(cols: 40, rows: 5, bytes: Data("live".utf8), history: "mac history")
            reader.append(Data("\u{1b}[3J\u{1b}[?1049h\u{1b}[Hfull".utf8))
            reader.render()
            XCTAssertEqual(view.text, "full")
            reader.append(Data("\u{1b}[?1049l".utf8))
            reader.render()
            XCTAssertEqual(view.text, "live", "the erased history does not come back")
        }
        do {   // the alternate screen without an erase
            let (reader, view) = makeReader(scrollback: 50)
            reader.replace(cols: 40, rows: 5, bytes: Data("live".utf8), history: "mac history")
            reader.append(Data("\u{1b}[?1049h\u{1b}[Hfull".utf8))
            reader.render()
            XCTAssertEqual(view.text, "full")
            reader.append(Data("\u{1b}[?1049l".utf8))
            reader.render()
            XCTAssertEqual(view.text, "mac history\nlive")
        }
    }

    // MARK: - A swipe scrolls a full-screen app (founder 2026-12-29)
    //
    // Claude Code and Codex draw full screen, so the terminal holds about one
    // screen; their history is inside them. A swipe must reach them as the
    // Mac's scroll wheel does.

    private final class Replies: TerminalDelegate {
        var data = Data()
        func send(source: Terminal, data: ArraySlice<UInt8>) { self.data.append(contentsOf: data) }
    }

    private func terminal(after setup: String) -> (Terminal, Replies) {
        let replies = Replies()
        let terminal = Terminal(delegate: replies, options: TerminalOptions(cols: 80, rows: 24))
        terminal.feed(text: setup)
        return (terminal, replies)
    }

    private func encode(_ replies: Replies) -> (Terminal, Int) -> Data {
        { terminal, flags in
            replies.data = Data()
            terminal.sendEvent(buttonFlags: flags, x: 40, y: 12)
            return replies.data
        }
    }

    func testSwipeSendsWheelEventsToAnAppTrackingTheMouse() {
        let (terminal, replies) = terminal(after: "\u{1b}[?1049h\u{1b}[?1000h\u{1b}[?1006h")
        let up = TerminalViewHost.Reader.appScrollBytes(terminal: terminal, up: true, lines: 2, encode: encode(replies))
        XCTAssertEqual(String(decoding: up, as: UTF8.self), "\u{1b}[<64;41;13M\u{1b}[<64;41;13M")
        let down = TerminalViewHost.Reader.appScrollBytes(terminal: terminal, up: false, lines: 1, encode: encode(replies))
        XCTAssertEqual(String(decoding: down, as: UTF8.self), "\u{1b}[<65;41;13M")
    }

    func testSwipeSendsArrowKeysOnTheAlternateScreenWithoutMouseTracking() {
        let (terminal, replies) = terminal(after: "\u{1b}[?1049h")
        let up = TerminalViewHost.Reader.appScrollBytes(terminal: terminal, up: true, lines: 3, encode: encode(replies))
        XCTAssertEqual(String(decoding: up, as: UTF8.self), "\u{1b}[A\u{1b}[A\u{1b}[A")
        terminal.feed(text: "\u{1b}[?1h")  // application cursor keys
        let down = TerminalViewHost.Reader.appScrollBytes(terminal: terminal, up: false, lines: 1, encode: encode(replies))
        XCTAssertEqual(String(decoding: down, as: UTF8.self), "\u{1b}OB")
    }

    func testSwipeOnAPlainShellSendsNothing() {
        let (terminal, replies) = terminal(after: "hello\r\n")
        let bytes = TerminalViewHost.Reader.appScrollBytes(terminal: terminal, up: true, lines: 3, encode: encode(replies))
        XCTAssertTrue(bytes.isEmpty, "a shell's history is paged on the phone, not sent keys")
        terminal.feed(text: "\u{1b}[?1049h\u{1b}[?1007l")  // alternate scroll mode off
        XCTAssertTrue(TerminalViewHost.Reader.appScrollBytes(terminal: terminal, up: true, lines: 1, encode: encode(replies)).isEmpty)
    }
}
