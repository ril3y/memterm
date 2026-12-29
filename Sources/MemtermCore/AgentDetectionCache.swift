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
        /// The change signal the screen text was built under (nil: built by
        /// the unkeyed entry point, never reused without reading).
        var key: ScreenKey? = nil
        /// Passes that reused the text without reading the screen.
        var reuses = 0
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

    public struct ScreenKey: Equatable {
        /// Changes whenever the screen's content may have (the app hashes its
        /// rows' line identities and mutation generations).
        public var fingerprint: Int
        public var rows: Int
        public var cols: Int
        public init(fingerprint: Int, rows: Int, cols: Int) {
            self.fingerprint = fingerprint
            self.rows = rows
            self.cols = cols
        }
    }
    /// Belt and braces for a change the app's signal could miss: a still
    /// key is read again every Nth pass (~30 s at the 1 s tick).
    public static let screenRereadEvery = 30

    /// Codex review 2026-12-27 §4: building the screen text visits every
    /// cell (up to 300k per pass at 30 agents), so the app passes a cheap
    /// change signal: a fingerprint of its rows and the grid size. While
    /// that key and the agent are unchanged, `screen` is not called and the
    /// last answer's screen half is reused; a moved key reads the screen and
    /// still skips the rules when the text came out identical.
    public mutating func detect(pane: String, kind: AgentKind, title: String,
                                screenKey: ScreenKey, screen: () -> String) -> AgentDetection {
        let screenBest: Int?
        if var entry = entries[pane], entry.kind == kind, entry.key == screenKey,
           entry.reuses + 1 < Self.screenRereadEvery {
            entry.reuses += 1
            entries[pane] = entry
            screenBest = entry.screenBest
        } else {
            let text = screen()
            if let entry = entries[pane], entry.kind == kind, entry.screen == text {
                screenBest = entry.screenBest
            } else {
                screenBest = screenMatcher(kind, text)
            }
            entries[pane] = Entry(kind: kind, screen: text, screenBest: screenBest, key: screenKey)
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
