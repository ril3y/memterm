import Foundation

/// Founder bug 2026-12-07: an agent running on a host (a Hosts tab or a plain
/// ssh tab) is invisible to process capture, since the local process is ssh.
/// This recognizes Claude Code and Codex from what reaches the terminal: the
/// title an agent sets, and its UI at the bottom of the screen. Both signals
/// must be current, so a title left behind after the agent exits (remote
/// shells often never reset it) or a footer scrolled away is not an agent.
/// Read-only: it only feeds the status display (FR-61); nothing is run.
public enum RemoteAgentGuess {
    /// How many trailing non-empty lines count as "the agent's UI is up".
    static let window = 6

    public static func kind(title: String, screen: String) -> AgentKind? {
        let tail = screen.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(window)
        guard !tail.isEmpty else { return nil }
        // Hermes first: its prompt box looks like Claude's.
        if tail.contains(where: hermesFooter) { return .hermes }
        if claudeTitle(title), tail.contains(where: claudeChrome) { return .claude }
        if tail.contains(where: codexFooter)
            || (tail.contains { $0.hasPrefix("› ") } && tail.contains(where: codexHint)) { return .codex }
        return nil
    }

    /// Claude Code titles: "✳ <topic>" idle, a braille or ◐◑◒◓ spinner while
    /// working (the same prefixes AgentRules' claude title rules read).
    static func claudeTitle(_ title: String) -> Bool {
        guard let first = title.unicodeScalars.first,
              title.unicodeScalars.dropFirst().first == " " else { return false }
        return first.value == 0x2733 || (0x2800...0x28FF).contains(first.value)
            || (0x25D0...0x25D3).contains(first.value)
    }

    /// The prompt box rules, the ❯ input line, or the footer hints.
    static func claudeChrome(_ line: String) -> Bool {
        line.hasPrefix("────") || line.hasPrefix("❯") || line.hasPrefix("╭─") || line.hasPrefix("╰─")
            || line.contains("? for shortcuts") || line.contains("esc to interrupt")
            || line.hasPrefix("⏵⏵") || line.hasPrefix("⏸")
    }

    /// Hermes Agent's status line: "☤ <model> · ctx … / commands · @ files · ! shell".
    static func hermesFooter(_ line: String) -> Bool {
        line.hasPrefix("☤ ") || line.contains("/ commands · @ files")
    }

    /// Codex hints shown with its › prompt: the footer, or the working line.
    static func codexHint(_ line: String) -> Bool {
        line.contains("? for shortcuts") || line.contains("for agents")
            || line.contains("esc to interrupt)")
    }

    /// Codex's older footer: "100% context left · ? for shortcuts".
    static func codexFooter(_ line: String) -> Bool {
        line.range(of: #"^\d{1,3}% context left"#, options: .regularExpression) != nil
    }
}

extension RemoteAgentGuess {
    /// What ⌘R types to bring a remembered remote agent back (never run:
    /// the person presses Enter). Pickers where the agent can't know which
    /// session from a fresh shell; Hermes' --continue restores its own cwd.
    public static func resumeCommand(for kind: AgentKind) -> String? {
        switch kind {
        case .hermes: return "hermes --continue"
        case .codex: return "codex resume"
        case .claude: return "claude --resume"
        case .gemini: return nil  // resume flag not verified
        }
    }
}

/// Which agent a Hosts pane is running, as journaled. A sighting records it
/// at once; it is forgotten only when the pane is connected and several polls
/// in a row show no agent, never while disconnected (a dropped link is when
/// the record matters most).
public struct HostAgentMemory: Equatable {
    public enum Change: Equatable { case record(AgentKind?) }

    public private(set) var recorded: AgentKind?
    private var misses = 0
    static let missesToForget = 3

    public init(recorded: AgentKind?) { self.recorded = recorded }

    public mutating func observe(seen: AgentKind?, connected: Bool) -> Change? {
        if let seen {
            misses = 0
            guard seen != recorded else { return nil }
            recorded = seen
            return .record(seen)
        }
        guard connected, recorded != nil else { return nil }
        misses += 1
        guard misses >= Self.missesToForget else { return nil }
        misses = 0
        recorded = nil
        return .record(nil)
    }
}
