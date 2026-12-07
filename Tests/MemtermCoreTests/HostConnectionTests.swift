import XCTest
@testable import MemtermCore

/// Hosts tabs (2026-12-07 slice): one memterm-owned SSH connection per
/// enrolled host, which panes and helper jobs (image paste) share.
final class HostConnectionTests: XCTestCase {
    private func row(user: String = "root", host: String = "192.168.1.113", port: Int = 22,
                     alias: String? = nil, root: String = "~/.memterm") -> HostEnrollmentRow {
        HostEnrollmentRow(id: "E1", label: "nas", user: user, hostname: host, port: port, sshAlias: alias,
                          storeRoot: root, storeId: nil, reconnectPaused: false)
    }

    func testAddHostAcceptsUserHostPortOrAnAlias() {
        XCTAssertEqual(HostEndpoint.parse("root@192.168.1.113"), HostEndpoint(user: "root", hostname: "192.168.1.113", port: 22, alias: nil))
        XCTAssertEqual(HostEndpoint.parse(" me@nas.local:2222 "), HostEndpoint(user: "me", hostname: "nas.local", port: 2222, alias: nil))
        XCTAssertEqual(HostEndpoint.parse("ssh root@box"), HostEndpoint(user: "root", hostname: "box", port: 22, alias: nil),
                       "pasting a whole ssh command works")
        XCTAssertEqual(HostEndpoint.parse("prod"), HostEndpoint(user: "", hostname: "prod", port: 22, alias: "prod"))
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
        XCTAssertEqual(connection.paneArguments(), [
            "-o", "ControlPath=/s/abc", "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
            "-o", "ClearAllForwardings=yes", "-o", "PermitLocalCommand=no",
            "-l", "root", "-p", "2222",
            "-o", "ControlMaster=auto", "-o", "ControlPersist=600",
            "--", "192.168.1.113",
        ])
        let alias = HostConnection(enrollment: row(user: "", host: "prod", alias: "prod"), controlPath: "/s/x")
        XCTAssertEqual(Array(alias.paneArguments().suffix(2)), ["--", "prod"])
        XCTAssertFalse(alias.paneArguments().contains("-l"), "an alias keeps its own configured user")
        XCTAssertFalse(alias.paneArguments().contains("-p"))
    }

    func testAnUploadOnlyRidesTheExistingConnection() {
        let connection = HostConnection(enrollment: row(), controlPath: "/s/abc")
        let args = connection.uploadArguments(fileName: "paste-1.png")
        XCTAssertTrue(args.contains("ControlMaster=no"))
        XCTAssertTrue(args.contains("BatchMode=yes"), "never prompts")
        XCTAssertTrue(args.contains("ProxyCommand=/usr/bin/false"), "no master: fail rather than dial a new connection")
        XCTAssertEqual(Array(args.suffix(3).prefix(2)), ["--", "192.168.1.113"])
        XCTAssertEqual(args.last, HostConnection.uploadCommand(storeRoot: "~/.memterm", fileName: "paste-1.png"))
    }

