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
        let args = connection.inlineHelperArguments()
        for flag in ["ControlMaster=no", "BatchMode=yes", "ProxyCommand=/usr/bin/false"] { XCTAssertTrue(args.contains(flag), flag) }
        XCTAssertEqual(Array(args.suffix(3).prefix(2)), ["--", "nas"])
        XCTAssertEqual(args.last, HostConnection.inlineHelperCommand())
    }

    func testTheReportSaysWhatSurvivesAReboot() {
        let report = HostStorageReport(entries: [
            .init(label: "Hosts store", path: "/root/.memterm", fstype: "rootfs", unusable: nil),
            .init(label: "Codex sessions", path: "/root/.codex", fstype: "tmpfs", unusable: nil),
            .init(label: "Claude sessions", path: "/share/home/.claude", fstype: "ext4", unusable: nil),
            .init(label: "Other", path: "/x", fstype: nil, unusable: "dangling"),
        ])
        XCTAssertEqual(report.lines, [
            "Hosts store (/root/.memterm): RAM storage, lost on reboot",
            "Codex sessions (/root/.codex): RAM storage, lost on reboot",
            "Claude sessions (/share/home/.claude): disk (ext4), likely kept",
            "Other (/x): not usable (dangling)",
        ])
        XCTAssertEqual(report.headline, "Hosts store and Codex sessions are on RAM storage")
        XCTAssertNil(HostStorageReport(entries: [.init(label: "Hosts store", path: "/h", fstype: "apfs", unusable: nil)]).headline)
    }
}
