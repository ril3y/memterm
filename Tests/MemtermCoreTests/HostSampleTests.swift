import XCTest
@testable import MemtermCore

/// FR-68/70: the helper's `sample` against fixture /proc trees (Linux and
/// BusyBox shape), then Adapters' remote attribution from those facts.
final class HostSampleTests: XCTestCase {
    private var tempDir: URL!
    private var helper: URL!
    private var proc: URL!
    private let codexId = "0194b528-4103-7777-8011-321bb813f023"
    private let claudeId = "7d3c1f6e-2a4b-4c8d-9e0f-1a2b3c4d5e6f"

    override func setUpWithError() throws {
        let tmp = FileManager.default.temporaryDirectory.path
        let base = URL(fileURLWithPath: realpath(tmp, nil).map { p in defer { free(p) }; return String(cString: p) } ?? tmp)
        tempDir = base.appendingPathComponent("memterm-sample-\(UUID().uuidString)")
        proc = tempDir.appendingPathComponent("proc")
        try FileManager.default.createDirectory(at: proc, withIntermediateDirectories: true)
        helper = tempDir.appendingPathComponent("helper.sh")
        try HostHelperScript.source.write(to: helper, atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: fixture

    private let uid = String(getuid())
    private let tty = "34816"

    /// A /proc/<pid> entry. `stat` follows the kernel layout; fields after
    /// "(comm)": state ppid pgrp session tty_nr tpgid ... starttime is the
    /// 22nd field overall.
    private func process(_ pid: Int, comm: String, ppid: Int, pgrp: Int, tpgid: Int, start: Int,
                         cwd: String? = nil, exe: String? = nil, argv: [String] = [], environ: [String] = [],
                         fds: [String] = [], owner: String? = nil, uidLine: String? = nil, ttyNr: String? = nil) throws {
        let dir = proc.appendingPathComponent(String(pid))
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("fd"), withIntermediateDirectories: true)
        try writeStat(pid, comm: comm, ppid: ppid, pgrp: pgrp, tpgid: tpgid, start: start, ttyNr: ttyNr ?? tty)
        let o = owner ?? uid
        try "Name:\t\(comm)\n\(uidLine ?? "Uid:\t\(o)\t\(o)\t\(o)\t\(o)")\n"
            .write(to: dir.appendingPathComponent("status"), atomically: true, encoding: .utf8)
        if let cwd { try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("cwd").path, withDestinationPath: cwd) }
        if let exe { try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("exe").path, withDestinationPath: exe) }
        try Data(argv.map { $0 + "\0" }.joined().utf8).write(to: dir.appendingPathComponent("cmdline"))
        try Data(environ.map { $0 + "\0" }.joined().utf8).write(to: dir.appendingPathComponent("environ"))
        for (i, target) in fds.enumerated() {
            try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("fd/\(i + 3)").path,
                                                       withDestinationPath: target)
        }
    }

    private func writeStat(_ pid: Int, comm: String, ppid: Int, pgrp: Int, tpgid: Int, start: Int, ttyNr: String) throws {
        var fields = ["S", String(ppid), String(pgrp), String(pgrp), ttyNr, String(tpgid)]
        fields += Array(repeating: "0", count: 13)   // flags … itrealvalue
        fields.append(String(start))                  // starttime (field 22)
        fields += Array(repeating: "0", count: 30)
        try "\(pid) (\(comm)) \(fields.joined(separator: " "))\n"
            .write(to: proc.appendingPathComponent("\(pid)/stat"), atomically: true, encoding: .utf8)
    }

    /// btime for start-epoch math: start ticks / 100 + btime.
    private func bootTime(_ btime: Int) throws {
        try "cpu  1 2 3\nbtime \(btime)\nprocesses 9\n".write(to: proc.appendingPathComponent("stat"),
                                                              atomically: true, encoding: .utf8)
    }

    private func runSample(pid: Int, start: String, shell: String = "/bin/dash", home: String = "/root",
                           path: String = "/usr/bin:/bin:/usr/sbin:/sbin") throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = [helper.path]
        p.environment = ["PATH": path, "HOME": home, "MTH_PROC": proc.path]
        let i = Pipe(), o = Pipe()
        p.standardInput = i
        p.standardOutput = o
        p.standardError = FileHandle.nullDevice
        try p.run()
        i.fileHandleForWriting.write(try HostHelperRequest(op: "sample", fields: [("pid", String(pid)), ("start", start)]).encode())
        try i.fileHandleForWriting.close()
        let out = o.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return out
    }

    private func sample(pid: Int, start: String, shell: String = "/bin/dash", home: String = "/root",
                        path: String = "/usr/bin:/bin:/usr/sbin:/sbin") throws -> HostHelperResponse {
        try HostHelperResponse.parse(try runSample(pid: pid, start: start, shell: shell, home: home, path: path))
    }

    /// A stand-in readlink that runs `mutation` (a shell snippet) once, the
    /// first time it is asked about `trigger`, then behaves normally.
    private func mutatingReadlink(trigger: String, mutation: String) throws -> String {
        let bin = tempDir.appendingPathComponent("mutbin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let flag = tempDir.appendingPathComponent("mutated").path
        let tool = bin.appendingPathComponent("readlink")
        try """
        #!/bin/sh
        if [ "$1" = "\(trigger)" ] && [ ! -e "\(flag)" ]; then : > "\(flag)"; \(mutation); fi
        exec /usr/bin/readlink "$@"

        """.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        return bin.path + ":/usr/bin:/bin:/usr/sbin:/sbin"
    }

    private var rollout: String { "/share/codex/sessions/2026/12/04/rollout-2026-12-04T10-00-00-\(codexId).jsonl" }

    // MARK: helper sample

    func testSampleReportsTheForegroundCodexWithoutArgumentsOrForeignEnvironment() throws {
        try process(1000, comm: "sh", ppid: 1, pgrp: 1000, tpgid: 2000, start: 5000, cwd: "/share/work/proj")
        try process(2000, comm: "codex", ppid: 1000, pgrp: 2000, tpgid: 2000, start: 6000,
                    cwd: "/share/work/proj", exe: "/usr/local/bin/codex",
                    argv: ["codex", "--api-key", "secret-flag-value"],
                    environ: ["HOME=/root", "NOTE=line one\nCODEX_HOME=/spoofed", "CODEX_HOME=/share/codex",
                              "OPENAI_API_KEY=sk-should-never-leave"],
                    fds: ["/dev/pts/0", rollout, "/etc/passwd"])
        // A background job of the same shell is not sampled.
        try process(2500, comm: "sleep", ppid: 1000, pgrp: 2500, tpgid: 2000, start: 6100, cwd: "/tmp")
        for shell in ["/bin/dash", "/bin/sh"] {
            let raw = try runSample(pid: 1000, start: "5000", shell: shell)
            let text = String(decoding: raw, as: UTF8.self)
            for secret in ["secret-flag-value", "--api-key", "sk-should-never-leave", "/spoofed", "line one", "/etc/passwd"] {
                XCTAssertFalse(text.contains(secret), "\(secret) left the host (\(shell))")
            }
            let s = try HostSample.from(try HostHelperResponse.parse(raw))
            XCTAssertEqual(s.shellCwd, "/share/work/proj", shell)
            XCTAssertEqual(s.shellTty, tty)
            XCTAssertEqual(s.foregroundGroup, "2000")
            XCTAssertEqual(s.members.map(\.pid), ["2000"])
            let m = try XCTUnwrap(s.members.first)
            XCTAssertEqual(m.entry, "codex")
            XCTAssertEqual(m.files, [rollout], "only session-shaped open files")
            XCTAssertEqual(m.codexHome, "/share/codex", "the real entry, not one smuggled inside another value")
            XCTAssertEqual(Adapters.attributeRemote(s, home: "/root").agent,
                           HostAgentRef(kind: .codex, sessionId: codexId))
        }
    }

    func testCommWithSpacesAndParenthesesParses() throws {
        try process(1000, comm: "sh", ppid: 1, pgrp: 1000, tpgid: 3000, start: 5000, cwd: "/root")
        try process(3000, comm: "my (odd) prog", ppid: 1000, pgrp: 3000, tpgid: 3000, start: 7000, cwd: "/root/x y")
        let s = try HostSample.from(try sample(pid: 1000, start: "5000"))
        XCTAssertEqual(s.members.first?.comm, "my (odd) prog")
        XCTAssertEqual(s.members.first?.start, "7000")
        XCTAssertEqual(s.members.first?.cwd, "/root/x y")
        XCTAssertNil(s.members.first?.entry)
    }

    func testAnIdleShellIsObservedAsIdle() throws {
        try process(1000, comm: "ash", ppid: 1, pgrp: 1000, tpgid: 1000, start: 5000, cwd: "/share/work")
        let s = try HostSample.from(try sample(pid: 1000, start: "5000"))
        XCTAssertTrue(s.idle)
        XCTAssertEqual(s.members, [])
        XCTAssertEqual(Adapters.attributeRemote(s, home: "/root"),
                       RemoteAttribution(cwd: "/share/work", programName: nil, agent: nil, evidence: .shellCwd))
    }

    func testNoControllingTerminalOrAVanishedForegroundIsNotIdle() throws {
        try process(1000, comm: "sh", ppid: 1, pgrp: 1000, tpgid: -1, start: 5000, ttyNr: "0")
        XCTAssertThrowsError(try sample(pid: 1000, start: "5000")) {
            XCTAssertEqual($0 as? HostHelperError, .helper("no controlling terminal"))
        }
        try FileManager.default.removeItem(at: proc.appendingPathComponent("1000"))
        try process(1000, comm: "sh", ppid: 1, pgrp: 1000, tpgid: 4242, start: 5000)
        XCTAssertThrowsError(try sample(pid: 1000, start: "5000")) {
            XCTAssertEqual($0 as? HostHelperError, .helper("sample changed"), "foreground group with no members")
        }
    }

    func testAReplacedOrMissingShellIsNotSampled() throws {
        try process(1000, comm: "sh", ppid: 1, pgrp: 1000, tpgid: 1000, start: 5000, cwd: "/root")
        XCTAssertThrowsError(try sample(pid: 1000, start: "4999")) {
            XCTAssertEqual($0 as? HostHelperError, .helper("shell replaced"), "PID reuse: a different start time")
        }
        XCTAssertThrowsError(try sample(pid: 1111, start: "5000")) {
            XCTAssertEqual($0 as? HostHelperError, .helper("shell gone"))
        }
    }

    func testAForegroundGroupChangingDuringTheScanVoidsTheSample() throws {
        try process(1000, comm: "sh", ppid: 1, pgrp: 1000, tpgid: 2000, start: 5000, cwd: "/root")
        try process(2000, comm: "codex", ppid: 1000, pgrp: 2000, tpgid: 2000, start: 6000, cwd: "/w", fds: [rollout])
        // While codex's cwd is read, the shell takes the terminal back.
        let shellStat = proc.appendingPathComponent("1000/stat").path
        let path = try mutatingReadlink(trigger: proc.appendingPathComponent("2000/cwd").path,
                                        mutation: "sed -i '' 's/ 34816 2000 / 34816 1000 /' '\(shellStat)'")
        XCTAssertThrowsError(try sample(pid: 1000, start: "5000", path: path)) {
            XCTAssertEqual($0 as? HostHelperError, .helper("sample changed"))
        }
    }

    func testAMemberReplacedDuringCollectionVoidsTheSample() throws {
        try process(1000, comm: "sh", ppid: 1, pgrp: 1000, tpgid: 2000, start: 5000, cwd: "/root")
        try process(2000, comm: "codex", ppid: 1000, pgrp: 2000, tpgid: 2000, start: 6000, cwd: "/w", fds: [rollout])
        let memberStat = proc.appendingPathComponent("2000/stat").path
        let path = try mutatingReadlink(trigger: proc.appendingPathComponent("2000/cwd").path,
                                        mutation: "sed -i '' 's/ 6000 / 6001 /' '\(memberStat)'")
        XCTAssertThrowsError(try sample(pid: 1000, start: "5000", path: path)) {
            XCTAssertEqual($0 as? HostHelperError, .helper("sample changed"))
        }
    }

    func testAMemberOwnedByAnotherAccountIsRefused() throws {
        try process(1000, comm: "sh", ppid: 1, pgrp: 1000, tpgid: 2000, start: 5000, cwd: "/root")
        try process(2000, comm: "codex", ppid: 1000, pgrp: 2000, tpgid: 2000, start: 6000, owner: "4321")
        XCTAssertThrowsError(try sample(pid: 1000, start: "5000")) {
            XCTAssertEqual($0 as? HostHelperError, .helper("foreign member"))
        }
    }

    private func claudeFixture(registryMtime: Date, registryPid: Int = 4000, openTranscript: String? = nil,
                               registryText: String? = nil) throws -> URL {
        let home = tempDir.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude/sessions"), withIntermediateDirectories: true)
        let reg = home.appendingPathComponent(".claude/sessions/4000.json")
        try (registryText ?? #"{"pid":\#(registryPid),"sessionId":"\#(claudeId)","cwd":"/share/app","version":"2.1.0","note":"registry-secret-xyz"}"#)
            .write(to: reg, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: registryMtime], ofItemAtPath: reg.path)
        try bootTime(1_764_000_000)
        try process(1000, comm: "bash", ppid: 1, pgrp: 1000, tpgid: 4000, start: 5000, cwd: "/share/app")
        // Started at btime + 800000/100 s.
        try process(4000, comm: "claude", ppid: 1000, pgrp: 4000, tpgid: 4000, start: 800_000, cwd: "/share/app",
                    fds: openTranscript.map { [$0] } ?? [])
        return home
    }

    func testAClaudeRegistryWrittenDuringThisProcessIsProof() throws {
        let started = Date(timeIntervalSince1970: 1_764_000_000 + 8000)
        let home = try claudeFixture(registryMtime: started.addingTimeInterval(2))
        let raw = try runSample(pid: 1000, start: "5000", home: home.path)
        let wire = String(decoding: raw, as: UTF8.self)
        XCTAssertFalse(wire.contains("registry-secret-xyz"), "only pid, session id and mtime leave the host")
        XCTAssertFalse(wire.contains("2.1.0"))
        let s = try HostSample.from(try HostHelperResponse.parse(raw))
        XCTAssertEqual(s.members.first?.startEpoch, 1_764_008_000)
        XCTAssertEqual(Adapters.attributeRemote(s, home: home.path),
                       RemoteAttribution(cwd: "/share/app", programName: "claude",
                                         agent: HostAgentRef(kind: .claude, sessionId: claudeId), evidence: .sessionRegistry))
    }

    func testAStaleSamePidRegistryIsNotProof() throws {
        // Left by an earlier process that had pid 4000 (e.g. before a reboot).
        let home = try claudeFixture(registryMtime: Date(timeIntervalSince1970: 1_764_000_000 - 3600))
        let s = try HostSample.from(try sample(pid: 1000, start: "5000", home: home.path))
        let a = Adapters.attributeRemote(s, home: home.path)
        XCTAssertNil(a.agent)
        XCTAssertEqual(a.programName, "claude")
    }

    func testARegistryContradictedByTheOpenTranscriptNamesNothing() throws {
        let other = "99999999-8888-4777-8666-555555555555"
        let home = tempDir.appendingPathComponent("home")
        let transcript = home.path + "/.claude/projects/" + Adapters.claudeProjectSlug(forCwd: "/share/app") + "/\(other).jsonl"
        _ = try claudeFixture(registryMtime: Date(timeIntervalSince1970: 1_764_000_000 + 8001), openTranscript: transcript)
        let s = try HostSample.from(try sample(pid: 1000, start: "5000", home: home.path))
        XCTAssertNil(Adapters.attributeRemote(s, home: home.path).agent)
    }

    func testOnlyARealNodeEntryPointCounts() throws {
        try process(1000, comm: "sh", ppid: 1, pgrp: 1000, tpgid: 2000, start: 5000)
        try process(2000, comm: "node", ppid: 1000, pgrp: 2000, tpgid: 2000, start: 6000, exe: "/usr/bin/node",
                    argv: ["node", "/usr/lib/node_modules/@openai/codex/bin/codex.js"], fds: ["/root/.codex/sessions/2026/12/04/rollout-x-\(codexId).jsonl"])
        var s = try HostSample.from(try sample(pid: 1000, start: "5000"))
        XCTAssertEqual(s.members.first?.entry, "codex")
        XCTAssertEqual(Adapters.attributeRemote(s, home: "/root").agent?.kind, .codex)
        // A different script with a word "codex" later on is not codex.
        try FileManager.default.removeItem(at: proc.appendingPathComponent("2000"))
        try process(2000, comm: "node", ppid: 1000, pgrp: 2000, tpgid: 2000, start: 6000, exe: "/usr/bin/node",
                    argv: ["node", "/srv/server.js", "codex"], fds: ["/root/.codex/sessions/2026/12/04/rollout-x-\(codexId).jsonl"])
        s = try HostSample.from(try sample(pid: 1000, start: "5000"))
        XCTAssertNil(s.members.first?.entry)
        XCTAssertNil(Adapters.attributeRemote(s, home: "/root").agent)
        XCTAssertTrue(s.members.first?.files.isEmpty ?? false, "no file scan for a non-agent")
    }

    func testEvidenceJustPastTheMemberLimitMakesTheSampleIncomplete() throws {
        try process(1000, comm: "sh", ppid: 1, pgrp: 1000, tpgid: 2000, start: 5000)
        try process(2000, comm: "codex", ppid: 1000, pgrp: 2000, tpgid: 2000, start: 6000,
                    environ: ["CODEX_HOME=/share/codex"], fds: [rollout])
        for i in 1..<HostSample.maxMembers { try process(2000 + i, comm: "worker", ppid: 2000, pgrp: 2000, tpgid: 2000, start: 6000) }
        // The 33rd member is a second codex.
        try process(2000 + HostSample.maxMembers, comm: "codex", ppid: 2000, pgrp: 2000, tpgid: 2000, start: 6000)
        let s = try HostSample.from(try sample(pid: 1000, start: "5000"))
        XCTAssertTrue(s.incomplete)
        XCTAssertEqual(s.members.count, HostSample.maxMembers)
        XCTAssertNil(Adapters.attributeRemote(s, home: "/root").agent)
    }

    func testEvidenceJustPastTheFileLimitSuppressesTheClaim() throws {
        var fds = (0..<HostSample.maxFiles).map { _ in rollout }
        fds.append("/share/codex/sessions/2026/12/04/rollout-z-1111aaaa-2222-4333-8444-555566667777.jsonl")
        try process(1000, comm: "sh", ppid: 1, pgrp: 1000, tpgid: 2000, start: 5000)
        try process(2000, comm: "codex", ppid: 1000, pgrp: 2000, tpgid: 2000, start: 6000, environ: ["CODEX_HOME=/share/codex"], fds: fds)
        let s = try HostSample.from(try sample(pid: 1000, start: "5000"))
        XCTAssertEqual(s.members.first?.filesIncomplete, true)
        XCTAssertNil(Adapters.attributeRemote(s, home: "/root").agent)
    }

    // MARK: attribution and parsing (pure)

    private func verified(_ frames: [(String, String)]) -> HostHelperResponse {
        HostHelperResponse(frames: frames.map { HostHelperFrame(key: $0.0, value: Data($0.1.utf8)) })
    }

    func testTheParserIsStrict() {
        // More facts after the verified marker.
        XCTAssertThrowsError(try HostSample.from(verified([("idle", "yes"), ("verified", "yes"), ("member", "1")])))
        // Two verified markers.
        XCTAssertThrowsError(try HostSample.from(verified([("idle", "yes"), ("verified", "yes"), ("verified", "yes")])))
        // Duplicate member, orphan fact, unknown key, control characters, idle with members.
        XCTAssertThrowsError(try HostSample.from(verified([("member", "1"), ("member", "1"), ("verified", "yes")])))
        XCTAssertThrowsError(try HostSample.from(verified([("m_comm", "x"), ("verified", "yes")])))
        XCTAssertThrowsError(try HostSample.from(verified([("member", "1"), ("m_argv", "x"), ("verified", "yes")])))
        XCTAssertThrowsError(try HostSample.from(verified([("member", "1"), ("m_cwd", "/a\nb"), ("verified", "yes")])))
        XCTAssertThrowsError(try HostSample.from(verified([("idle", "yes"), ("member", "1"), ("verified", "yes")])))
        XCTAssertThrowsError(try HostSample.from(verified([("fg_pgid", "1"), ("verified", "yes")])), "neither idle nor members")
        // Too many files for one member.
        let files = (0...HostSample.maxFiles).map { ("m_file", "/f\($0)") }
        XCTAssertThrowsError(try HostSample.from(verified([("member", "1")] + files + [("verified", "yes")])))
        XCTAssertNoThrow(try HostSample.from(verified([("shell_tty", "34816"), ("fg_pgid", "1000"), ("idle", "yes"),
                                                       ("verified", "yes")])))
    }

    func testCodexAttributionNeedsItsOpenRolloutUnderItsRoot() {
        let codex = HostSampleMember(pid: "2000", start: "6000", comm: "codex", cwd: "/share/work/proj",
                                     codexHome: "/share/codex", files: [rollout])
        let s = HostSample(shellCwd: "/share/work/proj", foregroundGroup: "2000", members: [codex])
        XCTAssertEqual(Adapters.attributeRemote(s, home: "/root"),
                       RemoteAttribution(cwd: "/share/work/proj", programName: "codex",
                                         agent: HostAgentRef(kind: .codex, sessionId: codexId), evidence: .openSessionFile))
        var elsewhere = codex
        elsewhere.codexHome = nil
        XCTAssertNil(Adapters.attributeRemote(HostSample(shellCwd: nil, foregroundGroup: "2000", members: [elsewhere]), home: "/root").agent)
        var none = codex
        none.files = []
        XCTAssertNil(Adapters.attributeRemote(HostSample(shellCwd: nil, foregroundGroup: "2000", members: [none]), home: "/root").agent)
    }

    func testAmbiguityNamesNoSession() {
        let otherId = "1111aaaa-2222-4333-8444-555566667777"
        let two = HostSampleMember(pid: "2000", start: "1", comm: "codex",
                                   files: ["/root/.codex/sessions/2026/12/04/rollout-a-\(codexId).jsonl",
                                           "/root/.codex/sessions/2026/12/04/rollout-b-\(otherId).jsonl"])
        XCTAssertNil(Adapters.attributeRemote(HostSample(shellCwd: "/w", foregroundGroup: "2000", members: [two]), home: "/root").agent)
        let a = HostSampleMember(pid: "2000", start: "1", comm: "codex",
                                 files: ["/root/.codex/sessions/2026/12/04/rollout-a-\(codexId).jsonl"])
        let b = HostSampleMember(pid: "2001", start: "1", comm: "codex")
        XCTAssertNil(Adapters.attributeRemote(HostSample(shellCwd: "/w", foregroundGroup: "2000", members: [a, b]), home: "/root").agent)
    }

    func testAttributionAlwaysSatisfiesTheRecordRules() {
        let codex = HostSampleMember(pid: "2000", start: "6000", comm: "codex", cwd: "/share/work/proj",
                                     codexHome: "/share/codex", files: [rollout])
        let a = Adapters.attributeRemote(HostSample(shellCwd: nil, foregroundGroup: "2000", members: [codex]), home: "/root")
        XCTAssertTrue(a.agent == nil || a.evidence.provesAgentSession)
    }

    // MARK: macOS (BSD ps / lsof) on real processes

    func testBSDSampleSeesTheForegroundJobOfARealPtyShell() throws {
        // A job-control shell inside a pty, with `sleep` in the foreground.
        let script = Process()
        script.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        script.arguments = ["-q", "/dev/null", "/bin/sh", "-c", "set -m; cd \(tempDir.path); sleep 30; :"]
        script.standardInput = FileHandle.nullDevice
        script.standardOutput = FileHandle.nullDevice
        script.standardError = FileHandle.nullDevice
        try script.run()
        defer { script.terminate() }
        func shellOutput(_ args: [String]) -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: args[0])
            p.arguments = Array(args.dropFirst())
            let o = Pipe()
            p.standardOutput = o
            try? p.run()
            let d = o.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(decoding: d, as: UTF8.self)
        }
        var shellPid = ""
        var sleepPid = ""
        for _ in 0..<50 {
            shellPid = shellOutput(["/usr/bin/pgrep", "-P", String(script.processIdentifier)])
                .split(separator: "\n").first.map(String.init) ?? ""
            if !shellPid.isEmpty {
                sleepPid = shellOutput(["/usr/bin/pgrep", "-P", shellPid]).split(separator: "\n").first.map(String.init) ?? ""
            }
            if !sleepPid.isEmpty { break }
            usleep(100_000)
        }
        XCTAssertFalse(sleepPid.isEmpty, "fixture shell did not start its job")
        defer { kill(pid_t(sleepPid) ?? 0, SIGTERM) }
        let start = shellOutput(["/bin/ps", "-o", "lstart=", "-p", shellPid])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        for shell in ["/bin/dash", "/bin/sh"] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: shell)
            p.arguments = [helper.path]
            p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": tempDir.path]
            let i = Pipe(), o = Pipe()
            p.standardInput = i
            p.standardOutput = o
            try p.run()
            i.fileHandleForWriting.write(try HostHelperRequest(op: "sample", fields: [("pid", shellPid), ("start", start)]).encode())
            try i.fileHandleForWriting.close()
            let data = o.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let s = try HostSample.from(try HostHelperResponse.parse(data))
            XCTAssertEqual(s.shellCwd, tempDir.path, shell)
            XCTAssertEqual(s.members.map(\.pid), [sleepPid], shell)
            XCTAssertEqual(s.members.first?.comm, "sleep", shell)
            XCTAssertEqual(s.members.first?.cwd, tempDir.path, shell)
            XCTAssertEqual(Adapters.attributeRemote(s, home: tempDir.path).programName, "sleep")
        }
        // A wrong start identity (PID reuse) is refused.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/dash")
        p.arguments = [helper.path]
        p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": tempDir.path]
        let i = Pipe(), o = Pipe()
        p.standardInput = i
        p.standardOutput = o
        try p.run()
        i.fileHandleForWriting.write(try HostHelperRequest(op: "sample", fields: [("pid", shellPid),
                                                                                 ("start", "Mon Jan  1 00:00:00 2001")]).encode())
        try i.fileHandleForWriting.close()
        let bad = o.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertThrowsError(try HostHelperResponse.parse(bad)) {
            XCTAssertEqual($0 as? HostHelperError, .helper("shell replaced"))
        }
    }

    // MARK: recheck regressions (Codex 2b round 2)

    private let started = Date(timeIntervalSince1970: 1_764_000_000 + 8000)

    private func claudeAgent(_ home: URL) throws -> HostAgentRef? {
        Adapters.attributeRemote(try HostSample.from(try sample(pid: 1000, start: "5000", home: home.path)), home: home.path).agent
    }

    func testDuplicateRegistryKeysByDecodedNameAreAmbiguous() throws {
        let other = "99999999-8888-4777-8666-555555555555"
        // "session\u0049d" decodes to "sessionId": a duplicate by name.
        let escaped = #"{"pid":4000,"session\u0049d":"\#(other)","sessionId":"\#(claudeId)"}"#
        XCTAssertNil(try claudeAgent(try claudeFixture(registryMtime: started.addingTimeInterval(5), registryText: escaped)))
        try FileManager.default.removeItem(at: tempDir.appendingPathComponent("home"))
        try FileManager.default.removeItem(at: proc)
        try FileManager.default.createDirectory(at: proc, withIntermediateDirectories: true)
        let nestedDup = #"{"pid":4000,"sessionId":"\#(claudeId)","prior":{"a":1,"a":2}}"#
        XCTAssertNil(try claudeAgent(try claudeFixture(registryMtime: started.addingTimeInterval(5), registryText: nestedDup)))
        // A nested field with the same name as a top-level one is not a
        // duplicate: the real parser reads the top level unambiguously.
        try FileManager.default.removeItem(at: tempDir.appendingPathComponent("home"))
        try FileManager.default.removeItem(at: proc)
        try FileManager.default.createDirectory(at: proc, withIntermediateDirectories: true)
        let nested = #"{"pid":4000,"sessionId":"\#(claudeId)","prior":{"pid":1,"sessionId":"\#(other)"}}"#
        XCTAssertEqual(try claudeAgent(try claudeFixture(registryMtime: started.addingTimeInterval(5), registryText: nested)),
                       HostAgentRef(kind: .claude, sessionId: claudeId))
    }

    func testWithoutAJsonParserThereIsNoRegistryEvidenceButTranscriptsStillProve() throws {
        let bin = tempDir.appendingPathComponent("nopython")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 127\n".write(to: bin.appendingPathComponent("python3"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("python3").path)
        let path = bin.path + ":/usr/bin:/bin:/usr/sbin:/sbin"
        let home = try claudeFixture(registryMtime: started.addingTimeInterval(5))
        var s = try HostSample.from(try sample(pid: 1000, start: "5000", home: home.path, path: path))
        XCTAssertNil(s.members.first?.registrySession)
        XCTAssertNil(Adapters.attributeRemote(s, home: home.path).agent)
        try FileManager.default.removeItem(at: home)
        try FileManager.default.removeItem(at: proc)
        try FileManager.default.createDirectory(at: proc, withIntermediateDirectories: true)
        let transcript = home.path + "/.claude/projects/" + Adapters.claudeProjectSlug(forCwd: "/share/app") + "/\(claudeId).jsonl"
        _ = try claudeFixture(registryMtime: started.addingTimeInterval(5), openTranscript: transcript)
        s = try HostSample.from(try sample(pid: 1000, start: "5000", home: home.path, path: path))
        XCTAssertEqual(Adapters.attributeRemote(s, home: home.path),
                       RemoteAttribution(cwd: "/share/app", programName: "claude",
                                         agent: HostAgentRef(kind: .claude, sessionId: claudeId), evidence: .openSessionFile))
    }

    func testAnOversizedRegistryIsNotRead() throws {
        let big = #"{"pid":4000,"sessionId":"\#(claudeId)","pad":""# + String(repeating: "x", count: 9000) + #""}"#
        XCTAssertNil(try claudeAgent(try claudeFixture(registryMtime: started.addingTimeInterval(5), registryText: big)))
    }

    func testMalformedOrTruncatedRegistryIsNotProof() throws {
        for text in [#"{"pid":4000,"sessionId":"\#(claudeId)""#,          // truncated
                     #"pid=4000 sessionId=\#(claudeId)"#,                   // not JSON
                     #"{"pid":"4000","sessionId":"\#(claudeId)"}"#,          // pid as a string
                     #"{"pid":4000.0,"sessionId":"\#(claudeId)"}"#] {        // pid as a float
            try? FileManager.default.removeItem(at: tempDir.appendingPathComponent("home"))
            try? FileManager.default.removeItem(at: proc)
            try FileManager.default.createDirectory(at: proc, withIntermediateDirectories: true)
            XCTAssertNil(try claudeAgent(try claudeFixture(registryMtime: started.addingTimeInterval(5), registryText: text)), text)
        }
    }

    func testARegistryReplacedWhileBeingReadIsDropped() throws {
        let home = try claudeFixture(registryMtime: started.addingTimeInterval(5))
        let reg = home.appendingPathComponent(".claude/sessions/4000.json").path
        let bin = tempDir.appendingPathComponent("catbin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let replacement = tempDir.appendingPathComponent("replacement.json").path
        try #"{"pid":4000,"sessionId":"99999999-8888-4777-8666-555555555555"}"#.write(toFile: replacement, atomically: true, encoding: .utf8)
        // The parser reads the file, then it is replaced before the re-check.
        let realPython = ["/usr/bin/python3", "/opt/homebrew/bin/python3"].first { FileManager.default.isExecutableFile(atPath: $0) }!
        try """
        #!/bin/sh
        \(realPython) "$@"; rc=$?
        /bin/cp "\(replacement)" "\(reg).new"; /bin/mv "\(reg).new" "\(reg)"
        exit $rc

        """.write(to: bin.appendingPathComponent("python3"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("python3").path)
        let s = try HostSample.from(try sample(pid: 1000, start: "5000", home: home.path,
                                               path: bin.path + ":/usr/bin:/bin:/usr/sbin:/sbin"))
        XCTAssertNil(s.members.first?.registrySession, "the snapshot changed under the read")
        XCTAssertNil(Adapters.attributeRemote(s, home: home.path).agent)
    }

    func testASameSecondRegistryNeedsCorroboration() throws {
        XCTAssertNil(try claudeAgent(try claudeFixture(registryMtime: started)), "same second, nothing else: unavailable")
        try FileManager.default.removeItem(at: tempDir.appendingPathComponent("home"))
        try FileManager.default.removeItem(at: proc)
        try FileManager.default.createDirectory(at: proc, withIntermediateDirectories: true)
        let home = tempDir.appendingPathComponent("home")
        let transcript = home.path + "/.claude/projects/" + Adapters.claudeProjectSlug(forCwd: "/share/app") + "/\(claudeId).jsonl"
        XCTAssertEqual(try claudeAgent(try claudeFixture(registryMtime: started, openTranscript: transcript)),
                       HostAgentRef(kind: .claude, sessionId: claudeId), "an open transcript corroborates it")
    }

    func testExtremeTimestampsNeverTrapOrProve() {
        var m = HostSampleMember(pid: "4000", start: "1", startEpoch: Int64.max, comm: "claude", cwd: "/w",
                                 registryPid: "4000", registrySession: claudeId, registryMtime: Int64.min)
        XCTAssertNil(Adapters.attributeRemote(HostSample(shellTty: "1", shellCwd: "/w", foregroundGroup: "4000", members: [m]),
                                              home: "/root").agent)
        m.startEpoch = Int64.min
        m.registryMtime = Int64.max
        XCTAssertNil(Adapters.attributeRemote(HostSample(shellTty: "1", shellCwd: "/w", foregroundGroup: "4000", members: [m]),
                                              home: "/root").agent)
        for bad in ["-1", "99999999999", "4102444801", "1e9", ""] {
            XCTAssertThrowsError(try HostSample.from(verified([("shell_tty", "1"), ("fg_pgid", "2"), ("member", "2"),
                                                               ("m_start", "1"), ("m_epoch", bad), ("verified", "yes")])), bad)
        }
    }

    func testMissingOrMalformedIdentitiesAreRefused() {
        let base: [(String, String)] = [("shell_tty", "34816"), ("fg_pgid", "2000")]
        let ok = base + [("member", "2000"), ("m_start", "6000"), ("verified", "yes")]
        XCTAssertNoThrow(try HostSample.from(verified(ok)))
        let cases: [[(String, String)]] = [
            [("fg_pgid", "2000"), ("member", "2000"), ("m_start", "6000"), ("verified", "yes")],      // no tty
            [("shell_tty", "1"), ("member", "2000"), ("m_start", "6000"), ("verified", "yes")],        // no group
            base + [("member", "2000"), ("verified", "yes")],                                           // no member start
            base + [("member", "0123"), ("m_start", "1"), ("verified", "yes")],                         // non-canonical pid
            base + [("member", "2000"), ("m_start", "1"), ("m_entry", "bash"), ("verified", "yes")],    // undocumented entry
            base + [("member", "2000"), ("m_start", "1"), ("m_start", "2"), ("verified", "yes")],       // repeated member fact
            base + [("fg_pgid", "3"), ("member", "2000"), ("m_start", "1"), ("verified", "yes")],       // repeated singleton
            [("shell_tty", "1"), ("fg_pgid", "2"), ("idle", "no"), ("verified", "yes")],               // bad flag value
        ]
        for c in cases { XCTAssertThrowsError(try HostSample.from(verified(c)), "\(c)") }
    }

    func testTheFirstMemberChangingWhileTheSecondIsCollectedVoidsTheSample() throws {
        try process(1000, comm: "sh", ppid: 1, pgrp: 1000, tpgid: 2000, start: 5000, cwd: "/root")
        try process(2000, comm: "worker", ppid: 1000, pgrp: 2000, tpgid: 2000, start: 6000, cwd: "/w")
        try process(2001, comm: "codex", ppid: 2000, pgrp: 2000, tpgid: 2000, start: 6000, cwd: "/w", fds: [rollout])
        let firstStat = proc.appendingPathComponent("2000/stat").path
        let path = try mutatingReadlink(trigger: proc.appendingPathComponent("2001/cwd").path,
                                        mutation: "sed -i '' 's/ 6000 / 6005 /' '\(firstStat)'")
        XCTAssertThrowsError(try sample(pid: 1000, start: "5000", path: path)) {
            XCTAssertEqual($0 as? HostHelperError, .helper("sample changed"))
        }
    }

    func testNothingSensitiveIsReadForAForeignMember() throws {
        try process(1000, comm: "sh", ppid: 1, pgrp: 1000, tpgid: 2000, start: 5000, cwd: "/root")
        try process(2000, comm: "codex", ppid: 1000, pgrp: 2000, tpgid: 2000, start: 6000, cwd: "/secret/place",
                    fds: [rollout], owner: "4321")
        let marker = tempDir.appendingPathComponent("read-happened").path
        let path = try mutatingReadlink(trigger: proc.appendingPathComponent("2000/cwd").path, mutation: ": > '\(marker)'")
        XCTAssertThrowsError(try sample(pid: 1000, start: "5000", path: path)) {
            XCTAssertEqual($0 as? HostHelperError, .helper("foreign member"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker), "its cwd was never read")
    }

    func testASetuidTransitionCountsAsForeign() throws {
        try process(1000, comm: "sh", ppid: 1, pgrp: 1000, tpgid: 2000, start: 5000, cwd: "/root")
        try process(2000, comm: "codex", ppid: 1000, pgrp: 2000, tpgid: 2000, start: 6000,
                    uidLine: "Uid:\t\(uid)\t0\t\(uid)\t\(uid)")
        XCTAssertThrowsError(try sample(pid: 1000, start: "5000")) {
            XCTAssertEqual($0 as? HostHelperError, .helper("foreign member"))
        }
    }
}