    func testTheUploadCommandWritesPrivatelyAndPrintsThePath() {
        let script = HostConnection.uploadScript(storeRoot: "~/.memterm", fileName: "paste-1.png")
        XCTAssertEqual(script, #"umask 077; d="$HOME"/'.memterm/pasted'; mkdir -p "$d" && [ -d "$d" ] && [ ! -L "$d" ] && chmod 700 "$d" || exit 3; f="$d"/'paste-1.png'; t="$d"/.'paste-1.png'.$$; set -C; cat > "$t" || { rm -f "$t"; exit 4; }; ln "$t" "$f" || { rm -f "$t"; exit 5; }; rm -f "$t"; printf '%s\n' "$f""#)
        XCTAssertEqual(HostConnection.uploadCommand(storeRoot: "~/.memterm", fileName: "paste-1.png"),
                       "sh -c '" + script.replacingOccurrences(of: "'", with: #"'\''"#) + "'")
        XCTAssertTrue(HostConnection.uploadScript(storeRoot: "/share/Data/my store", fileName: "a.png")
            .hasPrefix(#"umask 077; d='/share/Data/my store/pasted';"#))
    }

    /// Codex review #1: the host's reply is exactly one absolute path line.
    func testOnlyASingleCleanPathReplyIsAccepted() {
        XCTAssertEqual(HostConnection.parseUploadReply(Data("/home/me/.memterm/pasted/a-1.png\n".utf8)),
                       "/home/me/.memterm/pasted/a-1.png")
        for bad in ["/a\n/b\n", "/a", "relative\n", "/a\rb\n", "/a\u{1b}]0;x\u{7}\n", "\n", "/a\n\n"] {
            XCTAssertNil(HostConnection.parseUploadReply(Data(bad.utf8)), bad.debugDescription)
        }
    }

    /// Codex review #2: a dropped link keeps the pane, waiting for Enter;
    /// a clean exit ends it. Runs the real wrapper under sh with a fake ssh.
    private func runWrapper(waitFirst: Bool, sshExits: [Int32], input: String) throws -> (output: String, status: Int32) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-wrap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let counter = dir.appendingPathComponent("n").path
        let fake = dir.appendingPathComponent("ssh").path
        let codes = sshExits.map(String.init).joined(separator: " ")
        try """
        #!/bin/sh
        n=$(cat '\(counter)' 2>/dev/null || echo 0); echo $((n + 1)) > '\(counter)'
        set -- \(codes); shift $n; echo "fake ssh run $n args: $*" >/dev/null; echo "ssh-ran"; exit ${1:-0}
        """.write(toFile: fake, atomically: true, encoding: .utf8)
        chmod(fake, 0o755)
        let connection = HostConnection(enrollment: row(), controlPath: "/s/abc")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = connection.paneWrapperArguments(waitFirst: waitFirst, sshPath: fake)
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        process.waitUntilExit()
        return (String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), process.terminationStatus)
    }

    func testADroppedLinkWaitsForEnterAndAPlainExitEnds() throws {
        let dropped = try runWrapper(waitFirst: false, sshExits: [255, 0], input: "\n")
        XCTAssertTrue(dropped.output.contains("Disconnected from nas"), dropped.output)
        XCTAssertEqual(dropped.output.components(separatedBy: "ssh-ran").count - 1, 2, "reconnected once, on Enter")
        XCTAssertEqual(dropped.status, 0)
        let quit = try runWrapper(waitFirst: false, sshExits: [0], input: "")
        XCTAssertEqual(quit.output.components(separatedBy: "ssh-ran").count - 1, 1)
        XCTAssertFalse(quit.output.contains("Disconnected"))
        let closedWhileWaiting = try runWrapper(waitFirst: false, sshExits: [255], input: "")
        XCTAssertEqual(closedWhileWaiting.output.components(separatedBy: "ssh-ran").count - 1, 1,
                       "no Enter, no reconnect")
    }

    func testARestoredHostsPaneConnectsOnlyAfterEnter() throws {
        let none = try runWrapper(waitFirst: true, sshExits: [0], input: "")
        XCTAssertTrue(none.output.contains("Press Enter to connect"), none.output)
        XCTAssertFalse(none.output.contains("ssh-ran"))
        let pressed = try runWrapper(waitFirst: true, sshExits: [0], input: "\n")
        XCTAssertTrue(pressed.output.contains("ssh-ran"))
    }

    /// Reopen as a Hosts tab: only a plain interactive `ssh` offers it.
    func testOnlyAPlainSSHCommandOffersAHostsTab() {
        XCTAssertEqual(HostEndpoint.fromSSHArgv(["ssh", "snowcrash"]),
                       HostEndpoint(user: "", hostname: "snowcrash", port: 22, alias: "snowcrash"))
        XCTAssertEqual(HostEndpoint.fromSSHArgv(["/usr/bin/ssh", "root@192.168.1.113"]),
                       HostEndpoint(user: "root", hostname: "192.168.1.113", port: 22, alias: nil))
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
}
