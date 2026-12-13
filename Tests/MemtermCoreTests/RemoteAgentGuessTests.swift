import XCTest
@testable import MemtermCore

/// Founder bug 2026-12-07: agents running on a host (Hosts tabs, plain ssh)
/// never appeared in the Agents list, because the local process is ssh.
final class RemoteAgentGuessTests: XCTestCase {
    private let claudeScreen = """
    ⏺ Done. The tests pass.

    ────────────────────────────────────────────────────────────
    ❯
    ────────────────────────────────────────────────────────────
      ? for shortcuts
    """

    func testClaudeIdleTitleAndPromptBox() {
        XCTAssertEqual(RemoteAgentGuess.kind(title: "✳ Fix the build", screen: claudeScreen), .claude)
    }

    func testClaudeWorkingSpinnerTitle() {
        XCTAssertEqual(RemoteAgentGuess.kind(title: "⠂ Fix the build", screen: claudeScreen), .claude)
    }

    func testStaleClaudeTitleOverAShellIsNotAnAgent() {
        // Claude exited; the remote shell never reset the title.
        let shell = """
        ril3y@snowcrash:~$ ls
        notes.txt  src
        ril3y@snowcrash:~$
        """
        XCTAssertNil(RemoteAgentGuess.kind(title: "✳ Fix the build", screen: shell))
    }

    func testPlainShellTitleIsNotAnAgent() {
        XCTAssertNil(RemoteAgentGuess.kind(title: "ril3y@snowcrash: ~", screen: claudeScreen))
    }

    func testCodexFooter() {
        let codex = """
        • Ran swift build
          └ Build complete!

        › Ask Codex to do anything

          100% context left · ? for shortcuts
        """
        XCTAssertEqual(RemoteAgentGuess.kind(title: "snowcrash", screen: codex), .codex)
    }

    func testCodexFooterScrolledAwayIsNotAnAgent() {
        var lines = ["  87% context left"]
        lines += (0..<20).map { "line \($0)" }
        lines.append("ril3y@snowcrash:~$ ")
        XCTAssertNil(RemoteAgentGuess.kind(title: "snowcrash", screen: lines.joined(separator: "\n")))
    }

    /// Codex as seen on zeus (founder report 2026-12-07): no context-left
    /// line, a › prompt and the agents/shortcuts footer.
    func testCodexPromptAndShortcutsFooter() {
        let codex = """
        › Ask Codex to do anything

          GPT-6-Astra medium · ~
          ← for agents · ? for shortcuts
        """
        XCTAssertEqual(RemoteAgentGuess.kind(title: "zeus", screen: codex), .codex)
    }

    func testCodexWorking() {
        let codex = """
        • Working (12s • esc to interrupt)

        › Summarize recent commits
        """
        XCTAssertEqual(RemoteAgentGuess.kind(title: "zeus", screen: codex), .codex)
    }

    func testShellPromptWithChevronIsNotCodex() {
        XCTAssertNil(RemoteAgentGuess.kind(title: "zeus", screen: "› ls\nfoo\n› "))
    }

    /// Hermes Agent as seen on zeus.
    func testHermesFooter() {
        let hermes = """
        Welcome to Hermes Agent! Type your message or /help for commands.

        ──────────────────────────────────────────────
        ❯ What changed in this repo recently?
        ──────────────────────────────────────────────
         ☤ qwen3.8-flash · ctx -- · [░░░░░░░░░░] -- · 18s · ⏲ 0s · /fast-pool/home-ril3y        / commands · @ files · ! shell
        """
        XCTAssertEqual(RemoteAgentGuess.kind(title: "hermes", screen: hermes), .hermes)
        // Even under a Claude-looking title, the Hermes footer wins.
        XCTAssertEqual(RemoteAgentGuess.kind(title: "✳ hermes", screen: hermes), .hermes)
    }

    func testEmptyScreen() {
        XCTAssertNil(RemoteAgentGuess.kind(title: "", screen: ""))
    }
}

/// Founder bug 2026-12-07: a Hosts tab reconnected after relaunch but did not
/// bring its agent back. Which agent a Hosts pane ran is remembered, and its
/// resume command is offered (typed by ⌘R, never run).
final class HostAgentMemoryTests: XCTestCase {
    func testResumeCommands() {
        XCTAssertEqual(RemoteAgentGuess.resumeCommand(for: .hermes), "hermes --continue")
        XCTAssertEqual(RemoteAgentGuess.resumeCommand(for: .codex), "codex resume")
        XCTAssertEqual(RemoteAgentGuess.resumeCommand(for: .claude), "claude --resume")
        XCTAssertNil(RemoteAgentGuess.resumeCommand(for: .gemini))
    }

    func testRecordsAnAgentOnce() {
        var memory = HostAgentMemory(recorded: nil)
        XCTAssertEqual(memory.observe(seen: .hermes, connected: true), .record(.hermes))
        XCTAssertNil(memory.observe(seen: .hermes, connected: true))
    }

    func testDisconnectNeverForgets() {
        // A dropped link is exactly when the record matters.
        var memory = HostAgentMemory(recorded: .hermes)
        for _ in 0..<10 { XCTAssertNil(memory.observe(seen: nil, connected: false)) }
        XCTAssertEqual(memory.recorded, .hermes)
    }

    func testForgetsOnlyAfterSeveralConnectedMisses() {
        var memory = HostAgentMemory(recorded: .codex)
        XCTAssertNil(memory.observe(seen: nil, connected: true))
        XCTAssertNil(memory.observe(seen: .codex, connected: true))  // a flicker resets the count
        XCTAssertNil(memory.observe(seen: nil, connected: true))
        XCTAssertNil(memory.observe(seen: nil, connected: true))
        XCTAssertEqual(memory.observe(seen: nil, connected: true), .record(nil))
        XCTAssertNil(memory.recorded)
    }

    func testSwitchingAgentsRecordsTheNewOne() {
        var memory = HostAgentMemory(recorded: .claude)
        XCTAssertEqual(memory.observe(seen: .codex, connected: true), .record(.codex))
    }
}

final class HermesStatusTests: XCTestCase {
    /// Seen on zeus (founder paste 2026-12-07).
    func testWorkingWhileATurnRuns() {
        let screen = """
        ── ⠧   Preparing execute_code… · 2m · ↓ 700 tok ──────────────
        ☤ ❯ type to redirect this turn · Tab queues it for after
        ──────────────────────────────────────────────────────────────
         ☤ qwen3.8-flash · 17K/65.5K pinned · [███░░░░░░░] 26% · ◷ 13.9s · 2m
        """
        XCTAssertEqual(AgentStatusDetector.detect(kind: .hermes, title: "", screen: screen).state, .working)
        XCTAssertEqual(RemoteAgentGuess.kind(title: "", screen: screen), .hermes)
    }

    func testIdleAtItsPrompt() {
        let screen = """
        ──────────────────────────────────────────────────────────────
        ❯ What changed in this repo recently?
        ──────────────────────────────────────────────────────────────
         ☤ qwen3.8-flash · ctx -- · 18s · ⏲ 0s        / commands · @ files · ! shell
        """
        let detection = AgentStatusDetector.detect(kind: .hermes, title: "", screen: screen)
        XCTAssertEqual(detection.state, .idle)
        XCTAssertTrue(detection.visibleIdle)
    }
}
