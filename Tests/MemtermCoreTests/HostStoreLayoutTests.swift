import XCTest
@testable import MemtermCore

/// FR-69: where the shared records live under a store root and which
/// revision files a writer may prune.
final class HostStoreLayoutTests: XCTestCase {
    private let ws = "0c7d9a42-5b1e-4f3a-8d2c-9e6b1a4f7c33"

    func testPathsAreUnderTheVersionedWorkspaceDirectory() throws {
        let layout = try HostStoreLayout(storeRoot: "/share/CACHEDEV1_DATA/.memterm")
        XCTAssertEqual(layout.workspacesDir, "/share/CACHEDEV1_DATA/.memterm/hosts/v1/workspaces")
        XCTAssertEqual(try layout.workspaceDir(ws), "/share/CACHEDEV1_DATA/.memterm/hosts/v1/workspaces/\(ws)")
        XCTAssertEqual(try layout.revisionPath(ws, revision: 12),
                       "/share/CACHEDEV1_DATA/.memterm/hosts/v1/workspaces/\(ws)/rev-000000012.json")
    }

    func testStoreRootMustBeASafeAbsolutePath() {
        for bad in ["", "relative/.memterm", "/share/../etc", "/share/./x", "/share//x", "/share/x\n", "/share/x/"] {
            XCTAssertThrowsError(try HostStoreLayout(storeRoot: bad), bad.debugDescription)
        }
        XCTAssertNoThrow(try HostStoreLayout(storeRoot: "/"))
    }

    func testWorkspaceIdMustBeAUuid() throws {
        let layout = try HostStoreLayout(storeRoot: "/root/.memterm")
        XCTAssertThrowsError(try layout.workspaceDir("../../etc"))
        XCTAssertThrowsError(try layout.revisionPath("x", revision: 1))
        XCTAssertThrowsError(try layout.revisionPath(ws, revision: 0))
    }

    func testRevisionNamesParseStrictly() {
        XCTAssertEqual(HostStoreLayout.revision(fromFileName: "rev-000000012.json"), 12)
        for bad in ["rev-12.json", "rev-000000012.json.tmp", "rev--00000012.json", "x-000000012.json",
                    "rev-00000001a.json", ".rev-000000012.json"] {
            XCTAssertNil(HostStoreLayout.revision(fromFileName: bad), bad)
        }
    }

    func testLatestAndPruneKeepTheTwoNewestCompleteRevisions() {
        let names = ["rev-000000001.json", "rev-000000003.json", "rev-000000002.json",
                     "stage-abc.tmp", "rev-000000004.json", "notes.txt"]
        XCTAssertEqual(HostStoreLayout.latestRevision(in: names), 4)
        XCTAssertEqual(HostStoreLayout.prunable(in: names, keep: 2).sorted(),
                       ["rev-000000001.json", "rev-000000002.json"])
        XCTAssertEqual(HostStoreLayout.prunable(in: ["rev-000000001.json"], keep: 2), [])
        XCTAssertNil(HostStoreLayout.latestRevision(in: ["notes.txt"]))
    }

    func testAnExplicitDeletePurgesEveryEarlierPayload() {
        let names = ["rev-000000003.json", "rev-000000004.json", "rev-000000005.json"]
        XCTAssertEqual(HostStoreLayout.prunable(in: names, latestIsTombstone: true).sorted(),
                       ["rev-000000003.json", "rev-000000004.json"])
        XCTAssertEqual(HostStoreLayout.prunable(in: ["rev-000000005.json"], latestIsTombstone: true), [])
    }
}
