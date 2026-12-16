import XCTest
@testable import MemtermCore

/// Founder report 2026-12-16 ("memterm is lagging"): the 2 s capture walked
/// all of ~/.codex/sessions and re-parsed up to 64 first lines (20 KB+ of
/// JSON each) for every Codex pane, on the main thread. The index keeps what
/// never changes (each rollout's first line) and walks the tree at most once
/// per listing lifetime, shared by every pane.
final class CodexRolloutIndexTests: XCTestCase {
    private var tempDir: URL!
    private var now: TimeInterval = 1000

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("memterm-codex-index-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeIndex() -> CodexRolloutIndex {
        CodexRolloutIndex(listingLifetime: 5, clock: { [unowned self] in self.now })
    }

    @discardableResult
    private func rollout(id: String, cwd: String, age: TimeInterval, day: String = "2026/12/16",
                         firstLine: String? = nil, newline: Bool = true) throws -> URL {
        let dir = tempDir.appendingPathComponent(day)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("rollout-2026-12-16T10-00-00-\(id).jsonl")
        let padding = String(repeating: "x", count: 30_000)
        let meta = firstLine ?? """
            {"type":"session_meta","payload":{"base_instructions":"\(padding)","cwd":"\(cwd)","id":"\(id)"}}
            """
        try (meta + (newline ? "\n{\"type\":\"turn\"}\n" : "")).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)],
                                              ofItemAtPath: url.path)
        return url
    }

    func testFindsTheNewestRolloutForThisCwdLikeTheUncachedLookup() throws {
        let cwd = "/Volumes/proj x"
        try rollout(id: "019caf03-0a24-7f23-bd21-f6a269cbf569", cwd: cwd, age: 7200, day: "2026/10/01")
        try rollout(id: "019caf04-bd2f-74b2-bf87-a687c733ebbb", cwd: cwd, age: 600)
        try rollout(id: "01a0cb0d-00be-7712-a933-df7fa4d592b0", cwd: "/elsewhere", age: 10)
        try rollout(id: "01a0cb0d-0000-7712-a933-df7fa4d592b0", cwd: cwd, age: 1, firstLine: "not json")
        let index = makeIndex()
        XCTAssertEqual(index.sessionId(forCwd: cwd, sessionsDir: tempDir), "019caf04-bd2f-74b2-bf87-a687c733ebbb")
        XCTAssertEqual(index.sessionId(forCwd: cwd, sessionsDir: tempDir),
                       Adapters.codexSessionId(forCwd: cwd, sessionsDir: tempDir))
        XCTAssertNil(index.sessionId(forCwd: "/nowhere", sessionsDir: tempDir))
        XCTAssertNil(index.sessionId(forCwd: cwd, sessionsDir: tempDir.appendingPathComponent("missing")))
    }

    /// Every Codex pane polls every 2 s: inside the listing lifetime a repeat
    /// lookup neither walks the tree nor opens a file again.
    func testRepeatLookupsInsideTheLifetimeDoNoFileWork() throws {
        for n in 0..<5 {
            try rollout(id: "019caf04-bd2f-74b2-bf87-a687c733eb0\(n)", cwd: "/p\(n)", age: Double(100 + n))
        }
        let index = makeIndex()
        XCTAssertEqual(index.sessionId(forCwd: "/p4", sessionsDir: tempDir), "019caf04-bd2f-74b2-bf87-a687c733eb04")
        let walks = index.walks, reads = index.firstLineReads
        XCTAssertEqual(walks, 1)
        for _ in 0..<10 {
            _ = index.sessionId(forCwd: "/p4", sessionsDir: tempDir)
            _ = index.sessionId(forCwd: "/p0", sessionsDir: tempDir)
            _ = index.sessionId(forCwd: "/none", sessionsDir: tempDir)
        }
        XCTAssertEqual(index.walks, walks, "no re-walk inside the lifetime")
        XCTAssertEqual(index.firstLineReads, 5, "each rollout's first line is read once, ever (reads after the first lookup: \(reads))")
    }

    /// A session Codex starts later is found once the listing expires, and
    /// only the new file is read.
    func testANewSessionIsFoundAfterTheLifetimeReadingOnlyTheNewFile() throws {
        let cwd = "/proj"
        try rollout(id: "019caf04-bd2f-74b2-bf87-a687c733eb01", cwd: cwd, age: 600)
        let index = makeIndex()
        XCTAssertEqual(index.sessionId(forCwd: cwd, sessionsDir: tempDir), "019caf04-bd2f-74b2-bf87-a687c733eb01")
        let reads = index.firstLineReads
        try rollout(id: "019caf04-bd2f-74b2-bf87-a687c733eb02", cwd: cwd, age: 1)
        now += 4
        XCTAssertEqual(index.sessionId(forCwd: cwd, sessionsDir: tempDir), "019caf04-bd2f-74b2-bf87-a687c733eb01",
                       "inside the lifetime the old listing stands")
        now += 2
        XCTAssertEqual(index.sessionId(forCwd: cwd, sessionsDir: tempDir), "019caf04-bd2f-74b2-bf87-a687c733eb02")
        XCTAssertEqual(index.walks, 2)
        XCTAssertEqual(index.firstLineReads, reads + 1)
    }

    /// Codex may still be writing the first line: an unfinished line is not
    /// remembered as "not a session", so it is found once complete.
    func testAnUnfinishedFirstLineIsReadAgainLater() throws {
        let cwd = "/proj"
        let id = "019caf04-bd2f-74b2-bf87-a687c733eb09"
        let url = try rollout(id: id, cwd: cwd, age: 1, firstLine: #"{"type":"session_meta","payload":{"cwd":"/pr"#,
                              newline: false)
        let index = makeIndex()
        XCTAssertNil(index.sessionId(forCwd: cwd, sessionsDir: tempDir))
        let full = #"{"type":"session_meta","payload":{"cwd":"/proj","id":"\#(id)"}}"# + "\n"
        try full.write(to: url, atomically: true, encoding: .utf8)
        now += 6
        XCTAssertEqual(index.sessionId(forCwd: cwd, sessionsDir: tempDir), id)
    }

    /// Deleted rollouts leave the cache (it never grows without bound).
    func testDeletedRolloutsAreForgotten() throws {
        let gone = try rollout(id: "019caf04-bd2f-74b2-bf87-a687c733eb01", cwd: "/a", age: 10)
        try rollout(id: "019caf04-bd2f-74b2-bf87-a687c733eb02", cwd: "/b", age: 20)
        let index = makeIndex()
        _ = index.sessionId(forCwd: "/zzz", sessionsDir: tempDir)
        XCTAssertEqual(index.cachedFirstLines, 2)
        try FileManager.default.removeItem(at: gone)
        now += 6
        XCTAssertNil(index.sessionId(forCwd: "/a", sessionsDir: tempDir))
        XCTAssertEqual(index.cachedFirstLines, 1)
    }
    /// Codex review: a rollout atomically replaced at the same path (a new
    /// file, a new identity) is read again; an ordinary append keeps the
    /// cached header.
    func testAReplacedRolloutIsReadAgainButAnAppendIsNot() throws {
        let id = "019caf04-bd2f-74b2-bf87-a687c733eb07"
        let url = try rollout(id: id, cwd: "/old", age: 5)
        let index = makeIndex()
        XCTAssertEqual(index.sessionId(forCwd: "/old", sessionsDir: tempDir), id)
        let reads = index.firstLineReads
        let append = try FileHandle(forWritingTo: url)
        try append.seekToEnd()
        try append.write(contentsOf: Data("{\"type\":\"turn\"}\n".utf8))
        try append.close()
        now += 6
        XCTAssertEqual(index.sessionId(forCwd: "/old", sessionsDir: tempDir), id)
        XCTAssertEqual(index.firstLineReads, reads, "an append keeps the cached first line")
        let replaced = #"{"type":"session_meta","payload":{"cwd":"/new","id":"\#(id)"}}"# + "\n"
        try replaced.write(to: url, atomically: true, encoding: .utf8)
        now += 6
        XCTAssertNil(index.sessionId(forCwd: "/old", sessionsDir: tempDir))
        XCTAssertEqual(index.sessionId(forCwd: "/new", sessionsDir: tempDir), id)
        XCTAssertEqual(index.sessionId(forCwd: "/old", sessionsDir: tempDir),
                       Adapters.codexSessionId(forCwd: "/old", sessionsDir: tempDir))
        XCTAssertEqual(index.sessionId(forCwd: "/new", sessionsDir: tempDir),
                       Adapters.codexSessionId(forCwd: "/new", sessionsDir: tempDir))
    }
    /// Codex review: when the filesystem gives no file identity, a cached
    /// first line is never trusted across listings (path-only caching would
    /// miss a same-path replacement).
    func testWithoutFileIdentitiesAReplacedRolloutIsStillSeen() throws {
        let id = "019caf04-bd2f-74b2-bf87-a687c733eb08"
        let url = try rollout(id: id, cwd: "/first", age: 5)
        let index = CodexRolloutIndex(listingLifetime: 5, clock: { [unowned self] in self.now },
                                      lister: { dir in Adapters.codexRolloutsNewestFirst(in: dir).map { ($0.url, nil) } })
        XCTAssertEqual(index.sessionId(forCwd: "/first", sessionsDir: tempDir), id)
        let replaced = #"{"type":"session_meta","payload":{"cwd":"/second","id":"\#(id)"}}"# + "\n"
        try replaced.write(to: url, atomically: true, encoding: .utf8)
        now += 6
        XCTAssertNil(index.sessionId(forCwd: "/first", sessionsDir: tempDir))
        XCTAssertEqual(index.sessionId(forCwd: "/second", sessionsDir: tempDir), id)
    }
}
