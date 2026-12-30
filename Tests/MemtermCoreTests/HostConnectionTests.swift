import XCTest
@testable import MemtermCore

/// Hosts tabs (2026-12-07 slice): one memterm-owned SSH connection per
/// enrolled host, which panes and helper jobs (image paste) share.
final class HostConnectionTests: XCTestCase {
    /// The real lock helper: the memterm binary `swift build` produced.
    static let memtermBinary = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/debug/memterm").path
    static var lockCommand: [String] { [memtermBinary, "--hosts-lock"] }

    override func setUpWithError() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: Self.memtermBinary), "build memterm first")
    }

    private func row(user: String = "root", host: String = "192.168.1.113", port: Int = 22,
                     alias: String? = nil, root: String = "~/.memterm") -> HostEnrollmentRow {
        HostEnrollmentRow(id: "E1", label: "nas", user: user, hostname: host, port: port, sshAlias: alias,
                          storeRoot: root, storeId: nil, reconnectPaused: false)
    }

    func testAddHostAcceptsUserHostPortOrAnAlias() {
        XCTAssertEqual(HostEndpoint.parse("root@192.168.1.113"), HostEndpoint(user: "root", hostname: "192.168.1.113", port: 0, alias: nil))
        XCTAssertEqual(HostEndpoint.parse(" me@nas.local:2222 "), HostEndpoint(user: "me", hostname: "nas.local", port: 2222, alias: nil))
        XCTAssertEqual(HostEndpoint.parse("ssh root@box"), HostEndpoint(user: "root", hostname: "box", port: 0, alias: nil),
                       "pasting a whole ssh command works")
        XCTAssertEqual(HostEndpoint.parse("prod"), HostEndpoint(user: "", hostname: "prod", port: 0, alias: "prod"))
        for bad in ["", "-oProxyCommand=x", "root@", "@host", "a b", "host:0", "host:99999", "root@-x", "a;b"] {
            XCTAssertNil(HostEndpoint.parse(bad), bad)
        }
    }

    func testControlSocketPathIsShortAndPerHost() {
        let dir = "/var/folders/ab/cdefghijklmnopqrstuvwxyz0123456789/T/memterm-ssh"
        let path = HostConnection.controlPath(directory: dir, enrollmentId: "8F1C2B5A-0000-4000-8000-123456789ABC")
        XCTAssertTrue(path.hasPrefix(dir + "/"))
        XCTAssertLessThan(path.utf8.count, 104, "a Unix socket path must fit sockaddr_un")
        XCTAssertNotEqual(path, HostConnection.controlPath(directory: dir, enrollmentId: "other"))
    }

    func testAPaneSharesTheConnectionAndForwardsNothing() {
        let connection = HostConnection(enrollment: row(port: 2222), controlPath: "/s/abc")
        let gen = HostConnection.Generation(id: "0a1b2c3d", path: "/s/abc-0a1b2c3d")
        XCTAssertEqual(connection.paneArguments(gen), [
            "-o", "ControlPath=/s/abc-0a1b2c3d", "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
            "-o", "ClearAllForwardings=yes", "-o", "PermitLocalCommand=no",
            "-l", "root", "-p", "2222",
            "-o", "ControlMaster=auto", "-o", "ControlPersist=600",
            "--", "192.168.1.113",
        ])
        let alias = HostConnection(enrollment: row(user: "", host: "prod", alias: "prod"), controlPath: "/s/x")
        XCTAssertEqual(Array(alias.paneArguments(gen).suffix(2)), ["--", "prod"])
        XCTAssertFalse(alias.paneArguments(gen).contains("-l"), "an alias keeps its own configured user")
        XCTAssertFalse(alias.paneArguments(gen).contains("-p"))
        // No port given: ssh (and the person's config) decides, never a forced 22.
        let unspecified = HostConnection(enrollment: row(port: 0), controlPath: "/s/y")
        XCTAssertFalse(unspecified.paneArguments(gen).contains("-p"))
        XCTAssertTrue(unspecified.paneArguments(gen).contains("-l"))
    }

    func testAnUploadOnlyRidesTheExistingConnection() {
        let connection = HostConnection(enrollment: row(), controlPath: "/s/abc")
        let args = connection.uploadArguments(fileName: "paste-1.png", size: 9,
                                              generation: .init(id: "0a1b2c3d", path: "/s/abc-0a1b2c3d"))
        XCTAssertTrue(args.contains("ControlPath=/s/abc-0a1b2c3d"), "exactly the generation it was given")
        XCTAssertTrue(args.contains("ControlMaster=no"))
        XCTAssertTrue(args.contains("BatchMode=yes"), "never prompts")
        XCTAssertTrue(args.contains("ProxyCommand=/usr/bin/false"), "no master: fail rather than dial a new connection")
        XCTAssertEqual(Array(args.suffix(3).prefix(2)), ["--", "192.168.1.113"])
        XCTAssertEqual(args.last, HostConnection.uploadCommand(storeRoot: "~/.memterm", fileName: "paste-1.png", size: 9))
    }

    /// Runs the real upload script under sh against a scratch home.
    private func upload(home: URL, root: String = "~/.memterm", name: String = "a-1.png",
                        bytes: Data = Data("IMG".utf8), declared: Int? = nil) throws -> (status: Int32, out: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", HostConnection.uploadScript(storeRoot: root, fileName: name, size: declared ?? bytes.count)]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        stdin.fileHandleForWriting.write(bytes)
        try stdin.fileHandleForWriting.close()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-up-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("home"), withIntermediateDirectories: true)
        return dir
    }

    func testTheUploadPublishesPrivatelyAndPrintsThePath() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let home = dir.appendingPathComponent("home")
        let result = try upload(home: home)
        XCTAssertEqual(result.status, 0)
        let path = home.appendingPathComponent(".memterm/pasted/a-1.png").path
        XCTAssertEqual(result.out, path + "\n")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("IMG".utf8))
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent(".memterm/pasted").path),
                       ["a-1.png"], "no staging file left")
    }

    func testTheUploadRefusesWithoutDisturbingAnything() throws {
        let fm = FileManager.default
        // Existing file with the name: kept, refused.
        var dir = try scratch()
        var home = dir.appendingPathComponent("home")
        try fm.createDirectory(at: home.appendingPathComponent(".memterm/pasted"), withIntermediateDirectories: true)
        try Data("OLD".utf8).write(to: home.appendingPathComponent(".memterm/pasted/a-1.png"))
        XCTAssertNotEqual(try upload(home: home).status, 0)
        XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent(".memterm/pasted/a-1.png")), Data("OLD".utf8))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home.appendingPathComponent(".memterm/pasted").path), ["a-1.png"])
        try? fm.removeItem(at: dir)
        // Existing directory with the name: nothing placed inside it.
        dir = try scratch(); home = dir.appendingPathComponent("home")
        try fm.createDirectory(at: home.appendingPathComponent(".memterm/pasted/a-1.png"), withIntermediateDirectories: true)
        XCTAssertNotEqual(try upload(home: home).status, 0)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home.appendingPathComponent(".memterm/pasted/a-1.png").path), [])
        try? fm.removeItem(at: dir)
        // A symlinked store root or pasted folder: refused, target untouched.
        for link in [".memterm", ".memterm/pasted"] {
            dir = try scratch(); home = dir.appendingPathComponent("home")
            let target = dir.appendingPathComponent("elsewhere")
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            if link.contains("/") { try fm.createDirectory(at: home.appendingPathComponent(".memterm"), withIntermediateDirectories: true) }
            try fm.createSymbolicLink(at: home.appendingPathComponent(link), withDestinationURL: target)
            XCTAssertNotEqual(try upload(home: home).status, 0, link)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: target.path), [], link)
            XCTAssertEqual(try fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int, 0o755, link)
            try? fm.removeItem(at: dir)
        }
        // A staging name someone else already holds is never removed.
        dir = try scratch(); home = dir.appendingPathComponent("home")
        try fm.createDirectory(at: home.appendingPathComponent(".memterm/pasted"), withIntermediateDirectories: true)
        let squatter = home.appendingPathComponent(".memterm/pasted/.a-1.png.staging")
        try Data("THEIRS".utf8).write(to: squatter)
        XCTAssertNotEqual(try upload(home: home).status, 0)
        XCTAssertEqual(try Data(contentsOf: squatter), Data("THEIRS".utf8))
        try? fm.removeItem(at: dir)
    }

    func testTheUploadCommandRunsTheScriptThroughSh() {
        let script = HostConnection.uploadScript(storeRoot: "~/.memterm", fileName: "a.png", size: 1)
        XCTAssertEqual(HostConnection.uploadCommand(storeRoot: "~/.memterm", fileName: "a.png", size: 1),
                       "sh -c '" + script.replacingOccurrences(of: "'", with: #"'\''"#) + "'")
    }

    /// A paste on a full login says so (founder 2026-12-30), not "not connected".
    func testAFullLoginIsToldApartFromADroppedOne() {
        XCTAssertTrue(HostConnection.refusedForLackOfSession(stderr: Data(
            "mux_client_request_session: session request failed: Session open refused by peer\r\nConnection closed by UNKNOWN port 65535\r\n".utf8)))
        XCTAssertFalse(HostConnection.refusedForLackOfSession(stderr: Data("Control socket connect(/x): No such file or directory\n".utf8)))
        XCTAssertFalse(HostConnection.refusedForLackOfSession(stderr: Data()))
        XCTAssertFalse(HostConnection.refusedForLackOfSession(stderr: Data("remote: Session open refused\n".utf8)),
                       "only ssh's own diagnostic, at the start of a line")
        XCTAssertTrue(HostConnection.refusedForLackOfSession(stderr: Data(
            "Warning: x\r\nmux_client_request_session: session request failed: Session open refused by peer\r\n".utf8)),
                      "after a CRLF line too")
    }

    /// Codex review 2026-12-30: ssh can stop reading a large file before it
    /// reports the refusal, so the refusal is recognised before "input not
    /// written"; a deadline still wins.
    func testARefusedUploadIsReportedAsFullWhateverWasWritten() {
        let refused = Data("mux_client_request_session: session request failed: Session open refused by peer\n".utf8)
        for written in [true, false] {
            XCTAssertEqual(HostConnection.uploadExit(timedOut: false, status: 255, stderr: refused, shortRead: false,
                                                     inputWritten: written), .noFreeSession)
        }
        XCTAssertEqual(HostConnection.uploadExit(timedOut: true, status: nil, stderr: refused, shortRead: false,
                                                 inputWritten: false), .disconnected)
        XCTAssertEqual(HostConnection.uploadExit(timedOut: false, status: 255, stderr: Data(), shortRead: false,
                                                 inputWritten: true), .disconnected)
        XCTAssertEqual(HostConnection.uploadExit(timedOut: false, status: 0, stderr: Data(), shortRead: true,
                                                 inputWritten: true), .changed)
        XCTAssertNil(HostConnection.uploadExit(timedOut: false, status: 0, stderr: Data(), shortRead: false, inputWritten: true))
    }

    func testTheReplyMustNameTheRequestedFile() {
        XCTAssertEqual(HostConnection.parseUploadReply(Data("/h/.memterm/pasted/a.png\n".utf8), expectedName: "a.png"),
                       "/h/.memterm/pasted/a.png")
        XCTAssertNil(HostConnection.parseUploadReply(Data("/h/.memterm/pasted\n".utf8), expectedName: "a.png"))
        XCTAssertNil(HostConnection.parseUploadReply(Data("/h/other.png\n".utf8), expectedName: "a.png"))
    }

    /// Codex review #1: the host's reply is exactly one absolute path line.
    func testOnlyASingleCleanPathReplyIsAccepted() {
        XCTAssertEqual(HostConnection.parseUploadReply(Data("/home/me/.memterm/pasted/a-1.png\n".utf8)),
                       "/home/me/.memterm/pasted/a-1.png")
        for bad in ["/a\n/b\n", "/a", "relative\n", "/a\rb\n", "/a\u{1b}]0;x\u{7}\n", "\n", "/a\n\n"] {
            XCTAssertNil(HostConnection.parseUploadReply(Data(bad.utf8)), bad.debugDescription)
        }
    }

    /// Runs the real wrapper under sh with a fake ssh that logs its mode.
    /// `drive` runs while it waits (e.g. dropping a wake file); `input` is
    /// what arrives on its stdin (EOF after it).
    private func runWrapper(waitFirst: Bool, sshExits: [Int32], input: String, holdInput: Double = 0,
                            remoteCommand: String? = nil, dialSeconds: Int = 0,
                            drive: ((URL) throws -> Void)? = nil) throws -> (output: String, status: Int32, log: String, paths: [String]) {
        // Short, so a real unix socket fits there (104 bytes).
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("mtw-\(UUID().uuidString.prefix(8))")
        let wake = dir.appendingPathComponent("wake")
        try FileManager.default.createDirectory(at: wake, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let counter = dir.appendingPathComponent("n").path
        let log = dir.appendingPathComponent("log").path
        let fake = dir.appendingPathComponent("ssh").path
        let codes = sshExits.map(String.init).joined(separator: " ")
        try """
        #!/bin/sh
        cp=; elog=; prev=; for a in "$@"; do case "$a" in ControlPath=*) cp=${a#ControlPath=};; esac; [ "$prev" = "-E" ] && elog=$a; prev=$a; done
        # "answers": only the sockets it lists answer; else "master": every one.
        case "$*" in *"-O check"*) if [ -f '\(dir.path)/answers' ]; then grep -qxF "$cp" '\(dir.path)/answers' && exit 0; exit 1; fi; [ -f '\(dir.path)/master' ] && exit 0; exit 1;; esac
        n=$(cat '\(counter)' 2>/dev/null || echo 0); echo $((n + 1)) > '\(counter)'
        case "$*" in *ControlMaster=yes*) mkdir '\(dir.path)/dialing' 2>/dev/null || echo OVERLAP >> '\(log)'; sleep ${DIAL_SECONDS:-0}; rmdir '\(dir.path)/dialing';; esac
        for a in "$@"; do case "$a" in ControlPath=*) echo "${a#ControlPath=}" >> '\(log).paths';; esac; done
        seen=; tty=; for a in "$@"; do if [ -n "$seen" ]; then printf '%s\\n' "$a" >> '\(log).args'; fi; [ "$a" = "--" ] && seen=1; [ "$a" = "-t" ] && [ -z "$seen" ] && tty=1; done; [ -n "$tty" ] && echo TTY >> '\(log).args'
        case "$*" in *ControlMaster=no*) echo follower >> '\(log)'; [ -f '\(dir.path)/dropmaster' ] && rm -f '\(dir.path)/master';; *) echo leader >> '\(log)';; esac
        j=; case "$*" in *ControlMaster=no*) j=1;; esac
        set -- \(codes); shift $n; echo "ssh-ran"
        # "refuse": a join that fails says what ssh says on a full login.
        if [ -n "$j" ] && [ "${1:-0}" = 255 ] && [ -f '\(dir.path)/refuse' ] && [ -n "$elog" ]; then echo 'mux_client_request_session: session request failed: Session open refused by peer' >> "$elog"; fi
        exit ${1:-0}
        """.write(toFile: fake, atomically: true, encoding: .utf8)
        chmod(fake, 0o755)
        let connection = HostConnection(enrollment: row(), controlPath: dir.appendingPathComponent("sock").path)
        lastConnection = connection
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = connection.paneWrapperArguments(waitFirst: waitFirst, wakeDirectory: wake.path, sshPath: fake,
                                                            lockCommand: Self.lockCommand, remoteCommand: remoteCommand,
                                                            // The sessions on any login: the file "used" (none without it).
                                                            sessionCounter: "cat '\(dir.path)/used' 2>/dev/null || echo 0")
        var environment = ProcessInfo.processInfo.environment
        environment["DIAL_SECONDS"] = String(dialSeconds)
        process.environment = environment
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        try drive?(wake)
        stdin.fileHandleForWriting.write(Data(input.utf8))
        if holdInput > 0 { Thread.sleep(forTimeInterval: holdInput) }
        try stdin.fileHandleForWriting.close()
        process.waitUntilExit()
        lastSelector = (try? String(contentsOfFile: connection.selectorPath, encoding: .utf8)) ?? ""
        let ran = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        let paths = ((try? String(contentsOfFile: log + ".paths", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        lastArgs = (try? String(contentsOfFile: log + ".args", encoding: .utf8)) ?? ""
        return (String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), process.terminationStatus, ran, paths)
    }

    private var lastConnection: HostConnection?
    /// The selector file as the last run left it.
    private var lastSelector = ""
    /// What the last run's ssh got after `--` (one per line), then "TTY" if
    /// it was asked for a terminal.
    private var lastArgs = ""

    /// Session keeper: the pane's ssh asks for a terminal and runs exactly
    /// the keeper's attach command on the host (byte for byte, through every
    /// layer of quoting), as the one who logs in and as a joiner.
    func testTheKeeperAttachCommandReachesSshIntact() throws {
        let command = HostHolder.attachCommand(id: "8AD6ADF0-1A2B", cwd: "/srv/it's here", replay: 32768)!
        _ = try runWrapper(waitFirst: false, sshExits: [0], input: "", remoteCommand: command)
        XCTAssertEqual(lastArgs, "192.168.1.113\n" + command + "\nTTY\n")
        _ = try runWrapper(waitFirst: false, sshExits: [0], input: "")
        XCTAssertEqual(lastArgs, "192.168.1.113\n", "no keeper: a plain login shell, no forced terminal")
    }

    /// Waits until the wrapper has published a waiting attempt; returns its id.
    private func waitingAttempt(_ wake: URL) throws -> String {
        for _ in 0..<100 {
            if let id = try? String(contentsOf: wake.appendingPathComponent("attempt"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty { return id }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw NSError(domain: "no attempt", code: 1)
    }

    /// Sets up a live login `0a1b2c3d4e5f6a7b` carrying `used` sessions.
    private func liveLogin(_ wake: URL, used: Int) throws {
        let dir = wake.deletingLastPathComponent()
        try "0a1b2c3d4e5f6a7b\n".write(toFile: dir.appendingPathComponent("sock").path + ".sel", atomically: true, encoding: .utf8)
        try "".write(to: dir.appendingPathComponent("master"), atomically: true, encoding: .utf8)
        try "\(used)\n".write(to: dir.appendingPathComponent("used"), atomically: true, encoding: .utf8)
    }

    /// Founder 2026-12-30: a login with ten sessions (OpenSSH's default
    /// MaxSessions) refused every new tab. At `sessionsPerLogin` a new tab
    /// opens another login, which becomes the current one.
    func testANewTabOnAFullLoginOpensAnotherOne() throws {
        let full = try runWrapper(waitFirst: false, sshExits: [0], input: "") { wake in
            try self.liveLogin(wake, used: HostConnection.sessionsPerLogin)
        }
        XCTAssertEqual(full.log, "leader\n", "a login of its own, not a join of the full one")
        XCTAssertEqual(full.paths.count, 1)
        XCTAssertFalse(full.paths.first?.hasSuffix("-0a1b2c3d4e5f6a7b") ?? true)
        XCTAssertEqual(lastSelector, String(full.paths.first?.suffix(16) ?? "") + "\n", "the new login is the current one")
        let roomy = try runWrapper(waitFirst: false, sshExits: [0], input: "") { wake in
            try self.liveLogin(wake, used: HostConnection.sessionsPerLogin - 1)
        }
        XCTAssertEqual(roomy.log, "follower\n", "below the limit it joins")
    }

    /// Only ssh's own words for a refused session mean "full": the tab then
    /// opens another login at once instead of a prompt that would rejoin it.
    func testARefusedSessionOpensAnotherLoginAtOnce() throws {
        let run = try runWrapper(waitFirst: false, sshExits: [255, 0], input: "") { wake in
            try self.liveLogin(wake, used: 0)
            FileManager.default.createFile(atPath: wake.deletingLastPathComponent().appendingPathComponent("refuse").path, contents: Data())
        }
        XCTAssertEqual(run.log, "follower\nleader\n")
        XCTAssertTrue(run.output.contains("has no free session"), run.output)
        XCTAssertFalse(run.output.contains("Press Enter to reconnect"), run.output)
        XCTAssertEqual(run.paths.count, 2)
        XCTAssertNotEqual(run.paths.first, run.paths.last, "a new login, not the full one again")
    }

    /// Codex review 2026-12-30: a quick 255 from a live login is not proof of
    /// a full one (the host may have ended the session itself).
    func testAnyOtherFailedJoinOnALiveLoginJustWaits() throws {
        let run = try runWrapper(waitFirst: false, sshExits: [255], input: "") { wake in
            try self.liveLogin(wake, used: 0)
        }
        XCTAssertEqual(run.log, "follower\n", "no login started")
        XCTAssertTrue(run.output.contains("Disconnected from nas"), run.output)
    }

    /// A wake from Connect only ever joins: on a full login it says so and
    /// waits for Enter in that tab, never putting a login prompt there.
    func testAFollowerNeverLogsInPastAFullLogin() throws {
        let full = try runWrapper(waitFirst: true, sshExits: [0], input: "", holdInput: 2.5) { wake in
            try self.liveLogin(wake, used: HostConnection.sessionsPerLogin)
            XCTAssertTrue(HostConnection.requestWake(directory: wake.path, attempt: try self.waitingAttempt(wake), mode: .follower))
        }
        XCTAssertEqual(full.log, "", "neither a join of the full login nor a login of its own")
        XCTAssertTrue(full.output.contains("has no free session. Press Enter to open another login"), full.output)
        let refused = try runWrapper(waitFirst: true, sshExits: [255, 0], input: "", holdInput: 2.5) { wake in
            try self.liveLogin(wake, used: 0)
            FileManager.default.createFile(atPath: wake.deletingLastPathComponent().appendingPathComponent("refuse").path, contents: Data())
            XCTAssertTrue(HostConnection.requestWake(directory: wake.path, attempt: try self.waitingAttempt(wake), mode: .follower))
        }
        XCTAssertEqual(refused.log, "follower\n", "refused, and no login after it")
        XCTAssertTrue(refused.output.contains("has no free session. Press Enter"), refused.output)
    }

    /// Codex review 2026-12-30: a newer login can end while an older one
    /// lives on; a new tab joins the older one (with room) instead of
    /// waiting on the dead one or dialing a third.
    func testAnEarlierLoginWithRoomIsJoinedWhenTheCurrentOneIsGone() throws {
        var older = ""
        let run = try runWrapper(waitFirst: false, sshExits: [0], input: "") { wake in
            let dir = wake.deletingLastPathComponent()
            let sock = dir.appendingPathComponent("sock").path
            try "0a1b2c3d4e5f6a7b\n".write(toFile: sock + ".sel", atomically: true, encoding: .utf8)   // gone
            older = sock + "-1111222233334444"
            try Self.makeSocket(older)
            try (older + "\n").write(to: dir.appendingPathComponent("answers"), atomically: true, encoding: .utf8)
        }
        XCTAssertEqual(run.log, "follower\n")
        XCTAssertEqual(run.paths, [older])
    }

    /// Codex review 2026-12-30: two live logins that both refuse (a server
    /// limit below ours) are each tried once, then a new login is opened;
    /// no ping-pong between them.
    func testEveryRefusingLoginIsTriedOnceThenANewOneOpens() throws {
        var logins: [String] = []
        let run = try runWrapper(waitFirst: false, sshExits: [255, 255, 0], input: "") { wake in
            let dir = wake.deletingLastPathComponent()
            let sock = dir.appendingPathComponent("sock").path
            logins = [sock + "-aaaaaaaaaaaaaaaa", sock + "-bbbbbbbbbbbbbbbb"]
            for login in logins { try Self.makeSocket(login) }
            try "bbbbbbbbbbbbbbbb\n".write(toFile: sock + ".sel", atomically: true, encoding: .utf8)
            try (logins.joined(separator: "\n") + "\n").write(to: dir.appendingPathComponent("answers"), atomically: true, encoding: .utf8)
            FileManager.default.createFile(atPath: dir.appendingPathComponent("refuse").path, contents: Data())
        }
        XCTAssertEqual(run.log, "follower\nfollower\nleader\n", run.output)
        XCTAssertEqual(Set(run.paths.prefix(2)), Set(logins), "each refusing login once")
        XCTAssertFalse(logins.contains(run.paths.last ?? ""), "then a login of its own")
    }

    /// A login found while the current one is dead becomes current again.
    func testARecoveredLoginIsMadeCurrent() throws {
        _ = try runWrapper(waitFirst: false, sshExits: [0], input: "") { wake in
            let dir = wake.deletingLastPathComponent()
            let sock = dir.appendingPathComponent("sock").path
            try "0a1b2c3d4e5f6a7b\n".write(toFile: sock + ".sel", atomically: true, encoding: .utf8)
            try Self.makeSocket(sock + "-1111222233334444")
            try (sock + "-1111222233334444\n").write(to: dir.appendingPathComponent("answers"), atomically: true, encoding: .utf8)
        }
        XCTAssertEqual(lastSelector, "1111222233334444\n")
    }

    /// A bound (not listening) unix socket file at `path`.
    static func makeSocket(_ path: String) throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in for (i, b) in bytes.enumerated() { buffer[i] = b } }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else { throw NSError(domain: "bind \(path)", code: Int(errno)) }
    }

    /// The login lock is held while a login is in progress, not for its
    /// tab's whole life: once the socket the login named accepts a
    /// connection the next login may start, and the supervisor still
    /// returns the login's own status.
    func testTheLoginLockIsReleasedOnceTheLoginAnswers() throws {
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("mtl-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lock = dir.appendingPathComponent("L.lock").path
        let socketPath = dir.appendingPathComponent("L-0123456789abcdef").path
        let ready = dir.appendingPathComponent("ready").path
        func lockFree() throws -> Bool {
            let probe = Process()
            probe.executableURL = URL(fileURLWithPath: Self.memtermBinary)
            probe.arguments = ["--hosts-lock", lock, "/usr/bin/true"]
            probe.environment = [:]
            try probe.run()
            probe.waitUntilExit()
            return probe.terminationStatus == 0
        }
        // The "login": names its socket, starts listening after a moment, lives on.
        let login = Process()
        login.executableURL = URL(fileURLWithPath: Self.memtermBinary)
        login.arguments = ["--hosts-lock", lock, "/bin/sh", "-c",
                           "read go <&3; printf '%s\\n' '\(socketPath)' > \"$MEMTERM_HOSTS_LOCK_READY\"; sleep 1; /usr/bin/nc -lU '\(socketPath)' & sleep 4; kill $! 2>/dev/null; exit 7"]
        login.environment = ["MEMTERM_HOSTS_LOCK_READY": ready]
        try login.run()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertFalse(try lockFree(), "still logging in: the lock is held")
        var freed = false
        for _ in 0..<30 where !freed {
            Thread.sleep(forTimeInterval: 0.1)
            freed = try lockFree()
        }
        XCTAssertTrue(freed, "released once the socket answered")
        XCTAssertTrue(login.isRunning, "while the login itself goes on")
        login.waitUntilExit()
        XCTAssertEqual(login.terminationStatus, 7, "the login's own status")
        XCTAssertFalse(FileManager.default.fileExists(atPath: lock + ".attempt"), "its record is gone")
    }

    func testADroppedLinkWaitsForEnterAndAPlainExitEnds() throws {
        let dropped = try runWrapper(waitFirst: false, sshExits: [255, 0], input: "\n")
        XCTAssertTrue(dropped.output.contains("Disconnected from nas"), dropped.output)
        XCTAssertEqual(dropped.log, "leader\nleader\n", "reconnected once, on Enter")
        let quit = try runWrapper(waitFirst: false, sshExits: [0], input: "")
        XCTAssertEqual(quit.log, "leader\n")
        let closedWhileWaiting = try runWrapper(waitFirst: false, sshExits: [255], input: "")
        XCTAssertEqual(closedWhileWaiting.log, "leader\n", "no Enter, no reconnect")
    }

    func testARestoredHostsPaneConnectsOnlyAfterEnter() throws {
        let none = try runWrapper(waitFirst: true, sshExits: [0], input: "")
        XCTAssertTrue(none.output.contains("Press Enter to connect"), none.output)
        XCTAssertEqual(none.log, "")
        let pressed = try runWrapper(waitFirst: true, sshExits: [0], input: "\n")
        XCTAssertEqual(pressed.log, "leader\n")
    }

    /// Codex sidebar review: Connect wakes a waiting pane with a one-use local
    /// request naming its current attempt; zero bytes go to its terminal.
    func testAWakeRequestForTheCurrentAttemptConnectsOnce() throws {
        let woken = try runWrapper(waitFirst: true, sshExits: [0], input: "", holdInput: 2.5) { wake in
            // A leader elsewhere published the current generation.
            let sock = wake.deletingLastPathComponent().appendingPathComponent("sock").path
            try "0a1b2c3d4e5f6a7b\n".write(toFile: sock + ".sel", atomically: true, encoding: .utf8)
            let id = try self.waitingAttempt(wake)
            XCTAssertTrue(HostConnection.requestWake(directory: wake.path, attempt: id, mode: .follower))
            XCTAssertFalse(HostConnection.requestWake(directory: wake.path, attempt: id, mode: .leader), "one use")
        }
        XCTAssertEqual(woken.log, "follower\n", "a follower only joins the shared connection")
        let stale = try runWrapper(waitFirst: true, sshExits: [0], input: "", holdInput: 2.0) { wake in
            _ = try self.waitingAttempt(wake)
            XCTAssertTrue(HostConnection.requestWake(directory: wake.path, attempt: "not-the-current-one", mode: .leader))
        }
        XCTAssertEqual(stale.log, "", "a request for another attempt does nothing")
    }

    /// Reopen as a Hosts tab: only a plain interactive `ssh` offers it.
    func testOnlyAPlainSSHCommandOffersAHostsTab() {
        XCTAssertEqual(HostEndpoint.fromSSHArgv(["ssh", "snowcrash"]),
                       HostEndpoint(user: "", hostname: "snowcrash", port: 0, alias: "snowcrash"))
        XCTAssertEqual(HostEndpoint.fromSSHArgv(["/usr/bin/ssh", "root@192.168.1.113"]),
                       HostEndpoint(user: "root", hostname: "192.168.1.113", port: 0, alias: nil))
        XCTAssertEqual(HostEndpoint.fromSSHArgv(["ssh", "-p", "2222", "-l", "me", "box"]),
                       HostEndpoint(user: "me", hostname: "box", port: 2222, alias: nil))
        XCTAssertEqual(HostEndpoint.fromSSHArgv(["ssh", "-p2222", "me@box"]),
                       HostEndpoint(user: "me", hostname: "box", port: 2222, alias: nil))
        for argv in [["ssh"], ["ssh", "box", "ls"], ["ssh", "-L", "8080:x:80", "box"], ["ssh", "-o", "ProxyCommand=x", "box"],
                     ["ssh", "box:22"], ["ssh", "-t", "box"], ["ssh", "ssh://me@box:2200"], ["ssh", "-p", "0", "box"],
                     ["ssh", "-p"], ["mosh", "box"], ["ssh", "-l", "me", "you@box"], ["ssh", "--", "box"], ["ssh", "a", "b"]] {
            XCTAssertNil(HostEndpoint.fromSSHArgv(argv), argv.joined(separator: " "))
        }
    }


    /// Reopen as a Hosts tab: check for a live shared connection, or open one
    /// without prompting (key login) before swapping the pane in.
    func testMasterCheck() {
        let connection = HostConnection(enrollment: row(port: 2222), controlPath: "/s/abc")
        let gen = HostConnection.Generation(id: "0a1b2c3d", path: "/s/abc-0a1b2c3d")
        XCTAssertEqual(Array(connection.checkArguments(gen).suffix(4)), ["-O", "check", "--", "192.168.1.113"])
        XCTAssertTrue(connection.checkArguments(gen).contains("ControlPath=/s/abc-0a1b2c3d"))
    }

    /// Codex review 3: a short transfer is never published; every component
    /// of the store root under home is checked; other roots wait for the helper.
    func testOnlyTheWholeFileIsPublishedAndEveryComponentIsChecked() throws {
        let fm = FileManager.default
        var dir = try scratch()
        var home = dir.appendingPathComponent("home")
        XCTAssertNotEqual(try upload(home: home, bytes: Data("IMG".utf8), declared: 10).status, 0)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home.appendingPathComponent(".memterm/pasted").path), [],
                       "no final file and no staging file")
        try? fm.removeItem(at: dir)
        dir = try scratch(); home = dir.appendingPathComponent("home")
        XCTAssertEqual(try upload(home: home, root: "~/a/b").status, 0, "nested root under home")
        XCTAssertTrue(fm.fileExists(atPath: home.appendingPathComponent("a/b/pasted/a-1.png").path))
        try? fm.removeItem(at: dir)
        dir = try scratch(); home = dir.appendingPathComponent("home")
        let target = dir.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: home.appendingPathComponent("a"), withDestinationURL: target)
        XCTAssertNotEqual(try upload(home: home, root: "~/a/b").status, 0, "an intermediate symlink")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: target.path), [])
        XCTAssertNotEqual(try upload(home: home, root: dir.appendingPathComponent("abs").path).status, 0,
                          "absolute roots are refused until the helper checks them")
        XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent("abs").path))
        try? fm.removeItem(at: dir)
    }

    /// Codex sidebar review #3: a request is complete when it appears, and
    /// only the two roles are accepted.
    func testOnlyACompleteKnownRoleWakesAPane() throws {
        let bad = try runWrapper(waitFirst: true, sshExits: [0], input: "", holdInput: 2.5) { wake in
            let id = try self.waitingAttempt(wake)
            try Data("boss".utf8).write(to: wake.appendingPathComponent("wake.\(id)"))
        }
        XCTAssertEqual(bad.log, "", "an unknown role is ignored, not treated as a login")
        let empty = try runWrapper(waitFirst: true, sshExits: [0], input: "", holdInput: 2.5) { wake in
            let id = try self.waitingAttempt(wake)
            FileManager.default.createFile(atPath: wake.appendingPathComponent("wake.\(id)").path, contents: Data())
        }
        XCTAssertEqual(empty.log, "", "an empty (unfinished) request is ignored")
        // requestWake publishes complete content in one step.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-wake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertTrue(HostConnection.requestWake(directory: dir.path, attempt: "abc123", mode: .follower))
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("wake.abc123"), encoding: .utf8), "follower")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["wake.abc123"], "no staging left")
    }

    /// Codex helper review: each new login gets a fresh socket path, published
    /// with its id; the current generation is read back exactly.
    func testANewLoginPublishesAFreshGeneration() throws {
        let run = try runWrapper(waitFirst: false, sshExits: [255, 0], input: "\n")
        XCTAssertEqual(run.log, "leader\nleader\n")
        // Two logins (the master never answered a check): two different sockets,
        // each a generation of this host's base path.
        XCTAssertEqual(run.paths.count, 2)
        XCTAssertNotEqual(run.paths[0], run.paths[1])
        let base = try XCTUnwrap(lastConnection).controlPath
        XCTAssertTrue(run.paths.allSatisfy { $0.hasPrefix(base + "-") }, run.paths.joined(separator: ","))
    }

    func testTheCurrentGenerationIsReadOnlyWhenWellFormed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-gen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let connection = HostConnection(enrollment: row(), controlPath: dir.appendingPathComponent("s").path)
        XCTAssertNil(connection.currentGeneration())
        let sel = connection.selectorPath
        try "0a1b2c3d4e5f6a7b\n".write(toFile: sel, atomically: true, encoding: .utf8)
        XCTAssertEqual(connection.currentGeneration(), .init(id: "0a1b2c3d4e5f6a7b", path: connection.controlPath + "-0a1b2c3d4e5f6a7b"))
        for bad in ["0a1b2c3d", "0A1B2C3D4E5F6A7B\n", "0a1b2c3d4e5f6a7b", "0a1b2c3d4e5f6a7b /x\n", "../../x\n", ""] {
            try bad.write(toFile: sel, atomically: true, encoding: .utf8)
            XCTAssertNil(connection.currentGeneration(), bad.debugDescription)
        }
        XCTAssertEqual(connection.longestSocketPath, connection.controlPath.utf8.count + 34)
    }

    /// Two panes pressing Return together: one logs in at a time, never two
    /// prompts at once.
    func testOnlyOneLoginRunsAtATime() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-elect-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("log").path
        let fake = dir.appendingPathComponent("ssh").path
        try """
        #!/bin/sh
        case "$*" in *"-O check"*) exit 1;; esac
        case "$*" in *ControlMaster=yes*) mkdir '\(dir.path)/dialing' 2>/dev/null || echo OVERLAP >> '\(log)'; echo dial >> '\(log)'; sleep 1; rmdir '\(dir.path)/dialing';; esac
        exit 0
        """.write(toFile: fake, atomically: true, encoding: .utf8)
        chmod(fake, 0o755)
        let connection = HostConnection(enrollment: row(), controlPath: dir.appendingPathComponent("sock").path)
        var processes: [Process] = []
        var inputs: [Pipe] = []
        for n in 0..<2 {
            let wake = dir.appendingPathComponent("wake\(n)")
            try FileManager.default.createDirectory(at: wake, withIntermediateDirectories: true)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = connection.paneWrapperArguments(waitFirst: false, wakeDirectory: wake.path, sshPath: fake, lockCommand: Self.lockCommand)
            // An open tab: its input stays open (a closed one stops waiting).
            let input = Pipe()
            inputs.append(input)
            process.standardInput = input
            process.standardOutput = FileHandle.nullDevice
            processes.append(process)
        }
        for process in processes { try process.run() }
        for process in processes { process.waitUntilExit() }
        inputs.forEach { try? $0.fileHandleForWriting.close() }
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        XCTAssertFalse(text.contains("OVERLAP"), text)
        XCTAssertEqual(text.components(separatedBy: "dial").count - 1, 2, "each logged in, one after the other")
        // The kernel lock is free again (the file itself stays, by design).
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: Self.memtermBinary)
        probe.arguments = ["--hosts-lock", connection.controlPath + ".lock", "/usr/bin/true"]
        try probe.run()
        probe.waitUntilExit()
        XCTAssertEqual(probe.terminationStatus, 0, "lock released")
    }

    /// The master answers the check, then is gone: the join fails without
    /// dialing, and the pane goes back to waiting.
    func testAJoinThatFailsNeverDials() throws {
        let run = try runWrapper(waitFirst: true, sshExits: [255], input: "\n") { wake in
            let root = wake.deletingLastPathComponent()
            try "0a1b2c3d4e5f6a7b\n".write(toFile: root.appendingPathComponent("sock").path + ".sel",
                                             atomically: true, encoding: .utf8)
            FileManager.default.createFile(atPath: root.appendingPathComponent("master").path, contents: Data())
            FileManager.default.createFile(atPath: root.appendingPathComponent("dropmaster").path, contents: Data())
        }
        XCTAssertEqual(run.log, "follower\n", "joined the answering generation; no login started")
        XCTAssertEqual(run.paths.count, 1)
        XCTAssertTrue(run.paths[0].hasSuffix("sock-0a1b2c3d4e5f6a7b"), run.paths.joined(separator: ","))
        XCTAssertTrue(run.output.contains("Disconnected from nas"), run.output)
    }

    /// Publishing a new generation fails: the attempt is abandoned, no ssh.
    func testAFailedPublicationStartsNoLogin() throws {
        let run = try runWrapper(waitFirst: true, sshExits: [0], input: "\n") { wake in
            // The selector's path is taken by a directory: mv can't publish.
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: wake.deletingLastPathComponent().appendingPathComponent("sock").path + ".sel"),
                withIntermediateDirectories: true)
        }
        XCTAssertEqual(run.log, "")
    }

    /// A supervisor that died mid-login: its login (here a 2 s stand-in) is
    /// still running, so the next pane waits for it rather than dialing
    /// beside it, then logs in once it has ended. No signal is sent to it.
    func testADeadSupervisorsLoginIsWaitedFor() throws {
        let start = Date()
        // Input stays open (a tab that's still there): a closed one stops waiting.
        let run = try runWrapper(waitFirst: true, sshExits: [0], input: "\n", holdInput: 6) { wake in
            let holder = try self.holdLock(wake, seconds: 2)
            // Its login (the sleep) must be running, so the lock is held,
            // before the supervisor dies: a fixed wait was too short when
            // the whole suite loads the machine.
            kill(holder.processIdentifier, SIGKILL)  // the supervisor dies; its login lives on
            holder.waitUntilExit()
        }
        XCTAssertEqual(run.log, "leader\n")
        XCTAssertTrue(run.output.contains("Waiting for the nas login in another tab..."), run.output)
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 1.5, "waited for the earlier login to end")
        XCTAssertLessThan(Date().timeIntervalSince(start), 15)
    }

    /// Takes the wrapper's host lock with a stand-in login (a sleep) and
    /// returns once that login is running, so the lock is surely held: a
    /// fixed wait was too short when the whole suite loads the machine.
    private func holdLock(_ wake: URL, seconds: Int) throws -> Process {
        let lock = wake.deletingLastPathComponent().appendingPathComponent("sock").path + ".lock"
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: Self.memtermBinary)
        holder.arguments = ["--hosts-lock", lock, "/bin/sleep", String(seconds)]
        try holder.run()
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let probe = Process()
            probe.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            probe.arguments = ["-P", String(holder.processIdentifier), "sleep"]
            probe.standardOutput = FileHandle.nullDevice
            try probe.run()
            probe.waitUntilExit()
            if probe.terminationStatus == 0 { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return holder
    }

    /// A tab waiting for another tab's login marks itself blocked, shows the
    /// line memterm writes about who holds the login, and turns Enter into a
    /// request to go there (memterm acts on it). Once the login ends it logs
    /// in as usual and leaves no marker behind.
    func testAWaitingTabShowsWhoHoldsTheLoginAndEnterAsksToGoThere() throws {
        let sawGoto = Locked(false)
        var wakeDir: URL?
        let run = try runWrapper(waitFirst: true, sshExits: [0], input: "\n\n", holdInput: 6) { wake in
            wakeDir = wake
            let holder = try self.holdLock(wake, seconds: 4)
            Thread.detachNewThread {
                let blocked = wake.appendingPathComponent(HostLoginWait.blockedFile).path
                let deadline = Date().addingTimeInterval(10)
                while !FileManager.default.fileExists(atPath: blocked), Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
                try? "in the tab \u{201C}zsh\u{201D} (Zeus). Press Enter to go there.\n"
                    .write(to: wake.appendingPathComponent(HostLoginWait.holderFile), atomically: true, encoding: .utf8)
                while Date() < deadline {
                    if FileManager.default.fileExists(atPath: wake.appendingPathComponent(HostLoginWait.gotoFile).path) {
                        sawGoto.set(true); break
                    }
                    Thread.sleep(forTimeInterval: 0.05)
                }
                _ = holder
            }
        }
        XCTAssertEqual(run.log, "leader\n", "logged in once the other login ended")
        XCTAssertTrue(run.output.contains("Waiting for the nas login in another tab..."), run.output)
        XCTAssertTrue(run.output.contains("Waiting for the nas login in the tab \u{201C}zsh\u{201D} (Zeus). Press Enter to go there."), run.output)
        XCTAssertTrue(sawGoto.get(), "Enter while waiting asks memterm to go to the tab")
        for name in [HostLoginWait.blockedFile, HostLoginWait.holderFile, HostLoginWait.gotoFile] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: wakeDir!.appendingPathComponent(name).path), name)
        }
    }

    /// Closing a tab that is waiting for another tab's login ends its wait
    /// (no dial, no marker left), instead of looping until that login ends.
    func testClosingAWaitingTabStopsTheWait() throws {
        let start = Date()
        var wakeDir: URL?
        var holder: Process?
        let run = try runWrapper(waitFirst: true, sshExits: [0], input: "\n", holdInput: 0.5) { wake in
            wakeDir = wake
            holder = try self.holdLock(wake, seconds: 8)
        }
        defer { holder.map { kill($0.processIdentifier, SIGTERM) } }
        XCTAssertEqual(run.log, "", "never dialed")
        XCTAssertLessThan(Date().timeIntervalSince(start), 6, "stopped waiting when its input closed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: wakeDir!.appendingPathComponent(HostLoginWait.blockedFile).path))
    }

    /// A lock path that can't be used is a visible failure, never a wait.
    func testAnUnusableLockPathFailsVisibly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-badlock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let connection = HostConnection(enrollment: row(), controlPath: "/nonexistent/memterm/sock")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = connection.paneWrapperArguments(waitFirst: false, wakeDirectory: dir.path, sshPath: "/usr/bin/false", lockCommand: Self.lockCommand)
        let out = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(text.contains("Could not take the login lock"), text)
    }

    /// The shell and Swift accept exactly the same selectors.
    func testShellAndSwiftReadTheSameSelectors() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-sel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let connection = HostConnection(enrollment: row(), controlPath: dir.appendingPathComponent("s").path)
        func shellReads() throws -> String? {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", HostConnection.generationShellFunctions(controlPath: connection.controlPath)
                                 + #"; curgen; printf '%s' "$g""#]
            let out = Pipe()
            process.standardOutput = out
            try process.run()
            process.waitUntilExit()
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return text.isEmpty ? nil : text
        }
        for fixture in ["0a1b2c3d4e5f6a7b\n", "0a1b2c3d4e5f6a7b", "0a1b2c3d4e5f6a7b\nextra\n", "0A1B2C3D4E5F6A7B\n",
                        "0a1b2c3d\n", "0a1b2c3d4e5f6a7bb\n", "0a1b2c3d4e5f6a7\n\n", ""] {
            try fixture.write(toFile: connection.selectorPath, atomically: true, encoding: .utf8)
            XCTAssertEqual(try shellReads(), connection.currentGeneration()?.id, fixture.debugDescription)
        }
    }

    /// This Mac's real temporary folder (49 bytes with its trailing slash):
    /// the longest socket OpenSSH may make still fits.
    func testTheProductionSocketPathFits() {
        let temp = "/var/folders/n_/hnw0pf255dnb4vrpg5wtptx00000gn/T/"
        XCTAssertEqual(temp.utf8.count, 49)
        let path = HostConnection.controlPath(directory: temp + "mt", enrollmentId: UUID().uuidString)
        XCTAssertLessThan(HostConnection(enrollment: row(), controlPath: path).longestSocketPath, 104)
    }

    /// An uncontended join of a live master uses exactly its socket.
    func testJoiningALiveHostUsesItsExactSocket() throws {
        let run = try runWrapper(waitFirst: true, sshExits: [0], input: "\n") { wake in
            let root = wake.deletingLastPathComponent()
            try "0a1b2c3d4e5f6a7b\n".write(toFile: root.appendingPathComponent("sock").path + ".sel",
                                             atomically: true, encoding: .utf8)
            FileManager.default.createFile(atPath: root.appendingPathComponent("master").path, contents: Data())
        }
        XCTAssertEqual(run.log, "follower\n")
        XCTAssertEqual(run.paths.count, 1)
        XCTAssertTrue(run.paths[0].hasSuffix("sock-0a1b2c3d4e5f6a7b"), run.paths.joined(separator: ","))
    }

    /// The first login's wrapper is killed while it is still logging in:
    /// its ssh keeps the lock, so the second waits until that login ends.
    /// Start and end of each login are recorded; they never overlap.
    func testALoginKeepsTheLockEvenIfItsWrapperDies() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-own-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("log").path
        let fake = dir.appendingPathComponent("ssh").path
        try """
        #!/bin/sh
        case "$*" in *"-O check"*) exit 1;; esac
        mkdir '\(dir.path)/dialing' 2>/dev/null || echo OVERLAP >> '\(log)'
        echo "start $PPID" >> '\(log)'
        sleep 2
        echo end >> '\(log)'
        rmdir '\(dir.path)/dialing'
        exit 0
        """.write(toFile: fake, atomically: true, encoding: .utf8)
        chmod(fake, 0o755)
        let connection = HostConnection(enrollment: row(), controlPath: dir.appendingPathComponent("sock").path)
        func wrapper(_ n: Int) throws -> Process {
            let wake = dir.appendingPathComponent("wake\(n)")
            try FileManager.default.createDirectory(at: wake, withIntermediateDirectories: true)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = connection.paneWrapperArguments(waitFirst: false, wakeDirectory: wake.path,
                                                                sshPath: fake, lockCommand: Self.lockCommand)
            // An open tab: its input stays open (a closed one stops waiting).
            let input = Pipe()
            inputs.append(input)
            process.standardInput = input
            process.standardOutput = FileHandle.nullDevice
            return process
        }
        var inputs: [Pipe] = []
        defer { inputs.forEach { try? $0.fileHandleForWriting.close() } }
        let first = try wrapper(0)
        try first.run()
        for _ in 0..<50 where !((try? String(contentsOfFile: log, encoding: .utf8))?.contains("start") ?? false) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        kill(first.processIdentifier, SIGKILL)  // its wrapper dies mid-login
        let second = try wrapper(1)
        try second.run()
        second.waitUntilExit()
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        XCTAssertFalse(text.contains("OVERLAP"), text)
        let events = text.split(separator: "\n").map { $0.hasPrefix("start") ? "start" : String($0) }
        XCTAssertEqual(events, ["start", "end", "start", "end"], text)
    }

    /// A valid selector behind a symlink is refused by both readers.
    func testASymlinkedSelectorIsRefusedByBothReaders() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-selink-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let connection = HostConnection(enrollment: row(), controlPath: dir.appendingPathComponent("s").path)
        let real = dir.appendingPathComponent("real")
        try "0a1b2c3d4e5f6a7b\n".write(to: real, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: connection.selectorPath, withDestinationPath: real.path)
        XCTAssertNil(connection.currentGeneration())
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", HostConnection.generationShellFunctions(controlPath: connection.controlPath)
                             + #"; curgen; printf '%s' "$g""#]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), "")
    }

    /// Codex acceptance (real client): while a real ssh is still connecting
    /// (a local stand-in for the network that hangs), the lock stays taken;
    /// if its supervisor dies, the next attempt is told a login is still
    /// running until that ssh ends. No host is contacted.
    func testTheRealSSHKeepsTheLoginExclusive() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-real-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lock = dir.appendingPathComponent("lock").path
        func sshLogin(_ ready: String) -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: Self.memtermBinary)
            process.arguments = ["--hosts-lock", lock, "/usr/bin/ssh", "-F", "/dev/null", "-o", "BatchMode=yes",
                                 "-o", "ProxyCommand=/bin/sh -c 'touch \(ready); sleep 3'",
                                 "-o", "ControlMaster=yes", "-o", "ControlPersist=600",
                                 "-o", "ControlPath=\(dir.path)/s-0a1b2c3d4e5f6a7b", "-T", "memterm-test-nohost"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            return process
        }
        func contend() throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: Self.memtermBinary)
            process.arguments = ["--hosts-lock", lock, "/usr/bin/true"]
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        func waitFor(_ path: String) {
            for _ in 0..<60 where !FileManager.default.fileExists(atPath: path) { Thread.sleep(forTimeInterval: 0.05) }
        }
        // 1. The lock is held while the real ssh is connecting.
        let readyA = dir.appendingPathComponent("readyA").path
        let first = sshLogin(readyA)
        try first.run()
        waitFor(readyA)
        XCTAssertEqual(try contend(), 75, "another login holds the lock")
        first.waitUntilExit()
        XCTAssertEqual(try contend(), 0, "free once it ended")
        // 2. Its supervisor dies mid-login: still pending until that ssh ends.
        let readyB = dir.appendingPathComponent("readyB").path
        let second = sshLogin(readyB)
        try second.run()
        waitFor(readyB)
        kill(second.processIdentifier, SIGKILL)
        second.waitUntilExit()
        XCTAssertEqual(try contend(), 76, "its login is still running")
        Thread.sleep(forTimeInterval: 3.5)
        XCTAssertEqual(try contend(), 0, "free once that ssh ended")
    }

    private func lockRun(_ lock: String, _ command: [String], env: [String: String] = [:]) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.memtermBinary)
        process.arguments = ["--hosts-lock", lock] + command
        process.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    /// Codex review: if the attempt can't be recorded, nothing starts.
    func testAnUnrecordableAttemptStartsNothing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-rec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lock = dir.appendingPathComponent("lock").path
        try FileManager.default.createDirectory(atPath: lock + ".attempt", withIntermediateDirectories: true)
        let marker = dir.appendingPathComponent("ran").path
        let process = try lockRun(lock, ["/usr/bin/touch", marker])
        process.waitUntilExit()
        XCTAssertNotEqual(process.terminationStatus, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker), "zero commands started")
    }

    /// The supervisor dies before "go": its gated child never dials.
    func testASupervisorKilledBeforeGoStartsNoLogin() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lock = dir.appendingPathComponent("lock").path
        let marker = dir.appendingPathComponent("dialed").path
        let pause = dir.appendingPathComponent("never").path
        let body = #"IFS= read -r go <&3 && [ "$go" = go ] || exit 70; touch "# + "'\(marker)'"
        let process = try lockRun(lock, ["/bin/sh", "-c", body], env: ["MEMTERM_HOSTS_LOCK_TEST_PAUSE": pause])
        // Wait until the child is recorded (the supervisor then pauses before go).
        for _ in 0..<100 {
            if case .record(_, let child?) = HostsLockRecordProbe.read(lock + ".attempt"), child.pid > 0 { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker), "no login started")
    }
    /// CI 2026-12-14 (testOnlyOneLoginRunsAtATime saw 13): a command that
    /// exits before "go" closes the gate's read end, and writing "go" then
    /// killed the supervisor with SIGPIPE, before it reaped the child and
    /// cleared the record. It must return the child's own status instead.
    func testACommandThatExitsBeforeGoDoesNotKillTheSupervisor() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-pipe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lock = dir.appendingPathComponent("lock").path
        let pause = dir.appendingPathComponent("go-now").path
        let ran = dir.appendingPathComponent("ran").path
        // Exits at once without reading the gate.
        let body = "touch '\(ran)'; exit 7"
        let process = try lockRun(lock, ["/bin/sh", "-c", body], env: ["MEMTERM_HOSTS_LOCK_TEST_PAUSE": pause])
        var childPid: pid_t = 0
        for _ in 0..<250 {
            if case .record(_, let child?) = HostsLockRecordProbe.read(lock + ".attempt"), child.pid > 0 {
                childPid = child.pid
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertGreaterThan(childPid, 0, "child recorded")
        // The child is gone (a zombie until reaped) before the supervisor writes "go".
        for _ in 0..<250 where FileManager.default.fileExists(atPath: ran) == false {
            Thread.sleep(forTimeInterval: 0.02)
        }
        Thread.sleep(forTimeInterval: 0.3)
        FileManager.default.createFile(atPath: pause, contents: nil)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationReason, .exit, "the supervisor was killed by signal \(process.terminationStatus)")
        XCTAssertEqual(process.terminationStatus, 7, "the child's own status")
        XCTAssertFalse(FileManager.default.fileExists(atPath: lock + ".attempt"), "record cleared")
    }

    /// The supervisor ignores SIGPIPE; the command it starts must not inherit
    /// that (Codex review 2026-12-14: checked by behavior, since `trap -p`
    /// shows nothing for an inherited ignore). A child that sends itself
    /// SIGPIPE dies of it (141), rather than surviving to exit 42.
    func testTheCommandKeepsTheDefaultSIGPIPE() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-pipe-dfl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lock = dir.appendingPathComponent("lock").path
        let process = try lockRun(lock, ["/bin/sh", "-c", #"kill -s PIPE "$$"; exit 42"#])
        process.waitUntilExit()
        XCTAssertEqual(process.terminationReason, .exit, "the supervisor itself exits normally")
        XCTAssertEqual(process.terminationStatus, 128 + SIGPIPE, "the child died of SIGPIPE (42 means it was ignored)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: lock + ".attempt"), "record cleared")
    }

    /// A recorded child whose start time can't be read but whose pid still
    /// exists: pending, and zero commands start.
    func testAnUndeterminableEarlierLoginStaysPending() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-unk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lock = dir.appendingPathComponent("lock").path
        let alive = Process()
        alive.executableURL = URL(fileURLWithPath: "/bin/sleep")
        alive.arguments = ["5"]
        try alive.run()
        defer { alive.terminate() }
        // A dead supervisor and a live child (start times as recorded earlier).
        try "999999 1 \(alive.processIdentifier) 12345\n".write(toFile: lock + ".attempt", atomically: true, encoding: .utf8)
        let marker = dir.appendingPathComponent("ran").path
        let process = try lockRun(lock, ["/usr/bin/touch", marker], env: ["MEMTERM_HOSTS_LOCK_TEST_NO_START": "1"])
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 76)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
    }

    func testSavedSSHTabsYieldEachHostOnce() {
        let argvs = [["ssh", "zeus.local"], ["ssh", "snowcrash"], ["ssh", "zeus.local"],
                     ["ssh", "root@192.168.1.113"], ["ssh", "-L", "8080:x:80", "zeus.local"], ["zsh"]]
        let hosts = HostEndpoint.uniqueSSHDestinations(argvs)
        XCTAssertEqual(hosts.map(\.label), ["zeus.local", "snowcrash", "root@192.168.1.113"])
        XCTAssertEqual(hosts[2].user, "root")
        XCTAssertNil(hosts[2].alias)
        XCTAssertEqual(HostEndpoint.parse("zeus.local"), hosts[0], "Restore All must match a host added by hand")
        // DNS names are case-insensitive; user names are not.
        XCTAssertEqual(HostEndpoint.uniqueSSHDestinations([["ssh", "Zeus.Local"], ["ssh", "zeus.local"]]).count, 1)
        XCTAssertTrue(hosts[0].isSameHost(user: "", hostname: "ZEUS.local", port: 0, alias: "ZEUS.local"))
        XCTAssertFalse(hosts[2].isSameHost(user: "Root", hostname: "192.168.1.113", port: 0, alias: nil))
    }
}

/// Reads the supervisor's record format in tests (the same grammar).
enum HostsLockRecordProbe {
    enum Record { case missing, unreadable, record(supervisor: (pid: Int32, start: Int64), child: (pid: Int32, start: Int64)?) }

    static func read(_ path: String) -> Record {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return .missing }
        let p = text.split(separator: " ").compactMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard p.count == 4 else { return .unreadable }
        return .record(supervisor: (Int32(p[0]), p[1]), child: p[2] > 0 ? (Int32(p[2]), p[3]) : nil)
    }

}

/// A value shared with a helper thread in a test.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ new: Value) { lock.lock(); value = new; lock.unlock() }
}
