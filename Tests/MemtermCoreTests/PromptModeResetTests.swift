import XCTest
@testable import MemtermCore

/// A program that turns on mouse or focus reporting and then dies without
/// turning it off (an SSH session that drops mid-tmux) leaves the terminal
/// sending `ESC[<35;210;1M` for every mouse move to the shell, which prints
/// it. memterm's zsh precmd turns those modes off before each prompt.
final class PromptModeResetTests: XCTestCase {
    func testTheResetTurnsOffEveryMouseAndFocusReportingMode() {
        let seq = PromptModeReset.sequence
        for mode in [1000, 1001, 1002, 1003, 1004, 1005, 1006, 1015, 1016] {
            XCTAssertTrue(seq.contains("\u{1b}[?\(mode)l"), "mode \(mode) is reset")
        }
        XCTAssertFalse(seq.contains("h"), "the reset never turns a mode on")
        XCTAssertFalse(seq.contains("\u{1b}[?1049"), "the screen buffer is left alone")
        XCTAssertFalse(seq.contains("\u{1b}[?2004"), "bracketed paste belongs to the shell")
    }

    func testTheZshPrintfFormatProducesTheSequence() {
        let format = PromptModeReset.zshPrintfFormat
        XCTAssertFalse(format.contains("\u{1b}"), "a printf format, escapes written as \\e")
        XCTAssertFalse(format.contains("%") || format.contains("'"), "safe inside printf '…'")
        XCTAssertEqual(format.replacingOccurrences(of: "\\e", with: "\u{1b}"), PromptModeReset.sequence)
    }

    /// Founder bug 2026-11-30 (second report): Claude Code over SSH turns on
    /// the kitty keyboard protocol; the session dropped, and Ctrl+C kept
    /// arriving as `ESC[99;5u` instead of ^C. The reset pops every pushed
    /// keyboard mode, then sets the flags to zero.
    func testTheResetTurnsOffTheKittyKeyboardProtocol() {
        let seq = PromptModeReset.sequence
        guard let pop = seq.range(of: "\u{1b}[<16u"), let zero = seq.range(of: "\u{1b}[=0;1u") else {
            return XCTFail("no keyboard-protocol reset in \(seq.debugDescription)")
        }
        XCTAssertLessThan(pop.lowerBound, zero.lowerBound, "pop the stack first, then force zero")
    }
}

