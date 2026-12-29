import XCTest
@testable import MemtermCore

/// Founder report 2026-12-16 ("memterm is lagging"): the 1 s agent tick ran
/// every rule over every agent pane's screen even when nothing on it had
/// changed. Screen rules are a pure function of (agent, screen), so their
/// result is reused per pane while the screen is unchanged; title rules
/// (cheap, and the title animates a spinner) run every time. The combined
/// answer is exactly AgentStatusDetector.detect's.
final class AgentDetectionCacheTests: XCTestCase {
    private var screenEvaluations = 0

    private func makeCache() -> AgentDetectionCache {
        AgentDetectionCache { [unowned self] kind, screen in
            self.screenEvaluations += 1
            return AgentStatusDetector.bestRuleIndex(kind: kind, title: "", screen: screen, titleRules: false)
        }
    }

    private let screens = [
        "",
        "❯ \n? for shortcuts",
        "✻ Thinking… (12s · esc to interrupt)\n────\n❯ \n────\n⏵⏵ accept edits on",
        "Do you want to proceed?\n❯ 1. Yes\n  2. No\nEsc to cancel",
        "› Implement the thing\n\n100% context left · ? for shortcuts",
        "• Working (5s • esc to interrupt)\n› ",
    ]
    private let titles = ["", "✳ Topic", "⠐ Topic", "⠂ Topic", "◐ Topic", "memterm ⠋ x", "Action Required", "plain"]

    /// The split evaluation gives the single-pass detector's answer for
    /// every agent, title and screen combination.
    func testSameAnswerAsTheDetectorForEveryInput() {
        var cache = makeCache()
        for kind in [AgentKind.claude, .codex, .gemini, .hermes] {
            for screen in screens {
                for title in titles {
                    XCTAssertEqual(cache.detect(pane: "p", kind: kind, title: title, screen: screen),
                                   AgentStatusDetector.detect(kind: kind, title: title, screen: screen),
                                   "\(kind) title=\(title) screen=\(screen)")
                }
            }
        }
    }

    /// Codex review: a spinner rotating in the title over a still screen
    /// re-evaluates no screen rule, and the title still moves the state.
    func testASpinningTitleOverAStillScreenEvaluatesTheScreenOnce() {
        var cache = makeCache()
        let screen = "❯ \n? for shortcuts"
        var states: Set<AgentState> = []
        for frame in ["⠋", "⠙", "⠹", "⠸", "✳", "⠼", "⠴"] {
            states.insert(cache.detect(pane: "p1", kind: .claude, title: "\(frame) Topic", screen: screen).state)
        }
        XCTAssertEqual(screenEvaluations, 1)
        XCTAssertTrue(states.contains(.working), "a braille title reads working")
        XCTAssertEqual(cache.detect(pane: "p1", kind: .claude, title: "✳ Topic", screen: screen),
                       AgentStatusDetector.detect(kind: .claude, title: "✳ Topic", screen: screen))
    }

    func testAScreenOrAgentChangeEvaluatesAgain() {
        var cache = makeCache()
        _ = cache.detect(pane: "p1", kind: .claude, title: "t", screen: "a")
        _ = cache.detect(pane: "p1", kind: .claude, title: "t", screen: "b")
        _ = cache.detect(pane: "p1", kind: .codex, title: "t", screen: "b")
        XCTAssertEqual(screenEvaluations, 3)
    }

    func testPanesAreCachedSeparatelyAndForgotten() {
        var cache = makeCache()
        _ = cache.detect(pane: "p1", kind: .claude, title: "t", screen: "s")
        _ = cache.detect(pane: "p2", kind: .claude, title: "t", screen: "s")
        _ = cache.detect(pane: "p1", kind: .claude, title: "u", screen: "s")
        XCTAssertEqual(screenEvaluations, 2)
        cache.retain(only: ["p2"])
        XCTAssertEqual(cache.count, 1)
        _ = cache.detect(pane: "p1", kind: .claude, title: "t", screen: "s")
        XCTAssertEqual(screenEvaluations, 3)
    }

    // MARK: Codex review 2026-12-27 §4: skip building the screen text

