import Foundation

/// Founder report 2026-12-16 ("memterm is lagging"): the 1 s agent tick ran
/// every rule over every agent pane's screen even when nothing had changed
/// (most of the tick's main-thread time). Screen rules are a pure function
/// of (agent, screen), so their winner is reused per pane while the screen
/// is unchanged. Title rules run every time: they are cheap, and agents
/// animate a spinner in the title (Codex review: keying the whole answer on
/// the title missed on every frame). The answer is exactly
/// AgentStatusDetector.detect's.
public struct AgentDetectionCache {
    /// The screen half: the winning screen rule's index, or nil.
    public typealias ScreenMatcher = (AgentKind, String) -> Int?

    private struct Entry {
        let kind: AgentKind
        let screen: String
        let screenBest: Int?
    }

    private let screenMatcher: ScreenMatcher
    private var entries: [String: Entry] = [:]

    public init(screenMatcher: @escaping ScreenMatcher = {
        AgentStatusDetector.bestRuleIndex(kind: $0, title: "", screen: $1, titleRules: false)
    }) {
        self.screenMatcher = screenMatcher
    }

    public mutating func detect(pane: String, kind: AgentKind, title: String, screen: String) -> AgentDetection {
        let screenBest: Int?
        if let entry = entries[pane], entry.kind == kind, entry.screen == screen {
            screenBest = entry.screenBest
        } else {
            screenBest = screenMatcher(kind, screen)
            entries[pane] = Entry(kind: kind, screen: screen, screenBest: screenBest)
        }
        let titleBest = AgentStatusDetector.bestRuleIndex(kind: kind, title: title, screen: "", titleRules: true)
        return AgentStatusDetector.detection(kind: kind, titleBest: titleBest, screenBest: screenBest)
    }

    /// Drops panes that no longer exist or no longer run an agent.
    public mutating func retain(only panes: Set<String>) {
        entries = entries.filter { panes.contains($0.key) }
    }

    public var count: Int { entries.count }
}
