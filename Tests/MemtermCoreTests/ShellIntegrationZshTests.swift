import XCTest
@testable import MemtermCore

// End-to-end verification of the ZDOTDIR wrapper against REAL /bin/zsh,
// headlessly: a temp HOME + temp state dir, interactive login shells fed via
// piped stdin (preexec/precmd fire for those — empirically established
// before this design was wired in). Covers:
//   (a) the user's rc executes (marker env var),
//   (b) preexec appends commands to the pane's .hist file,
//   (c) a second shell with the same MEMTERM_PANE_ID sees them via fc -l,
//       seeded NEWEST (after global history),
//   (d) a shell without integration files / without MEMTERM vars still works,
//   (e) an oh-my-zsh-style rc with its own precmd()/preexec() coexists,
//   (f) startup overhead stays under the 50 ms budget.

final class ShellIntegrationZshTests: XCTestCase {

    private var root: URL!
    private var home: URL!
    private var integrationDir: URL!
    private var histDir: URL!
    private let zshPath = "/bin/zsh"

    override func setUpWithError() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: zshPath),
                          "no /bin/zsh on this machine")
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("memterm-zsh-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        integrationDir = root.appendingPathComponent("shell-integration")
        histDir = root.appendingPathComponent("history")
        for dir in [home, histDir] {
            try FileManager.default.createDirectory(at: dir!, withIntermediateDirectories: true)
        }
        XCTAssertTrue(ShellIntegration.install(into: integrationDir))
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func write(_ name: String, _ content: String) throws {
        try content.write(to: home.appendingPathComponent(name), atomically: true,
                          encoding: .utf8)
    }

    /// Runs an interactive login zsh (the way memterm spawns panes) with the
    /// wrapper env, feeding `input` on stdin. Returns combined stdout+stderr.
    @discardableResult
    private func runZsh(input: String, paneId: String? = "PANE-TEST",
                        zdotdir: String? = nil, timeout: TimeInterval = 15) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: zshPath)
        process.arguments = ["-l", "-i"]
        var env: [String: String] = [
            "HOME": home.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TERM": "xterm-256color",
            "SHELL": zshPath,
            // Real panes inherit the login locale; without one, zsh on the
            // CI runners (macos-15) prints multibyte history entries
            // meta-escaped and the unicode-entry assertion fails there.
            "LANG": "en_US.UTF-8",
        ]
        env["ZDOTDIR"] = zdotdir ?? integrationDir.path
        if let paneId {
            env["MEMTERM_PANE_ID"] = paneId
            env["MEMTERM_HIST_DIR"] = histDir.path
        }
        process.environment = env
        let stdin = Pipe(), out = Pipe()
        process.standardInput = stdin
        process.standardOutput = out
        process.standardError = out
        try process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        stdin.fileHandleForWriting.closeFile()
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            usleep(20_000)
        }
        if process.isRunning {
            process.terminate()
            XCTFail("zsh did not exit within \(timeout)s")
        }
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    private func histFile(_ paneId: String = "PANE-TEST") -> URL {
        ShellIntegration.histFileURL(dir: histDir, paneId: paneId)
    }

    // MARK: (a) user rc executes through the wrapper

    func testUserRcRunsWithMarkerAndZdotdirRestored() throws {
        try write(".zshenv", "export T_ZSHENV=1\n")
        try write(".zprofile", "export T_ZPROFILE=1\n")
        try write(".zshrc", "export T_ZSHRC=1\n")
        try write(".zlogin", "export T_ZLOGIN=1\n")
        let out = try runZsh(input: "echo \"MARK env=$T_ZSHENV,$T_ZPROFILE,$T_ZSHRC,$T_ZLOGIN zdot=<$ZDOTDIR>\"\nexit\n")
        XCTAssertTrue(out.contains("MARK env=1,1,1,1 zdot=<>"),
                      "user startup files did not all run / ZDOTDIR not restored: \(out)")
    }

    // MARK: (b) preexec appends to the pane's .hist

    func testCommandsLandInPaneHistFile() throws {
        try write(".zshrc", "HISTFILE=$HOME/.zsh_history\nHISTSIZE=1000\nSAVEHIST=1000\n")
        try runZsh(input: ": memterm-test-cmd-alpha\necho ran\nexit\n")
        let hist = try String(contentsOf: histFile(), encoding: .utf8)
        XCTAssertTrue(hist.contains(":0;: memterm-test-cmd-alpha"), "hist: \(hist)")
        XCTAssertTrue(hist.contains(":0;echo ran"), "hist: \(hist)")
        // Extended-history shape on every line.
        for line in hist.split(separator: "\n") {
            XCTAssertNotNil(line.range(of: #"^: \d+:0;"#, options: .regularExpression),
                            "malformed hist line: \(line)")
        }
        // 0600: the file is created by the shell, perms must still be tight.
        let perms = try FileManager.default.attributesOfItem(atPath: histFile().path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)
    }

    // MARK: (c) a second shell with the same pane id seeds it — newest

    func testSecondShellSeesPaneHistorySeededNewest() throws {
        try write(".zshrc", "HISTFILE=$HOME/.zsh_history\nHISTSIZE=1000\nSAVEHIST=1000\n")
        try write(".zsh_history", ": 1600000000:0;global-old-command\n")
        // Shell 1 records a command for this pane.
        try runZsh(input: ": pane-cmd-from-shell-one\nexit\n")
        // Shell 2, same pane id: fc -l must show the pane command, and it
        // must be NEWER than the global entry (↑ walks the tab's own
        // commands first).
        let out = try runZsh(input: "fc -l 1\nexit\n")
        guard let globalPos = out.range(of: "global-old-command"),
              let panePos = out.range(of: "pane-cmd-from-shell-one") else {
            return XCTFail("fc -l missing entries: \(out)")
        }
        XCTAssertTrue(globalPos.lowerBound < panePos.lowerBound,
                      "pane history must seed AFTER (newer than) global history: \(out)")
    }

    // MARK: (d) degradation — no integration files / not a memterm pane

    func testShellWorksWithoutIntegrationFiles() throws {
        try write(".zshrc", "export T_ZSHRC=1\n")
        // ZDOTDIR at a dir with no files at all: zsh loads nothing, works.
        let empty = root.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let out = try runZsh(input: "echo DEGRADED-OK\nexit\n", zdotdir: empty.path)
        XCTAssertTrue(out.contains("DEGRADED-OK"), out)
    }

    func testIntegrationFilesWithoutMemtermVarsAreInert() throws {
        try write(".zshrc", "export T_ZSHRC=1\n")
        let out = try runZsh(input: "echo INERT-$T_ZSHRC\nexit\n", paneId: nil)
        XCTAssertTrue(out.contains("INERT-1"), out)
        XCTAssertFalse(FileManager.default.fileExists(atPath: histFile().path),
                       "no pane id → no hist file")
    }

    func testBrokenUserRcDoesNotKillShellOrHooks() throws {
        try write(".zshrc", "this-command-does-not-exist-xyz\nsyntax error (((\n")
        let out = try runZsh(input: ": after-broken-rc\necho STILL-ALIVE\nexit\n")
        XCTAssertTrue(out.contains("STILL-ALIVE"), out)
        // Hooks installed AFTER the broken rc still captured the command.
        let hist = try String(contentsOf: histFile(), encoding: .utf8)
        XCTAssertTrue(hist.contains("after-broken-rc"), "hist: \(hist)")
    }

    // MARK: (e) oh-my-zsh / powerlevel10k-style coexistence

    func testOmzStyleRcWithOwnHooksCoexists() throws {
        try write(".zshrc", """
        # fake omz-style rc: own precmd/preexec functions, hook array use,
        # powerline-ish prompt.
        HISTFILE=$HOME/.zsh_history
        HISTSIZE=1000
        SAVEHIST=1000
        autoload -Uz add-zsh-hook
        autoload -Uz compinit && compinit -u -d "$HOME/.zcompdump"
        PROMPT='%F{blue}%n@%m%f %F{green}%~%f ❯ '
        precmd() { print -u2 "USER-PRECMD-RAN" }
        preexec() { print -u2 "USER-PREEXEC-RAN:$1" }
        _user_array_hook() { print -u2 "USER-ARRAY-HOOK-RAN" }
        add-zsh-hook precmd _user_array_hook
        """)
        let out = try runZsh(input: ": coexist-cmd\nexit\n")
        XCTAssertTrue(out.contains("USER-PRECMD-RAN"), "user precmd() lost: \(out)")
        XCTAssertTrue(out.contains("USER-PREEXEC-RAN:: coexist-cmd"), "user preexec() lost: \(out)")
        XCTAssertTrue(out.contains("USER-ARRAY-HOOK-RAN"), "user hook-array entry lost: \(out)")
        let hist = try String(contentsOf: histFile(), encoding: .utf8)
        XCTAssertTrue(hist.contains("coexist-cmd"), "memterm hook lost: \(hist)")
        // FR-5 bonus marks still emitted under the omz-style setup.
        XCTAssertTrue(out.contains("\u{1b}]133;A"), "OSC 133 A missing")
        XCTAssertTrue(out.contains("\u{1b}]133;C"), "OSC 133 C missing")
        XCTAssertTrue(out.contains("\u{1b}]7;file://"), "OSC 7 missing")
    }

    // MARK: stale mouse/focus reporting (founder bug 2026-11-30)

    /// A program that dies with mouse reporting on (an SSH drop mid-tmux)
    /// leaves every mouse move typed into the shell. memterm's own precmd
    /// prints the reset in the shell's output stream, right before its 133;A,
    /// so it is ordered with the output and comes only from this local shell.
    func testPrecmdResetsMouseAndFocusReportingBeforeThePromptMark() throws {
        try write(".zshrc", "PROMPT='%~ ❯ '\n")
        let out = try runZsh(input: ": one\nexit\n")
        XCTAssertTrue(out.contains(PromptModeReset.sequence + "\u{1b}]133;A"),
                      "reset immediately precedes every prompt mark: \(out.debugDescription.prefix(400))")
        let marks = out.components(separatedBy: "\u{1b}]133;A").count - 1
        let resets = out.components(separatedBy: PromptModeReset.sequence).count - 1
        XCTAssertGreaterThanOrEqual(marks, 2, "two prompts drawn")
        XCTAssertEqual(resets, marks, "one reset per prompt")
    }

    /// Mouse reports queued while a program hung (SSH stalled on a sleeping
    /// host) arrive after it exits; at the prompt zle discards SGR reports
    /// instead of typing `35;104;9M`. Bound in every stock keymap the user
    /// left unbound, after the user's rc (a later `bindkey -v` keeps it).
    func testZleDiscardsQueuedSgrMouseReportsInEveryKeymap() throws {
        try write(".zshrc", "bindkey -v\n")
        let out = try runZsh(input: "for km in emacs viins vicmd; do print -r -- \"$km=$(bindkey -M $km '^[[<')\"; done\nexit\n")
        for km in ["emacs", "viins", "vicmd"] {
            XCTAssertTrue(out.contains("\(km)=\"^[[<\" _memterm_drop_mouse_report"),
                          "\(km) keymap: \(out.debugDescription.suffix(300))")
        }
    }

    /// Codex hold 2026-11-30: a user's own binding for ESC[< wins.
    func testAnExplicitUserBindingForTheMousePrefixIsKept() throws {
        try write(".zshrc", "bindkey -M emacs '^[[<' backward-char\n")
        let out = try runZsh(input: "for km in emacs viins; do print -r -- \"$km=$(bindkey -M $km '^[[<')\"; done\nexit\n")
        XCTAssertTrue(out.contains("emacs=\"^[[<\" backward-char"), out.debugDescription.suffix(300).description)
        XCTAssertTrue(out.contains("viins=\"^[[<\" _memterm_drop_mouse_report"), out.debugDescription.suffix(300).description)
    }

    /// Codex hold 2026-11-30, reproduced in a real ZLE: the widget consumes
    /// ONLY a complete three-field SGR report; anything else stays input.
    func testZleDropsOnlyCompleteReportsAndKeepsTyping() throws {
        try write(".zshrc", "PROMPT='> '\n")
        let shell = try PtyZsh(env: zshEnv(), zsh: zshPath)
        defer { shell.stop() }
        try shell.waitForOutput("\u{1b}]133;A")
        func expect(_ name: String, _ body: String, file: StaticString = #filePath, line: UInt = #line) throws {
            let url = home.appendingPathComponent(name)
            try shell.waitForFile(url)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), body + "\n", file: file, line: line)
        }
        // A truncated report, then (after a pause) a command containing M.
        shell.send("\u{1b}[<35;")
        usleep(100_000)
        shell.send("print -r -- ordinaryMtail >| $HOME/o1\r")
        try expect("o1", "ordinaryMtail")
        // A truncated report immediately followed by typing.
        shell.send("\u{1b}[<35;print -r -- ordinaryMtail >| $HOME/o2\r")
        try expect("o2", "ordinaryMtail")
        // A truncated report, then a complete one, then typing.
        shell.send("\u{1b}[<35;\u{1b}[<35;10;5Mprint -r -- two >| $HOME/o3\r")
        try expect("o3", "two")
        // Back-to-back complete reports (press, release), then typing.
        shell.send("\u{1b}[<35;10;5M\u{1b}[<0;12;5mprint -r -- three >| $HOME/o4\r")
        try expect("o4", "three")
    }

    private func zshEnv() -> [String: String] {
        ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "xterm-256color",
         "SHELL": zshPath, "LANG": "en_US.UTF-8", "ZDOTDIR": integrationDir.path,
         "MEMTERM_PANE_ID": "PANE-PTY", "MEMTERM_HIST_DIR": histDir.path]
    }

    // MARK: /etc/zshrc HISTFILE hijack repair (wrapper v2)

    /// Whether this machine's /etc/zshrc applies the stock macOS default
    /// (HISTFILE=${ZDOTDIR:-$HOME}/.zsh_history) that the wrapper must undo.
    private var etcZshrcSetsHistfile: Bool {
        (try? String(contentsOf: URL(fileURLWithPath: "/etc/zshrc"),
                     encoding: .utf8))?.contains("HISTFILE=${ZDOTDIR") ?? false
    }

    func testGlobalHistfileNotHijackedIntoIntegrationDir() throws {
        try XCTSkipUnless(etcZshrcSetsHistfile, "/etc/zshrc has no ZDOTDIR HISTFILE default")
        // No user rc files at all — the default macOS setup, where HISTFILE
        // comes solely from /etc/zshrc. (Also hostile-rc matrix case (d):
        // shell must come up with no rc files, hooks alive.)
        let out = try runZsh(input: ": no-rc-cmd\necho \"HF=<$HISTFILE>\"\nexit\n")
        XCTAssertTrue(out.contains("HF=<\(home.path)/.zsh_history>"),
                      "HISTFILE not repaired to the user's own: \(out)")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: integrationDir.appendingPathComponent(".zsh_history").path),
            "global history leaked into the integration dir")
        // Hooks alive with no rc files: the command landed in the pane file.
        let hist = try String(contentsOf: histFile(), encoding: .utf8)
        XCTAssertTrue(hist.contains("no-rc-cmd"), "hist: \(hist)")
        // ...and the user's real global history file gained the session.
        let global = (try? String(contentsOf: home.appendingPathComponent(".zsh_history"),
                                  encoding: .utf8)) ?? ""
        XCTAssertTrue(global.contains("no-rc-cmd"),
                      "session not saved to the user's global history: \(global)")
    }

    func testOmzConditionalHistfileGetsRepairedValue() throws {
        try XCTSkipUnless(etcZshrcSetsHistfile, "/etc/zshrc has no ZDOTDIR HISTFILE default")
        // The founder shape: oh-my-zsh sets HISTFILE only when it is UNSET —
        // /etc/zshrc's ZDOTDIR-based value used to survive that and hijack
        // global history into the state dir.
        try write(".zshrc", "[[ -z \"$HISTFILE\" ]] && HISTFILE=\"$HOME/.zsh_history\"\n")
        let out = try runZsh(input: "echo \"HF=<$HISTFILE>\"\nexit\n")
        XCTAssertTrue(out.contains("HF=<\(home.path)/.zsh_history>"),
                      "omz-conditional setup still hijacked: \(out)")
    }

    func testUserSetHistfileWinsOverRepair() throws {
        try write(".zshrc", "HISTFILE=$HOME/.custom_history\nHISTSIZE=50\nSAVEHIST=50\n")
        let out = try runZsh(input: "echo \"HF=<$HISTFILE>\"\nexit\n")
        XCTAssertTrue(out.contains("HF=<\(home.path)/.custom_history>"),
                      "user's explicit HISTFILE was not honored: \(out)")
    }

    // MARK: seed-time injection safety (fc -R only LOADS, never runs)

    func testMaliciousHistoryLinesNeverExecuteAtSeedTime() throws {
        try write(".zshrc", "HISTFILE=$HOME/.zsh_history\nHISTSIZE=1000\nSAVEHIST=1000\n")
        let bomb = home.appendingPathComponent("EXPLODED").path
        // Hostile pane file, as an attacker with state-dir access could leave
        // it: command substitution, backticks, quotes, %, unicode, a line
        // that is not even extended-history shaped.
        let hostile = """
        : 1700000000:0;touch \(bomb)-plain
        : 1700000001:0;$(touch \(bomb)-subst)
        : 1700000002:0;`touch \(bomb)-tick`
        : 1700000003:0;echo "100%" 'q' ünïcode-漢字
        touch \(bomb)-bare
        """
        try (hostile + "\n").write(to: histFile(), atomically: true, encoding: .utf8)
        let out = try runZsh(input: "echo SEED-ALIVE\nfc -l 1\nexit\n")
        XCTAssertTrue(out.contains("SEED-ALIVE"), "shell died seeding hostile file: \(out)")
        for suffix in ["-plain", "-subst", "-tick", "-bare"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: bomb + suffix),
                           "fc -R EXECUTED a history line (\(suffix))")
        }
        // The entries are recallable text (that is the feature)...
        XCTAssertTrue(out.contains("ünïcode-漢字"), "unicode entry lost: \(out)")
        // ...and the file itself was not corrupted by the seed.
        let after = try String(contentsOf: histFile(), encoding: .utf8)
        XCTAssertTrue(after.hasPrefix(": 1700000000:0;touch"), "pane file corrupted: \(after)")
    }

    func testTypedSpecialCharactersRoundTripThroughPreexec() throws {
        try write(".zshrc", "HISTFILE=$HOME/.zsh_history\nHISTSIZE=1000\nSAVEHIST=1000\n")
        // Typed via the REAL preexec path: quoting keeps the payloads inert
        // in shell 1; the recorded line must carry them verbatim, one line
        // per command, including a multi-line command flattened.
        let cmd = ": 'q1' \"q2\" '$(not-run)' '`not-run`' '100%' 'ünïcode-漢字'"
        try runZsh(input: cmd + "\necho 'l1\nl2'\nexit\n")
        let hist = try String(contentsOf: histFile(), encoding: .utf8)
        XCTAssertTrue(hist.contains(";\(cmd)"), "special chars mangled: \(hist)")
        XCTAssertTrue(hist.contains(";echo 'l1 l2'"), "newline not flattened: \(hist)")
        for line in hist.split(separator: "\n") {
            XCTAssertNotNil(line.range(of: #"^: \d+:0;"#, options: .regularExpression),
                            "malformed line: \(line)")
        }
    }

    // MARK: start-of-shell trim

    func testOversizedHistFileIsTrimmedAtShellStart() throws {
        try write(".zshrc", "")
        var big = ""
        for i in 0..<2500 { big += ": 1700000000:0;cmd-\(i)\n" }
        try big.write(to: histFile(), atomically: true, encoding: .utf8)
        try runZsh(input: "exit\n")
        let lines = try String(contentsOf: histFile(), encoding: .utf8)
            .split(separator: "\n")
        // 1000 kept + the 'exit' just typed.
        XCTAssertEqual(lines.count, 1001, "trim did not run")
        XCTAssertTrue(lines.first!.contains("cmd-1500"), "wrong lines kept: \(lines.first!)")
        // v3 freeze-before-trim (amended FR-56): the 1500 head lines ROLLED
        // into the sidecar instead of being discarded — real zsh, real roll.
        let sidecar = URL(fileURLWithPath: histFile().path + ".trimmed")
        let rolled = try String(contentsOf: sidecar, encoding: .utf8)
            .split(separator: "\n")
        XCTAssertEqual(rolled.count, 1500, "trimmed lines must roll, not vanish")
        XCTAssertTrue(rolled.first!.contains("cmd-0"), "sidecar wrong head: \(rolled.first!)")
        XCTAssertTrue(rolled.last!.contains("cmd-1499"), "sidecar wrong tail: \(rolled.last!)")
        let perms = try XCTUnwrap(try FileManager.default.attributesOfItem(
            atPath: sidecar.path)[.posixPermissions] as? Int)
        XCTAssertEqual(perms & 0o777, 0o600, "sidecar must be 0600 (NFR-10)")
        // A SECOND oversize start appends to the same sidecar (>>|), never
        // truncates what an earlier roll saved.
        var again = ""
        for i in 2500..<5100 { again += ": 1700000000:0;cmd-\(i)\n" }
        try again.write(to: histFile(), atomically: true, encoding: .utf8)
        try runZsh(input: "exit\n")
        let rolled2 = try String(contentsOf: sidecar, encoding: .utf8)
            .split(separator: "\n")
        XCTAssertEqual(rolled2.count, 1500 + 1600, "second roll must append")
        XCTAssertTrue(rolled2.first!.contains("cmd-0"))
    }

    // MARK: (f) startup overhead < 50 ms

    func testStartupOverheadUnderBudget() throws {
        try write(".zshrc", "HISTFILE=$HOME/.zsh_history\nHISTSIZE=1000\nSAVEHIST=1000\n")
        func medianStartup(zdotdir: String?, paneId: String?) throws -> TimeInterval {
            var samples: [TimeInterval] = []
            for _ in 0..<5 {
                let t0 = Date()
                try runZsh(input: "exit\n", paneId: paneId, zdotdir: zdotdir)
                samples.append(Date().timeIntervalSince(t0))
            }
            return samples.sorted()[samples.count / 2]
        }
        _ = try medianStartup(zdotdir: home.path, paneId: nil)  // warm caches
        let bare = try medianStartup(zdotdir: home.path, paneId: nil)
        let wrapped = try medianStartup(zdotdir: nil, paneId: "PANE-TIMING")
        let delta = wrapped - bare
        print("shell-integration startup overhead: bare=\(Int(bare * 1000))ms wrapped=\(Int(wrapped * 1000))ms delta=\(Int(delta * 1000))ms")
        // 50 ms is the product budget on a developer Mac. Shared CI runners
        // (GitHub Actions) jitter well past it — a 64 ms reading failed the
        // v0.1.71 release build — so there the gate only catches gross
        // regressions.
        let onCI = ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true"
        let budget = onCI ? 0.250 : 0.050
        XCTAssertLessThan(delta, budget,
                          "integration adds \(Int(delta * 1000))ms (budget \(Int(budget * 1000))ms\(onCI ? " on CI" : ""))")
    }

    /// Restore All (Codex review 2026-12-13): the in-shell widget runs the
    /// resume command only on an empty line; a line prefilled by a
    /// zle-line-init hook or partly typed is left untouched. Real zsh on a pty.
    func testRestoreWidgetRunsOnlyOnAnEmptyLine() throws {
        let python = ["/usr/bin/python3", "/opt/homebrew/bin/python3"].first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let python else { throw XCTSkip("no python3") }
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/restore_widget_checks.py").path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-u", script, integrationDir.path]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = out
        // Read as it arrives and stop when python exits, not at end of file:
        // every zsh the script starts inherits this pipe, so one that
        // outlives it would hold the pipe open and hang the whole suite
        // (seen in CI on 2026-12-29: the release job hit its 40 min limit).
        let collected = CollectedOutput()
        out.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { collected.append(chunk) }
        }
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        // The script dumps its stack and exits after 60 s (faulthandler).
        if exited.wait(timeout: .now() + 90) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            _ = exited.wait(timeout: .now() + 5)
            out.fileHandleForReading.readabilityHandler = nil
            return XCTFail("restore widget checks did not finish in 90 s:\n\(collected.text)")
        }
        Thread.sleep(forTimeInterval: 0.3)  // the last bytes python wrote
        out.fileHandleForReading.readabilityHandler = nil
        let output = collected.text
        XCTAssertEqual(process.terminationStatus, 0, output)
        XCTAssertTrue(output.contains("ALL PASS"), output)
    }
}

