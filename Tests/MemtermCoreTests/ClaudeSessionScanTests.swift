import XCTest
@testable import MemtermCore

// The ~/.claude project/session scanner behind the ExtensionKit claude.*
// surface (kit v0). Fixture worlds are synthetic ~/.claude trees built per
// test; the last test is a READ-ONLY smoke against the real ~/.claude (it
// only lists and reads — never writes) asserting the undocumented real-world
// format parses without error.

final class ClaudeSessionScanTests: XCTestCase {
    private var root: URL!
    private var projectsDir: URL!
    private var sessionsDir: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-scan-\(UUID().uuidString)")
        projectsDir = root.appendingPathComponent("projects")
        sessionsDir = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: projectsDir,
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sessionsDir,
                                                withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Fixture helpers

    @discardableResult
    private func writeSession(slug: String, id: String, lines: [String],
                              mtime: Date? = nil) throws -> URL {
        let dir = projectsDir.appendingPathComponent(slug)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(id).jsonl")
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        if let mtime {
            try FileManager.default.setAttributes([.modificationDate: mtime],
                                                  ofItemAtPath: url.path)
        }
        return url
    }

    private func writeRegistry(pid: Int32, sessionId: String, cwd: String? = "/tmp/proj",
                               version: String? = "2.1.999") throws {
        var record: [String: Any] = ["pid": Int(pid), "sessionId": sessionId]
        if let cwd { record["cwd"] = cwd }
        if let version { record["version"] = version }
        let data = try JSONSerialization.data(withJSONObject: record)
        try data.write(to: sessionsDir.appendingPathComponent("\(pid).json"))
    }

    /// A pid that is certainly not a running process (beyond macOS pid_max).
    private let deadPid: Int32 = 999_999

    // MARK: - Projects

    func testProjectScanCountsSessionsAndSortsByActivity() throws {
        let old = Date(timeIntervalSinceNow: -3600)
        try writeSession(slug: "proj-old", id: "aaaaaaaa-1111", lines: ["{}"], mtime: old)
        try writeSession(slug: "proj-new", id: "bbbbbbbb-2222", lines: ["{}"])
        try writeSession(slug: "proj-new", id: "cccccccc-3333", lines: ["{}"])
        // A project dir with no jsonls still lists with count 0.
        try FileManager.default.createDirectory(
            at: projectsDir.appendingPathComponent("proj-empty"),
            withIntermediateDirectories: true)
        // A stray FILE at the top level is not a project.
        try "x".write(to: projectsDir.appendingPathComponent("stray.jsonl"),
                      atomically: true, encoding: .utf8)

        let scans = Adapters.claudeProjectScans(projectsDir: projectsDir)
        XCTAssertEqual(scans.count, 3)
        XCTAssertEqual(scans[0].slug, "proj-new")
        XCTAssertEqual(scans[0].sessionCount, 2)
        XCTAssertEqual(scans[1].slug, "proj-old")
        XCTAssertEqual(scans[1].sessionCount, 1)
        XCTAssertEqual(scans[2].slug, "proj-empty")
        XCTAssertEqual(scans[2].sessionCount, 0)
        XCTAssertNil(scans[2].lastActivity)
    }

    func testProjectScanMissingDirYieldsEmpty() {
        let gone = root.appendingPathComponent("nonexistent")
        XCTAssertEqual(Adapters.claudeProjectScans(projectsDir: gone), [])
    }

    // MARK: - Sessions: identity, ordering, filtering

