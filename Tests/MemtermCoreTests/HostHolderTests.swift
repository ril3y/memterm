import XCTest
@testable import MemtermCore

/// Founder decision 2026-12-07 (after herdr): a Hosts tab's shell is held on
/// the host, so agents keep running across link drops and memterm quits.
final class HostHolderTests: XCTestCase {
    private var python: String? {
        ["/usr/bin/python3", "/opt/homebrew/bin/python3"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func tempDir() throws -> String {
        // Short: a Unix socket path must fit 104 bytes.
        let dir = "/tmp/mth-" + String(UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        return dir
    }

    private func run(_ command: String, env extra: [String: String]) throws -> (Int32, Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = ProcessInfo.processInfo.environment.merging(extra) { $1 }
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }

    /// The keeper's own behavior: sessions survive a dropped client, reattach
    /// replays and keeps the same shell, exit status passes through (255
    /// mapped), kill ends a detached session, alternate-screen replay.
    func testKeeperBehavior() throws {
        guard let python else { throw XCTSkip("no python3") }
        let dir = try tempDir()
        let source = dir + "/holder.py"
        try HostHolder.source.write(toFile: source, atomically: true, encoding: .utf8)
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/holder_checks.py").path
        let (status, data) = try run("\(python) -u \(HostHolder.quote(script)); r=$?; pkill -f 'MEMTERM_HOLDER_DIR=' >/dev/null 2>&1; exit $r",
                                     env: ["MEMTERM_HOLDER_SOURCE": source])
        let output = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(status, 0, output)
        XCTAssertTrue(output.contains("ALL PASS"), output)
    }

    /// The exact remote commands memterm sends, run through sh as a login
    /// shell would: list with no keeper running is an empty list (nothing
    /// started), and kill of an unknown id finds nothing.
    func testRemoteCommandsRunThroughSh() throws {
        guard python != nil else { throw XCTSkip("no python3") }
        let dir = try tempDir()
        let env = ["MEMTERM_HOLDER_DIR": dir]
        let (status, data) = try run(HostHolder.listCommand(), env: env)
        XCTAssertEqual(status, 0)
        XCTAssertEqual(HostHolder.parseList(data), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/sock"), "list must not start a keeper")
        let (killStatus, killData) = try run(HostHolder.killCommand(id: "AB-12")!, env: env)
        XCTAssertEqual(killStatus, 0)
        XCTAssertTrue(String(decoding: killData, as: UTF8.self).contains(#""found": false"#))
    }

    func testIdsAndCommandsRefuseUnsafeInput() {
        XCTAssertTrue(HostHolder.isSessionId("8AD6ADF0-1A2B-4C3D-9E8F-0123456789AB"))
        XCTAssertFalse(HostHolder.isSessionId("../x"))
        XCTAssertFalse(HostHolder.isSessionId(""))
        XCTAssertFalse(HostHolder.isSessionId("a b"))
        XCTAssertNil(HostHolder.attachCommand(id: "a;b", cwd: "/", replay: 0))
        XCTAssertNil(HostHolder.killCommand(id: "$(x)"))
        // A folder with a quote stays one argument.
        let command = HostHolder.attachCommand(id: "p1", cwd: "/srv/it's here", replay: 100)!
        XCTAssertTrue(command.contains(#"'/srv/it'\''s here'"#), command)
    }

    func testParseListRejectsJunk() {
        XCTAssertNil(HostHolder.parseList(Data("Welcome to zeus\n".utf8)))
        XCTAssertNil(HostHolder.parseList(Data(#"{"ok":true,"v":1,"sessions":[{"id":"../x","pid":1,"created":0,"title":"","attached":0,"cwd":"","cmd":[]}]}"#.utf8)))
        let good = HostHolder.parseList(Data(#"{"ok":true,"v":1,"sessions":[{"id":"p1","pid":7,"created":5,"title":"✳ fix","attached":0,"cwd":"/home/r","cmd":["hermes"],"shell":["-zsh"]}]}"#.utf8))
        XCTAssertEqual(good?.first?.cmd, ["hermes"])
    }

    /// Restore Sessions (founder decision 2026-12-08): the keeper reports
    /// each session's agent and the agents whose sessions are gone.
    func testListingCarriesAgentsAndGoneSessions() {
        let reply = #"{"ok":true,"v":2,"sessions":[{"id":"p1","pid":7,"created":5,"title":"","attached":0,"cwd":"/h","cmd":["-bash"],"agent":{"kind":"claude","resume":"claude --resume 11111111-2222-3333-4444-555555555555","cwd":"/h/g2neo","at":1}}],"gone":[{"id":"p2","kind":"codex","resume":"codex resume --last","cwd":"/h/x","at":2},{"id":"../bad","kind":"codex","resume":"codex resume --last","cwd":"/","at":3}]}"#
        let listing = HostHolder.parseListing(Data(reply.utf8))
        XCTAssertEqual(listing?.sessions.first?.agent?.kind, "claude")
        XCTAssertEqual(listing?.gone.map(\.id), ["p2"], "unsafe ids are dropped")
        // A v1 keeper: no agents, nothing gone.
        let old = HostHolder.parseListing(Data(#"{"ok":true,"v":1,"sessions":[{"id":"p1","pid":7,"created":5,"title":"","attached":0,"cwd":"/h","cmd":["-bash"]}]}"#.utf8))
        XCTAssertNil(old?.sessions.first?.agent)
        XCTAssertEqual(old?.gone, [])
    }

    func testReviveReplies() {
        XCTAssertEqual(HostHolder.parseRevive(Data(#"{"ok": true, "v": 2, "state": "started"}"#.utf8)), "started")
        XCTAssertNil(HostHolder.parseRevive(Data(#"{"ok": false, "error": "unknown op"}"#.utf8)))
        XCTAssertNil(HostHolder.parseRevive(Data(#"{"ok": true, "state": "exploded"}"#.utf8)))
        XCTAssertNil(HostHolder.reviveCommand(id: "a;b"))
        XCTAssertNotNil(HostHolder.reviveCommand(id: "snow-g2neo-claude-a"))
    }

    /// With no keeper running (the host restarted), list still reports what
    /// it remembered, and revive starts a keeper.
    func testGoneAgentsAreReportedWithoutAKeeper() throws {
        let dir = try tempDir()
        let record = #"{"p9": {"kind": "hermes", "resume": "hermes --continue", "cwd": "/tmp", "at": 1}, "bad": {"kind": "x", "resume": "rm -rf ~", "cwd": "/"}}"#
        try record.write(toFile: dir + "/agents.json", atomically: true, encoding: .utf8)
        let (status, data) = try run(HostHolder.listCommand(), env: ["MEMTERM_HOLDER_DIR": dir])
        XCTAssertEqual(status, 0)
        XCTAssertEqual(HostHolder.parseListing(data)?.gone.map(\.id), ["p9"], "a record that isn't a known resume command is ignored")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/sock"))
    }
}
