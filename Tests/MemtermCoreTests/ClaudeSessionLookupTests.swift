import XCTest
@testable import MemtermCore

/// Codex review 2026-12-27 §4: ClaudeAdapter listed the Claude project
/// directory for every claude pane on every 2 s tick. Lookups for one cwd
/// now share a listing for a window shorter than the tick, so several panes
/// in one folder cost one listing per tick, and the next tick reads again.
final class ClaudeSessionLookupTests: XCTestCase {
    private var tempDir: URL!
    private var now: TimeInterval = 100

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("memterm-claude-lookup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func session(_ cwd: String, _ name: String, age: TimeInterval) throws {
        let dir = tempDir.appendingPathComponent(Adapters.claudeProjectSlug(forCwd: cwd))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(name).jsonl")
        try "{}".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)],
                                              ofItemAtPath: url.path)
    }

    func testOneTicksLookupsForOneFolderShareOneListing() throws {
        try session("/w/a", "old", age: 600)
        try session("/w/a", "new", age: 60)
        let lookup = ClaudeSessionLookup(clock: { [unowned self] in self.now })
        for _ in 0..<3 {
            XCTAssertEqual(lookup.sessionId(forCwd: "/w/a", projectsDir: tempDir), "new")
        }
        XCTAssertEqual(lookup.listings, 1)
        XCTAssertNil(lookup.sessionId(forCwd: "/w/b", projectsDir: tempDir))
        XCTAssertEqual(lookup.listings, 2, "another folder is its own listing")
    }

    func testTheNextTickReadsAgain() throws {
        try session("/w/a", "first", age: 600)
        let lookup = ClaudeSessionLookup(clock: { [unowned self] in self.now })
        XCTAssertEqual(lookup.sessionId(forCwd: "/w/a", projectsDir: tempDir), "first")
        try session("/w/a", "second", age: 1)
        now += ClaudeSessionLookup.window
        XCTAssertEqual(lookup.sessionId(forCwd: "/w/a", projectsDir: tempDir), "second")
        XCTAssertEqual(lookup.listings, 2)
        XCTAssertLessThan(ClaudeSessionLookup.window, 2.0, "shorter than the 2 s poll: per tick, never across ticks")
    }

    func testTheAdapterUsesTheSharedLookup() throws {
        try session("/w/c", "abc", age: 60)
        let before = ClaudeSessionLookup.shared.listings
        let hits = (0..<4).map { _ in Adapters.classify(argv: ["claude"], cwd: "/w/c", claudeProjectsDir: tempDir) }
        XCTAssertEqual(hits.map { $0?.state["sessionId"] }, Array(repeating: "abc", count: 4))
        XCTAssertEqual(ClaudeSessionLookup.shared.listings - before, 1)
    }
}