    func testSessionScanSortsNewestFirstAndSkipsInvalidNames() throws {
        let old = Date(timeIntervalSinceNow: -1800)
        try writeSession(slug: "p", id: "old-session", lines: ["{}"], mtime: old)
        try writeSession(slug: "p", id: "new-session", lines: ["{}"])
        // Invalid session-id filenames (shell metacharacters / leading dash)
        // never surface.
        try writeSession(slug: "p", id: "bad;id", lines: ["{}"])
        // Non-jsonl files and subdirectories are ignored.
        let dir = projectsDir.appendingPathComponent("p")
        try "x".write(to: dir.appendingPathComponent("notes.txt"),
                      atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("subdir"),
                                                withIntermediateDirectories: true)

        let scans = Adapters.claudeSessionScans(projectSlug: "p",
                                                projectsDir: projectsDir,
                                                sessionsDir: sessionsDir)
        XCTAssertEqual(scans.map(\.id), ["new-session", "old-session"])
        XCTAssertEqual(scans.map(\.projectSlug), ["p", "p"])
    }

    // MARK: - Liveness (the ~/.claude/sessions/<pid>.json registry)

    func testLivenessFromRegistryWithAlivePid() throws {
        try writeSession(slug: "p", id: "live-session", lines: ["{}"])
        try writeSession(slug: "p", id: "dead-session", lines: ["{}"])
        // Our own pid is certainly alive; the dead pid certainly is not.
        try writeRegistry(pid: ProcessInfo.processInfo.processIdentifier,
                          sessionId: "live-session", cwd: "/tmp/live-cwd",
                          version: "2.1.777")
        try writeRegistry(pid: deadPid, sessionId: "dead-session")

        let scans = Adapters.claudeSessionScans(projectSlug: "p",
                                                projectsDir: projectsDir,
                                                sessionsDir: sessionsDir)
        let live = try XCTUnwrap(scans.first { $0.id == "live-session" })
        let dead = try XCTUnwrap(scans.first { $0.id == "dead-session" })
        XCTAssertTrue(live.isLive)
        XCTAssertEqual(live.cwd, "/tmp/live-cwd")           // registry wins
        XCTAssertEqual(live.claudeVersion, "2.1.777")
        XCTAssertFalse(dead.isLive, "a registry record whose pid is gone is not live")
    }

