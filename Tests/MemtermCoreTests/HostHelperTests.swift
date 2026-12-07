import XCTest
@testable import MemtermCore

/// FR-68/69: the shipped POSIX helper, executed for real under dash (strict
/// POSIX) and /bin/sh, against temp directories and fixture /proc trees.
/// Never touches a real host, ~/.ssh, ~/.codex or ~/.claude.
final class HostHelperTests: XCTestCase {
    private var tempDir: URL!
    private var helper: URL!
    private static let shells = ["/bin/dash", "/bin/sh"].filter { FileManager.default.isExecutableFile(atPath: $0) }

    override func setUpWithError() throws {
        // Resolved physical path (macOS /var → /private/var), as enrollment
        // would store it.
        let tmp = FileManager.default.temporaryDirectory.path
        let base = URL(fileURLWithPath: realpath(tmp, nil).map { p in defer { free(p) }; return String(cString: p) } ?? tmp)
        tempDir = base.appendingPathComponent("memterm-helper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        helper = tempDir.appendingPathComponent("helper.sh")
        try HostHelperScript.source.write(to: helper, atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func run(_ shell: String, _ request: HostHelperRequest, env: [String: String] = [:]) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = [helper.path]
        var environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": tempDir.path]
        environment.merge(env) { $1 }
        p.environment = environment
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        try p.run()
        input.fileHandleForWriting.write(try request.encode())
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return data
    }

    private func call(_ shell: String, _ request: HostHelperRequest, env: [String: String] = [:]) throws -> HostHelperResponse {
        try HostHelperResponse.parse(try run(shell, request, env: env))
    }

    private func runRaw(_ shell: String, _ bytes: Data, env: [String: String] = [:]) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = [helper.path]
        var environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": tempDir.path]
        environment.merge(env) { $1 }
        p.environment = environment
        let i = Pipe(), o = Pipe()
        p.standardInput = i
        p.standardOutput = o
        p.standardError = FileHandle.nullDevice
        try p.run()
        i.fileHandleForWriting.write(bytes)
        try i.fileHandleForWriting.close()
        let out = o.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return out
    }

    private let ws = "0c7d9a42-5b1e-4f3a-8d2c-9e6b1a4f7c33"

    /// Initializes a store and returns its id.
    private func initStore(_ shell: String, _ root: URL) throws -> String {
        try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        return try XCTUnwrap(call(shell, HostHelperRequest(op: "store-init", fields: [("root", root.path)])).value("store_id"))
    }

    private func publish(_ shell: String, _ root: URL, _ store: String, rev: Int, _ body: String) throws -> HostHelperResponse {
        try call(shell, HostHelperRequest(op: "store-publish",
                                          fields: [("root", root.path), ("store", store), ("ws", ws), ("rev", String(rev))],
                                          payload: Data(body.utf8)))
    }

    private func mode(_ path: String) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? Int) ?? -1
    }

    // MARK: protocol parsing

    func testParserAcceptsFramesWithAnyBytesAndRejectsNoise() throws {
        let ok = Data("B mth1\nF path 6\n/a\nb c\nF cap 3\nps \nE 2\n".utf8)
        let r = try HostHelperResponse.parse(ok)
        XCTAssertEqual(r.value("path"), "/a\nb c")
        XCTAssertEqual(r.values("cap"), ["ps "])
        for bad in ["Welcome to QNAP!\nB mth1\nE 0\n",   // login banner
                    "B mth1\nF path 9\n/a\nE 1\n",         // truncated body
                    "B mth1\nF path 2\n/a\nE 2\n",         // count mismatch
                    "B mth1\nF path 2\n/a\nE 1\nextra",    // trailing bytes
                    "B mth1\nF Path 2\n/a\nE 1\n",         // bad key
                    "B mth1\nF path -1\n\nE 1\n",          // bad length
                    "B mth1\nF path 2\n/a\n"] {            // no end marker
            XCTAssertThrowsError(try HostHelperResponse.parse(Data(bad.utf8)), bad.debugDescription)
        }
        XCTAssertThrowsError(try HostHelperResponse.parse(Data("B mth1\nF error 4\nnope\nE 1\n".utf8))) {
            XCTAssertEqual($0 as? HostHelperError, .helper("nope"))
        }
    }

    func testRequestsRefuseUnknownKeysControlsAndMultilinePayloads() {
        XCTAssertThrowsError(try HostHelperRequest(op: "store-read", fields: [("cmd", "x")]).encode())
        XCTAssertThrowsError(try HostHelperRequest(op: "store-read", fields: [("root", "/a\nb")]).encode())
        XCTAssertThrowsError(try HostHelperRequest(op: "Store Read").encode())
        XCTAssertThrowsError(try HostHelperRequest(op: "store-publish", payload: Data("{\n}".utf8)).encode())
        XCTAssertEqual(try HostHelperRequest(op: "store-publish", fields: [("rev", "1")], payload: Data("{}".utf8)).encode(),
                       Data("store-publish\nrev=1\nlen=2\n\n{}\n".utf8))
    }

    func testStorageClassification() {
        XCTAssertEqual(HostStorageClass.classify(fstype: "rootfs"), .volatile)
        XCTAssertEqual(HostStorageClass.classify(fstype: "tmpfs"), .volatile)
        XCTAssertEqual(HostStorageClass.classify(fstype: "ext4"), .persistentCandidate)
        XCTAssertEqual(HostStorageClass.classify(fstype: "apfs"), .persistentCandidate)
        XCTAssertEqual(HostStorageClass.classify(fstype: "overlay"), .unverified)
        XCTAssertEqual(HostStorageClass.classify(fstype: nil), .unverified)
    }

    // MARK: the real helper

    func testHelloReportsProtocolAndCapabilities() throws {
        for shell in Self.shells {
            let r = try call(shell, HostHelperRequest(op: "hello"))
            XCTAssertEqual(r.value("proto"), "1", shell)
            XCTAssertEqual(r.value("os"), "Darwin", shell)
            XCTAssertEqual(r.value("uid"), String(getuid()), shell)
            XCTAssertTrue(r.capabilities.contains("ps"), shell)
            XCTAssertNotNil(r.value("boot_id"), shell)
        }
    }

    func testHelloReadsTheLinuxBootIdFromProc() throws {
        let proc = tempDir.appendingPathComponent("proc")
        try FileManager.default.createDirectory(at: proc.appendingPathComponent("sys/kernel/random"),
                                                withIntermediateDirectories: true)
        try "3f1e5c2a-9b7d-4e1f-8a6c-0d2b4f6e8a1c\n".write(to: proc.appendingPathComponent("sys/kernel/random/boot_id"),
                                                           atomically: true, encoding: .utf8)
        for shell in Self.shells {
            let r = try call(shell, HostHelperRequest(op: "hello"), env: ["MTH_PROC": proc.path])
            XCTAssertEqual(r.value("boot_id"), "3f1e5c2a-9b7d-4e1f-8a6c-0d2b4f6e8a1c", shell)
        }
    }

    func testStorageOnThisMacResolvesTheMountAndType() throws {
        for shell in Self.shells {
            let missing = tempDir.appendingPathComponent("not/yet/here").path
            let r = try call(shell, HostHelperRequest(op: "storage", fields: [("path", missing)]))
            XCTAssertEqual(r.value("resolved"), tempDir.path, shell)
            XCTAssertEqual(r.value("exists"), "no", shell)
            XCTAssertEqual(HostStorageClass.classify(fstype: r.value("fstype")), .persistentCandidate, shell)
        }
    }

    func testStorageFindsTheQnapRamRootAndAPersistentShare() throws {
        // The founder's NAS: / is rootfs (RAM); /share/CACHEDEV1_DATA is ext4.
        let share = tempDir.appendingPathComponent("share/CACHEDEV1_DATA/work")
        let root = tempDir.appendingPathComponent("root/.codex")
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let proc = tempDir.appendingPathComponent("proc/self")
        try FileManager.default.createDirectory(at: proc, withIntermediateDirectories: true)
        let sharePoint = tempDir.appendingPathComponent("share/CACHEDEV1_DATA").path
        try """
        1 0 0:1 / / rw - rootfs rootfs rw,size=24628028k
        30 1 253:0 / \(sharePoint) rw,relatime - ext4 /dev/mapper/cachedev1 rw,data=ordered
        31 1 0:5 / \(tempDir.path)/space\\040dir rw - tmpfs tmpfs rw

        """.write(to: proc.appendingPathComponent("mountinfo"), atomically: true, encoding: .utf8)
        let env = ["MTH_PROC": tempDir.appendingPathComponent("proc").path]
        for shell in Self.shells {
            let s = try call(shell, HostHelperRequest(op: "storage", fields: [("path", share.path)]), env: env)
            XCTAssertEqual(s.value("mountpoint"), sharePoint, shell)
            XCTAssertEqual(s.value("fstype"), "ext4", shell)
            let r = try call(shell, HostHelperRequest(op: "storage", fields: [("path", root.path)]), env: env)
            XCTAssertEqual(r.value("mountpoint"), "/", shell)
            XCTAssertEqual(HostStorageClass.classify(fstype: r.value("fstype")), .volatile, shell)
        }
        // An escaped space in a mount point is decoded before matching.
        let spaced = tempDir.appendingPathComponent("space dir/x")
        try FileManager.default.createDirectory(at: spaced, withIntermediateDirectories: true)
        let sp = try call("/bin/sh", HostHelperRequest(op: "storage", fields: [("path", spaced.path)]), env: env)
        XCTAssertEqual(sp.value("fstype"), "tmpfs")
    }

    func testStoreInitIsPrivateStableAndNeverCreatesTheParent() throws {
        for shell in Self.shells {
            let root = tempDir.appendingPathComponent("store-\(shell.hasSuffix("dash") ? "d" : "s")/.memterm")
            // Parent missing: refused, nothing created.
            XCTAssertThrowsError(try call(shell, HostHelperRequest(op: "store-init", fields: [("root", root.path)]))) {
                XCTAssertEqual($0 as? HostHelperError, .helper("store parent missing"))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
            try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
            let a = try call(shell, HostHelperRequest(op: "store-init", fields: [("root", root.path)]))
            let b = try call(shell, HostHelperRequest(op: "store-init", fields: [("root", root.path)]))
            let id = try XCTUnwrap(a.value("store_id"))
            XCTAssertTrue(HostRecord.isUUID(id), shell)
            XCTAssertEqual(b.value("store_id"), id, "the store id is created once")
            XCTAssertTrue(a.capabilities.contains("exclusive_link"), shell)
            for dir in ["", "/hosts", "/hosts/v1", "/hosts/v1/workspaces"] {
                XCTAssertEqual(mode(root.path + dir), 0o700, dir)
            }
            XCTAssertEqual(mode(root.path + "/store-id"), 0o600)
        }
    }

    func testStoreRefusesSymlinksUnsafePathsAndLooseModes() throws {
        let real = tempDir.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = tempDir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let shell = "/bin/dash"
        XCTAssertThrowsError(try call(shell, HostHelperRequest(op: "store-init", fields: [("root", link.path + "/.memterm")])))
        for bad in ["relative", tempDir.path + "/a/../b", tempDir.path + "/", "/"] {
            XCTAssertThrowsError(try call(shell, HostHelperRequest(op: "store-init", fields: [("root", bad)])), bad)
        }
        // A pre-existing store root someone else can read is refused.
        let loose = tempDir.appendingPathComponent("loose")
        try FileManager.default.createDirectory(at: loose, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        XCTAssertThrowsError(try call(shell, HostHelperRequest(op: "store-init", fields: [("root", loose.path)]))) {
            XCTAssertEqual($0 as? HostHelperError, .helper("store root not private"))
        }
        // Unknown request keys are refused before anything runs.
        let unknown = try run(shell, HostHelperRequest(op: "hello"))
        XCTAssertNoThrow(try HostHelperResponse.parse(unknown))
        var raw = try HostHelperRequest(op: "store-list", fields: [("root", real.path)]).encode()
        raw.insert(contentsOf: Data("cmd=rm -rf x\n".utf8), at: raw.firstIndex(of: 10)! + 1)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = [helper.path]
        let i = Pipe(), o = Pipe()
        p.standardInput = i
        p.standardOutput = o
        try p.run()
        i.fileHandleForWriting.write(raw)
        try i.fileHandleForWriting.close()
        let out = o.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertThrowsError(try HostHelperResponse.parse(out)) {
            XCTAssertEqual($0 as? HostHelperError, .helper("unknown request key"))
        }
    }

    func testPublishIsExclusiveAndReadbackReturnsTheExactBytes() throws {
        for shell in Self.shells {
            let root = tempDir.appendingPathComponent("pub-\(shell.hasSuffix("dash") ? "d" : "s")")
            let store = try initStore(shell, root)
            let body = #"{"a":"quote \" and \\ backslash","b":"é"}"#
            XCTAssertEqual(try publish(shell, root, store, rev: 1, body).value("result"), "published", shell)
            XCTAssertEqual(try publish(shell, root, store, rev: 1, "{}").value("result"), "taken",
                           "a claimed revision is never replaced")
            let read = try call(shell, HostHelperRequest(op: "store-read",
                                                         fields: [("root", root.path), ("store", store), ("ws", ws), ("rev", "1")]))
            XCTAssertEqual(read.data("data"), Data(body.utf8), shell)
            let wsDir = root.appendingPathComponent("hosts/v1/workspaces/\(ws)")
            XCTAssertEqual(mode(wsDir.appendingPathComponent("rev-000000001.json").path), 0o600)
            _ = try publish(shell, root, store, rev: 2, "{}")
            let list = try call(shell, HostHelperRequest(op: "store-list", fields: [("root", root.path), ("store", store)]))
            XCTAssertEqual(list.values("entry").sorted(), ["\(ws)/rev-000000001.json", "\(ws)/rev-000000002.json"])
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: wsDir.path).filter { $0.hasPrefix(".stage") },
                           [], "no staging file is left behind")
        }
    }

    func testPublishOverADirectoryIsAStorageFaultNotAWin() throws {
        let root = tempDir.appendingPathComponent("dirfault")
        let store = try initStore("/bin/dash", root)
        let wsDir = root.appendingPathComponent("hosts/v1/workspaces/\(ws)")
        try FileManager.default.createDirectory(at: wsDir.appendingPathComponent("rev-000000001.json"),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wsDir.path)
        XCTAssertThrowsError(try publish("/bin/dash", root, store, rev: 1, "{}")) {
            XCTAssertEqual($0 as? HostHelperError, .helper("revision path occupied"))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(
            atPath: wsDir.appendingPathComponent("rev-000000001.json").path), [])
    }

    func testOperationsRefuseAReplacedStoreAndLeaveBothUntouched() throws {
        let shell = "/bin/dash"
        let root = tempDir.appendingPathComponent("swap/.memterm")
        let storeA = try initStore(shell, root)
        _ = try publish(shell, root, storeA, rev: 1, #"{"from":"A"}"#)
        // Another valid store is mounted at the same path.
        let aside = tempDir.appendingPathComponent("swap/.memterm-A")
        try FileManager.default.moveItem(at: root, to: aside)
        let storeB = try initStore(shell, root)
        _ = try call(shell, HostHelperRequest(op: "store-publish",
                                              fields: [("root", root.path), ("store", storeB), ("ws", ws), ("rev", "1")],
                                              payload: Data(#"{"from":"B"}"#.utf8)))
        for request in [
            HostHelperRequest(op: "store-publish", fields: [("root", root.path), ("store", storeA), ("ws", ws), ("rev", "2")],
                              payload: Data("{}".utf8)),
            HostHelperRequest(op: "store-prune", fields: [("root", root.path), ("store", storeA), ("ws", ws),
                                                          ("head", "rev-000000001.json"), ("keep", "1"),
                                                          ("name", "rev-000000001.json")]),
            HostHelperRequest(op: "store-read", fields: [("root", root.path), ("store", storeA), ("ws", ws), ("rev", "1")]),
        ] {
            XCTAssertThrowsError(try call(shell, request)) { XCTAssertEqual($0 as? HostHelperError, .helper("different store")) }
        }
        let bDir = root.appendingPathComponent("hosts/v1/workspaces/\(ws)")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: bDir.path).sorted(), ["rev-000000001.json"])
        XCTAssertEqual(try String(contentsOf: bDir.appendingPathComponent("rev-000000001.json"), encoding: .utf8), #"{"from":"B"}"#)
        XCTAssertEqual(try String(contentsOf: aside.appendingPathComponent("hosts/v1/workspaces/\(ws)/rev-000000001.json"),
                                  encoding: .utf8), #"{"from":"A"}"#)
    }

    func testAnIntermediateSymlinkOrAclAfterInitIsRefused() throws {
        let shell = "/bin/dash"
        let root = tempDir.appendingPathComponent("chain/.memterm")
        let store = try initStore(shell, root)
        let v1 = root.appendingPathComponent("hosts/v1")
        let moved = tempDir.appendingPathComponent("chain/v1-real")
        try FileManager.default.moveItem(at: v1, to: moved)
        try FileManager.default.createSymbolicLink(at: v1, withDestinationURL: moved)
        XCTAssertThrowsError(try publish(shell, root, store, rev: 1, "{}")) {
            XCTAssertEqual($0 as? HostHelperError, .helper("store not private"))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: moved.appendingPathComponent("workspaces").path), [])
        try FileManager.default.removeItem(at: v1)
        try FileManager.default.moveItem(at: moved, to: v1)
        XCTAssertNoThrow(try publish(shell, root, store, rev: 1, "{}"))
        // An ACL granting someone else access voids the private check.
        let acl = Process()
        acl.executableURL = URL(fileURLWithPath: "/bin/chmod")
        acl.arguments = ["+a", "everyone allow list,search", root.appendingPathComponent("hosts").path]
        try acl.run()
        acl.waitUntilExit()
        XCTAssertThrowsError(try publish(shell, root, store, rev: 2, "{}")) {
            XCTAssertEqual($0 as? HostHelperError, .helper("store not private"))
        }
    }

    private func digestOf(_ url: URL) throws -> String { HostRecord.digest(of: try Data(contentsOf: url)) }

    func testPruneIsBoundToTheVerifiedHeadAndPredecessorBytes() throws {
        let shell = "/bin/dash"
        let root = tempDir.appendingPathComponent("prune")
        let store = try initStore(shell, root)
        for rev in 1...4 { _ = try publish(shell, root, store, rev: rev, #"{"revision":\#(rev)}"#) }
        let wsDir = root.appendingPathComponent("hosts/v1/workspaces/\(ws)")
        func url(_ n: Int) -> URL { wsDir.appendingPathComponent(String(format: "rev-%09d.json", n)) }
        func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: wsDir.path).sorted() }
        func prune(head: Int, keep: Int, digest: String, pdigest: String?, _ ns: [Int]) throws -> HostHelperResponse {
            var fields: [(key: String, value: String)] = [("root", root.path), ("store", store), ("ws", ws),
                                                          ("head", String(format: "rev-%09d.json", head)),
                                                          ("keep", String(keep)), ("digest", digest)]
            if let pdigest { fields.append(("pdigest", pdigest)) }
            fields += ns.map { ("name", String(format: "rev-%09d.json", $0)) }
            return try call(shell, HostHelperRequest(op: "store-prune", fields: fields))
        }
        let d4 = try digestOf(url(4)), d3 = try digestOf(url(3))
        // Even if asked, the head and its verified predecessor stay.
        let r = try prune(head: 4, keep: 2, digest: d4, pdigest: d3, [1, 3, 4])
        XCTAssertEqual(r.values("removed"), ["rev-000000001.json"])
        XCTAssertEqual(r.values("protected"), ["rev-000000003.json", "rev-000000004.json"])
        // Same number, different bytes (a restore): the stale prune is refused.
        try Data(#"{"revision":4,"restored":true}"#.utf8).write(to: url(4))
        XCTAssertThrowsError(try prune(head: 4, keep: 2, digest: d4, pdigest: d3, [2])) {
            XCTAssertEqual($0 as? HostHelperError, .helper("head changed"))
        }
        // A divergent predecessor is refused too.
        let newD4 = try digestOf(url(4))
        try Data(#"{"revision":3,"other":true}"#.utf8).write(to: url(3))
        XCTAssertThrowsError(try prune(head: 4, keep: 2, digest: newD4, pdigest: d3, [2])) {
            XCTAssertEqual($0 as? HostHelperError, .helper("predecessor changed"))
        }
        XCTAssertEqual(try names(), ["rev-000000002.json", "rev-000000003.json", "rev-000000004.json"])
        // Rollback to rev 2: a prune for head 4 does nothing.
        try FileManager.default.removeItem(at: url(4))
        try FileManager.default.removeItem(at: url(3))
        XCTAssertThrowsError(try prune(head: 4, keep: 2, digest: newD4, pdigest: d3, [2])) {
            XCTAssertEqual($0 as? HostHelperError, .helper("head changed"))
        }
        XCTAssertEqual(try names(), ["rev-000000002.json"])
        // A tombstone head (the Mac decoded it) keeps only itself.
        _ = try publish(shell, root, store, rev: 3, #"{"state":"deleted"}"#)
        let purge = try prune(head: 3, keep: 1, digest: try digestOf(url(3)), pdigest: nil, [2])
        XCTAssertEqual(purge.values("removed"), ["rev-000000002.json"])
        XCTAssertEqual(try names(), ["rev-000000003.json"])
    }

    func testANonFileRevisionEntryStopsThePrune() throws {
        let shell = "/bin/dash"
        let root = tempDir.appendingPathComponent("prune-dir")
        let store = try initStore(shell, root)
        _ = try publish(shell, root, store, rev: 1, "{}")
        _ = try publish(shell, root, store, rev: 3, "{}")
        let wsDir = root.appendingPathComponent("hosts/v1/workspaces/\(ws)")
        try FileManager.default.createDirectory(at: wsDir.appendingPathComponent("rev-000000002.json"),
                                                withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try call(shell, HostHelperRequest(op: "store-prune", fields: [
            ("root", root.path), ("store", store), ("ws", ws), ("head", "rev-000000003.json"), ("keep", "2"),
            ("digest", try digestOf(wsDir.appendingPathComponent("rev-000000003.json"))),
            ("pdigest", String(repeating: "0", count: 64)), ("name", "rev-000000001.json")]))) {
            XCTAssertEqual($0 as? HostHelperError, .helper("invalid revision entry"))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: wsDir.appendingPathComponent("rev-000000001.json").path))
    }

    private func fakeSync(_ body: String) throws -> String {
        let bin = tempDir.appendingPathComponent("syncbin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let tool = bin.appendingPathComponent("sync")
        try ("#!/bin/sh\n" + body + "\n").write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        return bin.path + ":/usr/bin:/bin:/usr/sbin:/sbin"
    }

    func testAFailedFlushOfTheStagedFilePublishesNothing() throws {
        let shell = "/bin/dash"
        let root = tempDir.appendingPathComponent("syncfail")
        let store = try initStore(shell, root)
        // Scoped sync works for "/" but fails on our file: a real failure.
        let path = try fakeSync(#"[ "$1" = -f ] && [ "$2" = / ] && exit 0; exit 1"#)
        XCTAssertThrowsError(try call(shell, HostHelperRequest(op: "store-publish",
            fields: [("root", root.path), ("store", store), ("ws", ws), ("rev", "1")], payload: Data("{}".utf8)),
            env: ["PATH": path])) {
            XCTAssertEqual($0 as? HostHelperError, .helper("sync failed"))
        }
        let wsDir = root.appendingPathComponent("hosts/v1/workspaces/\(ws)")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: wsDir.path), [], "no revision, no staging")
    }

    func testAFailedDirectoryFlushAfterLinkingIsUncertainAndKeepsTheFile() throws {
        let shell = "/bin/dash"
        let root = tempDir.appendingPathComponent("syncdir")
        let store = try initStore(shell, root)
        let path = try fakeSync(#"[ "$1" = -f ] && [ -d "$2" ] && [ "$2" != / ] && exit 1; exit 0"#)
        let r = try call(shell, HostHelperRequest(op: "store-publish",
            fields: [("root", root.path), ("store", store), ("ws", ws), ("rev", "1")], payload: Data("{}".utf8)),
            env: ["PATH": path])
        XCTAssertEqual(r.value("result"), "uncertain")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("hosts/v1/workspaces/\(ws)/rev-000000001.json").path))
        // No scoped sync at all: a working full sync stands in.
        let noScoped = try fakeSync(#"[ "$1" = -f ] && exit 2; exit 0"#)
        XCTAssertEqual(try call(shell, HostHelperRequest(op: "store-publish",
            fields: [("root", root.path), ("store", store), ("ws", ws), ("rev", "2")], payload: Data("{}".utf8)),
            env: ["PATH": noScoped]).value("result"), "published")
    }

    func testAMissingDirectoryBelowAFileOrDanglingLinkIsUnusable() throws {
        let shell = "/bin/dash"
        let file = tempDir.appendingPathComponent("codex-file")
        try Data().write(to: file)
        let underFile = try call(shell, HostHelperRequest(op: "storage", fields: [("path", file.path + "/sessions")]))
        XCTAssertEqual(underFile.value("unusable"), "notdir")
        XCTAssertEqual(HostStorageClass.classify(response: underFile), .unverified)
        let link = tempDir.appendingPathComponent("codex-link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/nonexistent/memterm-y")
        let underLink = try call(shell, HostHelperRequest(op: "storage", fields: [("path", link.path + "/sessions")]))
        XCTAssertEqual(underLink.value("unusable"), "dangling")
    }

    func testTruncatedRequestsAndPayloadsAreNeverActedOn() throws {
        let shell = "/bin/dash"
        let root = tempDir.appendingPathComponent("trunc")
        let store = try initStore(shell, root)
        for rev in 1...3 { _ = try publish(shell, root, store, rev: rev, "{}") }
        // A prune cut off before its blank terminator.
        let cut = "store-prune\nroot=\(root.path)\nstore=\(store)\nws=\(ws)\nhead=rev-000000003.json\nkeep=2\nname=rev-000000001.json\n"
        XCTAssertThrowsError(try HostHelperResponse.parse(try runRaw(shell, Data(cut.utf8)))) {
            XCTAssertEqual($0 as? HostHelperError, .helper("incomplete request"))
        }
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("hosts/v1/workspaces/\(ws)/rev-000000001.json").path))
        // A payload without its final newline.
        let partial = "store-publish\nroot=\(root.path)\nstore=\(store)\nws=\(ws)\nrev=4\nlen=2\n\n{}"
        XCTAssertThrowsError(try HostHelperResponse.parse(try runRaw(shell, Data(partial.utf8)))) {
            XCTAssertEqual($0 as? HostHelperError, .helper("incomplete payload"))
        }
        // A wrong length.
        let wrong = "store-publish\nroot=\(root.path)\nstore=\(store)\nws=\(ws)\nrev=4\nlen=5\n\n{}\n"
        XCTAssertThrowsError(try HostHelperResponse.parse(try runRaw(shell, Data(wrong.utf8)))) {
            XCTAssertEqual($0 as? HostHelperError, .helper("length mismatch"))
        }
        // A non-canonical revision (leading zero would be octal).
        XCTAssertThrowsError(try call(shell, HostHelperRequest(op: "store-read",
                                                               fields: [("root", root.path), ("store", store), ("ws", ws), ("rev", "010")]))) {
            XCTAssertEqual($0 as? HostHelperError, .helper("bad revision"))
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("hosts/v1/workspaces/\(ws)/rev-000000004.json").path))
    }

    func testARevisionWithAnEmbeddedNulIsRefusedNotAltered() throws {
        let shell = "/bin/dash"
        let root = tempDir.appendingPathComponent("nul")
        let store = try initStore(shell, root)
        _ = try publish(shell, root, store, rev: 1, "{}")
        let file = root.appendingPathComponent("hosts/v1/workspaces/\(ws)/rev-000000001.json")
        try Data([0x7b, 0x22, 0x61, 0x00, 0x22, 0x7d]).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertThrowsError(try call(shell, HostHelperRequest(op: "store-read",
                                                               fields: [("root", root.path), ("store", store), ("ws", ws), ("rev", "1")]))) {
            XCTAssertEqual($0 as? HostHelperError, .helper("corrupt revision"))
        }
    }

    func testStorageReportsUnusableProviderRootsAndMatchesMountsLiterally() throws {
        let shell = "/bin/dash"
        let dangling = tempDir.appendingPathComponent("codex-home")
        try FileManager.default.createSymbolicLink(atPath: dangling.path, withDestinationPath: "/nonexistent/memterm-x")
        let d = try call(shell, HostHelperRequest(op: "storage", fields: [("path", dangling.path)]))
        XCTAssertEqual(d.value("unusable"), "dangling")
        XCTAssertEqual(HostStorageClass.classify(response: d), .unverified)
        let file = tempDir.appendingPathComponent("plainfile")
        try Data().write(to: file)
        XCTAssertEqual(try call(shell, HostHelperRequest(op: "storage", fields: [("path", file.path)])).value("unusable"), "notdir")
        // macOS fallback with a mount point holding regex punctuation, via
        // stand-in df/mount on PATH.
        let bin = tempDir.appendingPathComponent("fakebin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let odd = "/Volumes/a.b [x]*(y)"
        try """
        #!/bin/sh
        echo 'Filesystem 512-blocks Used Available Capacity Mounted on'
        echo '/dev/disk9s1 100 50 50 50%    \(odd)'

        """.write(to: bin.appendingPathComponent("df"), atomically: true, encoding: .utf8)
        try """
        #!/bin/sh
        echo '/dev/disk8s1 on /Volumes/aXb [x]*(y) (apfs, local)'
        echo '/dev/disk9s1 on \(odd) (exfat, local, nodev)'

        """.write(to: bin.appendingPathComponent("mount"), atomically: true, encoding: .utf8)
        for tool in ["df", "mount"] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent(tool).path)
        }
        let r = try call(shell, HostHelperRequest(op: "storage", fields: [("path", tempDir.path)]),
                         env: ["PATH": bin.path + ":/usr/bin:/bin:/usr/sbin:/sbin"])
        XCTAssertEqual(r.value("mountpoint"), odd)
        XCTAssertEqual(r.value("fstype"), "exfat")
    }
}
