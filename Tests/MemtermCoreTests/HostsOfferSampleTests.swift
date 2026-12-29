import XCTest
@testable import MemtermCore

/// Codex review 2026-12-27 §4: the 2 s poll inspected every pane's foreground
/// job a second time for the Hosts ssh offer (start time, argv, executable
/// path, start time again), local non-ssh jobs included. The offer now uses
/// the poll's own bracketed sample, and argv decides first: only a plain
/// `ssh host` pays for the kernel executable check.
final class HostsOfferSampleTests: XCTestCase {
    private var confirms = 0
    private func confirm(_ answer: Bool) -> () -> Bool {
        { [unowned self] in self.confirms += 1; return answer }
    }

    func testALocalJobNeverReachesTheExecutableCheck() {
        for argv in [["vim", "x"], ["/bin/sleep", "600"], ["node", "/usr/local/bin/claude"], ["sshd"], []] {
            XCTAssertNil(HostsOfferSample.endpoint(argv: argv, confirm: confirm(true)), "\(argv)")
        }
        XCTAssertEqual(confirms, 0)
    }

    func testAnSSHWithOptionsTheOfferCannotCarryIsNotChecked() {
        XCTAssertNil(HostsOfferSample.endpoint(argv: ["ssh", "-L", "8080:x:80", "host"], confirm: confirm(true)))
        XCTAssertEqual(confirms, 0)
    }

    func testAPlainSSHIsConfirmedOnce() {
        let endpoint = HostsOfferSample.endpoint(argv: ["/usr/bin/ssh", "-p", "2222", "me@box"], confirm: confirm(true))
        XCTAssertEqual(confirms, 1)
        XCTAssertEqual(endpoint, HostEndpoint.fromSSHArgv(["/usr/bin/ssh", "-p", "2222", "me@box"]))
        XCTAssertNotNil(endpoint)
    }

    /// argv[0] says ssh but the kernel's executable is something else (or the
    /// pid was recycled): no offer.
    func testAFailedConfirmationOffersNothing() {
        XCTAssertNil(HostsOfferSample.endpoint(argv: ["ssh", "box"], confirm: confirm(false)))
        XCTAssertEqual(confirms, 1)
    }
}