    /// The app builds a pane's screen text (up to rows × cols cells) only
    /// when its row fingerprint or grid size moved since the last pass.
    private var screenReads = 0
    private func screen(_ text: String) -> () -> String {
        { [unowned self] in self.screenReads += 1; return text }
    }
    private func key(_ fingerprint: Int, rows: Int = 50, cols: Int = 200) -> AgentDetectionCache.ScreenKey {
        AgentDetectionCache.ScreenKey(fingerprint: fingerprint, rows: rows, cols: cols)
    }

    func testAnUnchangedScreenKeyDoesNotReadTheScreen() {
        var cache = makeCache()
        let still = "❯ \n? for shortcuts"
        var states: Set<AgentState> = []
        for frame in ["⠋", "⠙", "✳", "⠹"] {
            states.insert(cache.detect(pane: "p1", kind: .claude, title: "\(frame) Topic",
                                       screenKey: key(7), screen: screen(still)).state)
        }
        XCTAssertEqual(screenReads, 1, "the screen was built once for an unchanged key")
        XCTAssertEqual(screenEvaluations, 1)
        XCTAssertTrue(states.contains(.working), "the title still moves the state")
        XCTAssertEqual(cache.detect(pane: "p1", kind: .claude, title: "✳ Topic", screenKey: key(7), screen: screen(still)),
                       AgentStatusDetector.detect(kind: .claude, title: "✳ Topic", screen: still))
    }

    /// Output, a resize or an agent change reads the screen again; text that
    /// came out identical still reuses the screen rules' answer.
    func testAMovedKeyOrAgentReadsTheScreenAgain() {
        var cache = makeCache()
        let text = "Do you want to proceed?\n❯ 1. Yes\n  2. No\nEsc to cancel"
        _ = cache.detect(pane: "p1", kind: .claude, title: "t", screenKey: key(1), screen: screen(text))
        _ = cache.detect(pane: "p1", kind: .claude, title: "t", screenKey: key(2), screen: screen(text))
        XCTAssertEqual(screenReads, 2)
        XCTAssertEqual(screenEvaluations, 1, "identical text reuses the rule answer")
        _ = cache.detect(pane: "p1", kind: .claude, title: "t", screenKey: key(2, rows: 40), screen: screen(text))
        XCTAssertEqual(screenReads, 3, "a resize reads again")
        let blocked = cache.detect(pane: "p1", kind: .codex, title: "t", screenKey: key(2, rows: 40), screen: screen(text))
        XCTAssertEqual(screenReads, 4, "another agent reads again")
        XCTAssertEqual(blocked, AgentStatusDetector.detect(kind: .codex, title: "t", screen: text))
        let changed = cache.detect(pane: "p1", kind: .codex, title: "t", screenKey: key(3, rows: 40),
                                   screen: screen("• Working (5s • esc to interrupt)\n› "))
        XCTAssertEqual(changed, AgentStatusDetector.detect(kind: .codex, title: "t",
                                                           screen: "• Working (5s • esc to interrupt)\n› "))
    }

    /// A change the signal could miss is still seen within a bounded number
    /// of passes.
    func testAStillKeyIsReadAgainAfterTheSafetyInterval() {
        var cache = makeCache()
        let every = AgentDetectionCache.screenRereadEvery
        for _ in 0..<(every * 2 + 1) {
            _ = cache.detect(pane: "p1", kind: .claude, title: "t", screenKey: key(1), screen: screen("a"))
        }
        XCTAssertEqual(screenReads, 3)
    }

    func testKeyedPanesAreSeparate() {
        var cache = makeCache()
        _ = cache.detect(pane: "p1", kind: .claude, title: "t", screenKey: key(1), screen: screen("s"))
        _ = cache.detect(pane: "p2", kind: .claude, title: "t", screenKey: key(1), screen: screen("s"))
        _ = cache.detect(pane: "p1", kind: .claude, title: "t", screenKey: key(1), screen: screen("s"))
        XCTAssertEqual(screenReads, 2)
        cache.retain(only: ["p2"])
        _ = cache.detect(pane: "p1", kind: .claude, title: "t", screenKey: key(1), screen: screen("s"))
        XCTAssertEqual(screenReads, 3)
    }
}