    func testMalformedRegistryRecordsAreSkipped() throws {
        try writeSession(slug: "p", id: "some-session", lines: ["{}"])
        try "not json at all".write(to: sessionsDir.appendingPathComponent("123.json"),
                                    atomically: true, encoding: .utf8)
        try "[1,2,3]".write(to: sessionsDir.appendingPathComponent("456.json"),
                            atomically: true, encoding: .utf8)
        // Missing pid.
        try #"{"sessionId":"some-session"}"#.write(
            to: sessionsDir.appendingPathComponent("789.json"),
            atomically: true, encoding: .utf8)
        let scans = Adapters.claudeSessionScans(projectSlug: "p",
                                                projectsDir: projectsDir,
                                                sessionsDir: sessionsDir)
        XCTAssertEqual(scans.count, 1)
        XCTAssertFalse(scans[0].isLive)
    }

    // MARK: - Needs-attention heuristic

    func testNeedsAttentionOnlyWhenLiveAndQuiet() throws {
        let quiet = Date(timeIntervalSinceNow: -120)
        try writeSession(slug: "p", id: "live-quiet", lines: ["{}"], mtime: quiet)
        try writeSession(slug: "p", id: "live-busy", lines: ["{}"])  // fresh mtime
        try writeSession(slug: "p", id: "dead-quiet", lines: ["{}"], mtime: quiet)
        let mypid = ProcessInfo.processInfo.processIdentifier
        try writeRegistry(pid: mypid, sessionId: "live-quiet")
        // Second registry record under a different (also-alive) pid: pid 1.
        try writeRegistry(pid: 1, sessionId: "live-busy")

        let scans = Adapters.claudeSessionScans(projectSlug: "p",
                                                projectsDir: projectsDir,
                                                sessionsDir: sessionsDir,
                                                attentionIdleThreshold: 30)
        func scan(_ id: String) throws -> Adapters.ClaudeSessionScan {
            try XCTUnwrap(scans.first { $0.id == id })
        }
        XCTAssertTrue(try scan("live-quiet").needsAttention,
                      "live + quiet past the threshold = waiting on the user")
        XCTAssertFalse(try scan("live-busy").needsAttention,
                       "live + recently writing = working")
        XCTAssertFalse(try scan("dead-quiet").needsAttention,
                       "not live = nothing to attend to")
    }

    // MARK: - jsonl tail scan (last prompt / cwd / version)

    func testTailScanExtractsLastPromptCwdAndVersion() throws {
        try writeSession(slug: "p", id: "rich-session", lines: [
            #"{"type":"last-prompt","lastPrompt":"first prompt","sessionId":"rich-session"}"#,
            #"{"type":"system","cwd":"/tmp/rich","version":"2.1.221","uuid":"x"}"#,
            "THIS LINE IS NOT JSON {{{",
            #"{"type":"last-prompt","leafUuid":"no-prompt-field-here"}"#,
            #"{"type":"last-prompt","lastPrompt":"newest prompt","sessionId":"rich-session"}"#,
            #"{"type":"mode","mode":"normal"}"#,
        ])
        let scans = Adapters.claudeSessionScans(projectSlug: "p",
                                                projectsDir: projectsDir,
                                                sessionsDir: sessionsDir)
        let scan = try XCTUnwrap(scans.first)
        XCTAssertEqual(scan.lastPrompt, "newest prompt",
                       "newest last-prompt line wins; typed lines without the field are skipped")
        XCTAssertEqual(scan.cwd, "/tmp/rich")
        XCTAssertEqual(scan.claudeVersion, "2.1.221")
        XCTAssertFalse(scan.isLive)
    }

    func testTailScanSurvivesEmptyAndBinaryFiles() throws {
        try writeSession(slug: "p", id: "empty-session", lines: [])
        let dir = projectsDir.appendingPathComponent("p")
        try Data([0xff, 0xfe, 0x00, 0x01]).write(
            to: dir.appendingPathComponent("binary-session.jsonl"))
        let scans = Adapters.claudeSessionScans(projectSlug: "p",
                                                projectsDir: projectsDir,
                                                sessionsDir: sessionsDir)
        XCTAssertEqual(scans.count, 2, "unparseable content degrades, never drops the session")
        for scan in scans {
            XCTAssertNil(scan.lastPrompt)
            XCTAssertNil(scan.cwd)
        }
    }

    func testTailScanBoundsReadOnHugeFile() throws {
        // 1 MB of filler, prompt line at the END (inside the 256 KB tail) —
        // and an early prompt OUTSIDE the tail that must not be reached.
        var lines = [#"{"type":"last-prompt","lastPrompt":"unreachable early prompt"}"#]
        let filler = #"{"type":"filler","data":""# + String(repeating: "x", count: 1024) + "\"}"
        lines.append(contentsOf: Array(repeating: filler, count: 1024))
        lines.append(#"{"type":"last-prompt","lastPrompt":"tail prompt"}"#)
        let url = try writeSession(slug: "p", id: "huge-session", lines: lines)
        let result = Adapters.claudeJsonlTailScan(url)
        XCTAssertEqual(result.lastPrompt, "tail prompt")
    }

    // MARK: - Registry hardening (Codex review 2026-12-27 §3)

    /// A registry pid that does not fit pid_t trapped in pid_t(pid) (a crash
    /// of the whole app from one bad file). 4294967297 would also have
    /// truncated to pid 1, always alive. Every out-of-range, negative or
    /// zero pid is skipped; the valid row still reads.
    func testRegistryPidsOutsidePidRangeAreSkippedNotACrash() throws {
        for (name, pid) in [("big", "2147483648"), ("wrap", "4294967297"),
                            ("neg", "-5"), ("zero", "0")] {
            try #"{"pid":\#(pid),"sessionId":"bad-\#(name)","cwd":"/x"}"#
                .write(to: sessionsDir.appendingPathComponent("\(name).json"),
                       atomically: true, encoding: .utf8)
        }
        try writeRegistry(pid: ProcessInfo.processInfo.processIdentifier,
                          sessionId: "good-one")
        let live = Adapters.claudeLiveRegistry(sessionsDir: sessionsDir)
        XCTAssertEqual(Set(live.keys), ["good-one"])
    }

    /// A registry file at or above 1 MiB is skipped (never read whole into
    /// memory first), and a non-regular entry named *.json is never opened.
    func testOversizedOrNonRegularRegistryEntriesAreSkipped() throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let record = #"{"pid":\#(pid),"sessionId":"too-big","cwd":"/x"}"#
        let padded = record + String(repeating: " ", count: 1_048_576)
        try padded.write(to: sessionsDir.appendingPathComponent("huge.json"),
                         atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(
            at: sessionsDir.appendingPathComponent("dir.json"), withIntermediateDirectories: true)
        try writeRegistry(pid: pid, sessionId: "small-one")
        let live = Adapters.claudeLiveRegistry(sessionsDir: sessionsDir)
        XCTAssertEqual(Set(live.keys), ["small-one"])
    }

    // MARK: - One registry read per refresh (Codex review 2026-12-27 §3)

    /// The badge refresh and the browser panel asked for each project's
    /// sessions separately, and every ask listed and parsed the whole
    /// registry again (32 files × 48 projects ≈ 1,536 reads per change). In
    /// one batch the registry is read once and each project is scanned
    /// once; the answers are the unbatched scans'.
    func testABatchReadsTheRegistryOnceForEveryProject() throws {
        let old = Date(timeIntervalSinceNow: -600)
        try writeSession(slug: "p1", id: "s1", lines: [#"{"cwd":"/a"}"#], mtime: old)
        try writeSession(slug: "p2", id: "s2", lines: [#"{"cwd":"/b"}"#], mtime: old)
        try writeSession(slug: "p3", id: "s3", lines: [#"{"cwd":"/c"}"#], mtime: old)
        try writeRegistry(pid: ProcessInfo.processInfo.processIdentifier, sessionId: "s2")
        try writeRegistry(pid: deadPid, sessionId: "s3")

        var reads = 0
        let batch = ClaudeScanBatch(projectsDir: projectsDir, sessionsDir: sessionsDir) { dir in
            reads += 1
            return Adapters.claudeLiveRegistry(sessionsDir: dir)
        }
        for slug in ["p1", "p2", "p3", "p1", "p2"] {
            XCTAssertEqual(batch.sessions(projectSlug: slug),
                           Adapters.claudeSessionScans(projectSlug: slug,
                                                       projectsDir: projectsDir,
                                                       sessionsDir: sessionsDir),
                           slug)
        }
        XCTAssertEqual(reads, 1, "one registry read shared by every project in the batch")
        XCTAssertEqual(batch.sessions(projectSlug: "p2").first?.isLive, true)
        XCTAssertEqual(batch.sessions(projectSlug: "p3").first?.isLive, false)

        // The next refresh is a new batch: it sees the registry as it is now.
        try FileManager.default.removeItem(
            at: sessionsDir.appendingPathComponent("\(ProcessInfo.processInfo.processIdentifier).json"))
        let next = ClaudeScanBatch(projectsDir: projectsDir, sessionsDir: sessionsDir) { dir in
            reads += 1
            return Adapters.claudeLiveRegistry(sessionsDir: dir)
        }
        XCTAssertEqual(next.sessions(projectSlug: "p2").first?.isLive, false)
        XCTAssertEqual(reads, 2)
    }

    // MARK: - MEMTERM_CLAUDE_DIR test seam (stage 3: probes point the ONE
    // parsing site at a fixture tree; the kit surface passes through)

    func testClaudeDirOverrideRedirectsBothDefaultDirs() throws {
        setenv("MEMTERM_CLAUDE_DIR", root.path, 1)
        defer { unsetenv("MEMTERM_CLAUDE_DIR") }
        XCTAssertEqual(Adapters.defaultClaudeProjectsDir.path, projectsDir.path)
        XCTAssertEqual(Adapters.defaultClaudeSessionsDir.path, sessionsDir.path)
        // The default-argument scan surfaces (what the app's Host wiring
        // calls) now read the fixture world.
        try writeSession(slug: "seam-proj", id: "dddd-4444", lines: ["{}"])
        let scans = Adapters.claudeProjectScans()
        XCTAssertEqual(scans.map(\.slug), ["seam-proj"])
        XCTAssertEqual(Adapters.claudeSessionScans(projectSlug: "seam-proj").map(\.id),
                       ["dddd-4444"])
    }

    func testClaudeDirOverrideEmptyOrUnsetFallsBackToHome() {
        unsetenv("MEMTERM_CLAUDE_DIR")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        XCTAssertTrue(Adapters.defaultClaudeProjectsDir.path.hasPrefix(home))
        setenv("MEMTERM_CLAUDE_DIR", "", 1)
        defer { unsetenv("MEMTERM_CLAUDE_DIR") }
        XCTAssertTrue(Adapters.defaultClaudeSessionsDir.path.hasPrefix(home),
                      "empty override is no override")
    }

    // MARK: - Read-only smoke against the REAL ~/.claude (founder rule:
    // reading is allowed for real-data verification; NOTHING here writes)

    func testRealClaudeDirParsesWithoutError() throws {
        let real = Adapters.defaultClaudeProjectsDir
        try XCTSkipUnless(FileManager.default.fileExists(atPath: real.path),
                          "no real ~/.claude/projects on this machine")
        let projects = Adapters.claudeProjectScans()
        XCTAssertFalse(projects.isEmpty, "real projects dir lists at least one project")
        let totalSessions = projects.reduce(0) { $0 + $1.sessionCount }
        XCTAssertGreaterThan(totalSessions, 0, "real projects dir holds sessions")
        // Scan the most recently active project end-to-end: must not crash,
        // ids must be valid, ordering newest-first.
        let sessions = Adapters.claudeSessionScans(projectSlug: projects[0].slug)
        for session in sessions {
            XCTAssertTrue(Adapters.isValidClaudeSessionId(session.id))
        }
        for pair in zip(sessions, sessions.dropFirst()) {
            XCTAssertGreaterThanOrEqual(pair.0.lastActivity, pair.1.lastActivity)
        }
    }
    // MARK: - Tail cache (founder report 2026-12-16, "memterm is lagging")

    /// The Claude badge refresh re-read up to 256 KiB of every transcript in
    /// every bound project each tick (~150 ms of main thread per refresh).
    /// A transcript's tail is read again only when the file changed (size,
    /// date or identity); the answer is the uncached scan's.
    func testTranscriptTailsAreReadOnceUntilTheFileChanges() throws {
        let cache = ClaudeTailCache()
        let url = try writeSession(slug: "p", id: "s1", lines: [
            #"{"type":"last-prompt","lastPrompt":"first"}"#, #"{"cwd":"/a","version":"2.1.1"}"#])
        try writeSession(slug: "p", id: "s2", lines: [#"{"cwd":"/b"}"#])
        func scan(_ cache: ClaudeTailCache?) -> [Adapters.ClaudeSessionScan] {
            Adapters.claudeSessionScans(projectSlug: "p", projectsDir: projectsDir,
                                        sessionsDir: sessionsDir, tailCache: cache)
        }
        let first = scan(cache)
        XCTAssertEqual(first, scan(nil))
        XCTAssertEqual(cache.reads, 2)
        for _ in 0..<5 { XCTAssertEqual(scan(cache), first) }
        XCTAssertEqual(cache.reads, 2, "unchanged transcripts are not read again")

        let append = try FileHandle(forWritingTo: url)
        try append.seekToEnd()
        try append.write(contentsOf: Data("\n{\"type\":\"last-prompt\",\"lastPrompt\":\"second\"}".utf8))
        try append.close()
        let appended = scan(cache)
        XCTAssertEqual(cache.reads, 3, "only the changed transcript is read")
        XCTAssertEqual(appended.first { $0.id == "s1" }?.lastPrompt, "second")
        XCTAssertEqual(appended, scan(nil))

        // Replaced at the same path (a new file): read again.
        try writeSession(slug: "p", id: "s2", lines: [#"{"cwd":"/c"}"#])
        let replaced = scan(cache)
        XCTAssertEqual(replaced.first { $0.id == "s2" }?.cwd, "/c")
        XCTAssertEqual(replaced, scan(nil))

        // Deleted transcripts leave the cache.
        try FileManager.default.removeItem(at: url)
        _ = scan(cache)
        XCTAssertEqual(cache.count, 1)
    }
    /// Codex review: a read that failed (here: no permission) is not cached
    /// as an empty transcript; the next lookup reads the same bytes again.
    func testAFailedTranscriptReadIsNotCached() throws {
        let cache = ClaudeTailCache()
        let url = try writeSession(slug: "p", id: "s1", lines: [
            #"{"type":"last-prompt","lastPrompt":"hello"}"#, #"{"cwd":"/a"}"#])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        func scan() -> Adapters.ClaudeSessionScan? {
            Adapters.claudeSessionScans(projectSlug: "p", projectsDir: projectsDir,
                                        sessionsDir: sessionsDir, tailCache: cache).first
        }
        XCTAssertNil(scan()?.lastPrompt, "unreadable: nothing known")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        XCTAssertEqual(scan()?.lastPrompt, "hello", "readable again: read, not a cached empty")
        XCTAssertEqual(scan()?.cwd, "/a")
    }
    /// Codex review: the 256 KiB tail can start inside a multi-byte
    /// character of a valid transcript. Records are decoded one by one, so
    /// the last prompt is still found, and the result is cached.
    func testATailStartingInsideACharacterStillFindsTheLastPrompt() throws {
        let last = #"{"type":"last-prompt","lastPrompt":"hello"}"# + "\n"
        let prefix = #"{"type":"pad","tt":""#
        var url: URL?
        for n in 140_000..<140_004 {
            let first = prefix + String(repeating: "é", count: n) + #""}"#
            let bytes = Array((first + "\n" + last).utf8)
            let offset = bytes.count - 262_144
            guard offset > 0, (0x80...0xBF).contains(bytes[offset]) else { continue }
            url = try writeSession(slug: "p", id: "s1", lines: [first, last.trimmingCharacters(in: .newlines)])
            try (first + "\n" + last).write(to: url!, atomically: true, encoding: .utf8)
            break
        }
        let file = try XCTUnwrap(url, "no fixture put the cut inside a character")
        XCTAssertEqual(Adapters.claudeJsonlTailRead(file)?.lastPrompt, "hello")
        let cache = ClaudeTailCache()
        func scan() -> Adapters.ClaudeSessionScan? {
            Adapters.claudeSessionScans(projectSlug: "p", projectsDir: projectsDir,
                                        sessionsDir: sessionsDir, tailCache: cache).first
        }
        XCTAssertEqual(scan()?.lastPrompt, "hello")
        XCTAssertEqual(scan()?.lastPrompt, "hello")
        XCTAssertEqual(cache.reads, 1, "a valid transcript is cached, not re-read every refresh")
    }

    /// A tail that starts exactly at a record boundary keeps that record.
    func testATailStartingOnARecordBoundaryKeepsTheFirstRecord() throws {
        let record = #"{"type":"last-prompt","lastPrompt":"boundary"}"#
        let url = try writeSession(slug: "p", id: "s1", lines: ["x"])
        let padding = String(repeating: "y", count: 99)
        try (padding + "\n" + record).write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(Adapters.claudeJsonlTailRead(url, maxTailBytes: record.utf8.count)?.lastPrompt, "boundary")
        XCTAssertNil(Adapters.claudeJsonlTailRead(url, maxTailBytes: record.utf8.count - 1)?.lastPrompt,
                     "a cut record is never parsed")
    }
}