/// A real interactive zsh on a PTY, so ZLE runs (piped stdin has no ZLE).
private final class PtyZsh {
    private let process = Process()
    private let master: Int32
    private var output = Data()

    init(env: [String: String], zsh: String) throws {
        var m: Int32 = -1, s: Int32 = -1
        guard openpty(&m, &s, nil, nil, nil) == 0 else { throw NSError(domain: "pty", code: Int(errno)) }
        master = m
        _ = fcntl(m, F_SETFL, fcntl(m, F_GETFL) | O_NONBLOCK)
        let slave = FileHandle(fileDescriptor: s, closeOnDealloc: true)
        process.executableURL = URL(fileURLWithPath: zsh)
        process.arguments = ["-l", "-i"]
        process.environment = env
        process.standardInput = slave
        process.standardOutput = slave
        process.standardError = slave
        try process.run()
    }

    func send(_ text: String) {
        let bytes = Array(text.utf8)
        _ = bytes.withUnsafeBytes { write(master, $0.baseAddress, $0.count) }
    }

    private func drain() {
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(master, &buf, buf.count)
            if n <= 0 { return }
            output.append(contentsOf: buf[0..<n])
        }
    }

    func waitForOutput(_ marker: String, timeout: TimeInterval = 10) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            drain()
            if String(decoding: output, as: UTF8.self).contains(marker) { return }
            usleep(20_000)
        }
        throw NSError(domain: "pty", code: 1, userInfo: [NSLocalizedDescriptionKey:
            "no \(marker.debugDescription) in \(String(decoding: output, as: UTF8.self).debugDescription.suffix(400))"])
    }

    func waitForFile(_ url: URL, timeout: TimeInterval = 5) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            drain()
            if let text = try? String(contentsOf: url, encoding: .utf8), text.hasSuffix("\n") { return }
            usleep(20_000)
        }
        throw NSError(domain: "pty", code: 2, userInfo: [NSLocalizedDescriptionKey:
            "\(url.lastPathComponent) never written; screen: \(String(decoding: output, as: UTF8.self).debugDescription.suffix(600))"])
    }

    func stop() {
        send("exit\r")
        let deadline = Date().addingTimeInterval(3)
        while process.isRunning && Date() < deadline { drain(); usleep(20_000) }
        if process.isRunning { process.terminate() }
        close(master)
    }
}

/// Pipe output gathered on a background handler.
private final class CollectedOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ chunk: Data) { lock.lock(); data.append(chunk); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}
