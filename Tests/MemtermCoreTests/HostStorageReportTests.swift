import XCTest
@testable import MemtermCore

/// Helper slice 1 (2026-12-07): a read-only look at the host over the shared
/// connection: who it is and whether its store and agent sessions survive a
/// reboot. Nothing is installed or written.
final class HostStorageReportTests: XCTestCase {
    /// The command the host's login shell receives runs the shipped helper
    /// in place, with the request on stdin (no file on the host).
    func testTheShippedHelperRunsInPlaceFromTheCommandString() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", HostConnection.inlineHelperCommand()]
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        stdin.fileHandleForWriting.write(try HostHelperRequest(op: "hello").encode())
        try stdin.fileHandleForWriting.close()
        process.waitUntilExit()
        let response = try HostHelperResponse.parse(stdout.fileHandleForReading.readDataToEndOfFile())
        XCTAssertEqual(response.value("uid"), String(getuid()))
        XCTAssertEqual(response.value("home"), NSHomeDirectory())
    }

    func testHelperRunsOnlyOnTheSharedConnectionAndNeverPrompts() {
        let connection = HostConnection(enrollment: HostEnrollmentRow(id: "E", label: "nas", user: "root", hostname: "nas",
                                                                      port: 0, sshAlias: nil, storeRoot: "~/.memterm",
                                                                      storeId: nil, reconnectPaused: false),
                                        controlPath: "/s/x")
        let args = connection.inlineHelperArguments(.init(id: "0a1b2c3d", path: "/s/x-0a1b2c3d"))
        XCTAssertTrue(args.contains("ControlPath=/s/x-0a1b2c3d"))
        for flag in ["ControlMaster=no", "BatchMode=yes", "ProxyCommand=/usr/bin/false"] { XCTAssertTrue(args.contains(flag), flag) }
        XCTAssertEqual(Array(args.suffix(3).prefix(2)), ["--", "nas"])
        XCTAssertEqual(args.last, HostConnection.inlineHelperCommand())
    }

    func testTheReportSaysWhatWasMeasured() {
        let report = HostStorageReport(entries: [
            .init(label: "Hosts store", path: "/root/.memterm", resolved: "/root/.memterm", exists: true, fstype: "rootfs", unusable: nil),
            // Parent on RAM, the sessions folder itself mounted on disk.
            .init(label: "Codex sessions (default location)", path: "/root/.codex/sessions",
                  resolved: "/share/data/codex-sessions", exists: true, fstype: "ext4", unusable: nil),
            // Not created yet: estimated from the folder that does exist.
            .init(label: "Claude sessions (default location)", path: "/root/.claude/projects",
                  resolved: "/root", exists: false, fstype: "tmpfs", unusable: nil),
            .init(label: "Other", path: "/x", resolved: nil, exists: nil, fstype: nil, unusable: "dangling"),
            .unavailable(label: "Broken", path: "/y"),
        ])
        XCTAssertEqual(report.lines, [
            "Hosts store (/root/.memterm): RAM storage, lost on reboot",
            "Codex sessions (default location) (/root/.codex/sessions, which is /share/data/codex-sessions): disk (ext4), likely kept",
            "Claude sessions (default location) (/root/.claude/projects, not created yet; measured at /root): RAM storage, lost on reboot",
            "Other (/x): not usable (dangling)",
            "Broken (/y): couldn't check",
        ])
        XCTAssertEqual(report.headline,
                       "Hosts store is on RAM storage; Claude sessions (default location) would be (not created yet)")
        XCTAssertEqual(report.historical(since: "Dec 7 11:00").headline,
                       "Last connection: Hosts store is on RAM storage; Claude sessions (default location) would be (not created yet)")
        XCTAssertNil(HostStorageReport(entries: [.init(label: "Hosts store", path: "/h", resolved: "/h", exists: true,
                                                       fstype: "apfs", unusable: nil)]).headline)
        XCTAssertEqual(report.historical(since: "Dec 7 11:00").lines.first, "From the last connection (Dec 7 11:00):")
    }
}
