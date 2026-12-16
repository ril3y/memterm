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
}
