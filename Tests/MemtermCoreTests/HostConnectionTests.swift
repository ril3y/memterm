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
        XCTAssertEqual(HostConnection.uploadCommand(storeRoot: "~/.memterm", fileName: "paste-1.png"),
                       #"sh -c 'umask 077; d="$HOME"/'\''.memterm/pasted'\''; mkdir -p "$d" && cat > "$d"/'\''paste-1.png'\'' && printf "%s\n" "$d"/'\''paste-1.png'\'''"#)
        XCTAssertEqual(HostConnection.uploadCommand(storeRoot: "/share/Data/my store", fileName: "a.png"),
                       #"sh -c 'umask 077; d='\''/share/Data/my store/pasted'\''; mkdir -p "$d" && cat > "$d"/'\''a.png'\'' && printf "%s\n" "$d"/'\''a.png'\'''"#)
    }
}
