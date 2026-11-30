import XCTest
@testable import MemtermCore

/// Founder ask 2026-11-30: with the drop-down off, the same hotkey hides
/// memterm and brings it back (opt-in: [dropdown] window_hotkey).
final class WindowHotkeyTests: XCTestCase {
    func testFrontmostWithAWindowShowingHides() {
        XCTAssertEqual(WindowHotkey.action(appActive: true, appHidden: false, hasVisibleWindow: true), .hide)
    }

    func testHiddenInactiveOrWindowlessShows() {
        XCTAssertEqual(WindowHotkey.action(appActive: true, appHidden: true, hasVisibleWindow: false), .show)
        XCTAssertEqual(WindowHotkey.action(appActive: false, appHidden: false, hasVisibleWindow: true), .show,
                       "behind another app: bring it forward, don't hide")
        XCTAssertEqual(WindowHotkey.action(appActive: true, appHidden: false, hasVisibleWindow: false), .show)
    }

    func testTheHotkeyRegistersForEitherMode() {
        XCTAssertTrue(WindowHotkey.registersHotkey(dropdownEnabled: true, windowHotkey: false))
        XCTAssertTrue(WindowHotkey.registersHotkey(dropdownEnabled: false, windowHotkey: true))
        XCTAssertFalse(WindowHotkey.registersHotkey(dropdownEnabled: false, windowHotkey: false))
    }

    func testConfigRoundTripsWindowHotkey() throws {
        let c = Config.parse("[dropdown]\nwindow_hotkey = true\n")
        XCTAssertTrue(c.dropdownWindowHotkey)
        XCTAssertFalse(Config.parse("").dropdownWindowHotkey, "off by default")
        XCTAssertTrue(Config.parse(c.serialize()).dropdownWindowHotkey)
    }

    /// Codex hold 2026-11-30: show brings back the ACTIVE workspace's window,
    /// never a hidden host of another workspace; none there → make one.
    func testShowPicksTheActiveWorkspacesWindowOrCreates() {
        let hosts: [WindowHotkey.HostInfo] = [
            .init(workspaceId: "other", hasTabs: true),
            .init(workspaceId: "active", hasTabs: false),
            .init(workspaceId: "active", hasTabs: true),
        ]
        XCTAssertEqual(WindowHotkey.showTarget(hosts: hosts, activeWorkspaceId: "active"), .existing(2))
        XCTAssertEqual(WindowHotkey.showTarget(hosts: Array(hosts.prefix(2)), activeWorkspaceId: "active"), .create)
        XCTAssertEqual(WindowHotkey.showTarget(hosts: [], activeWorkspaceId: "active"), .create)
    }

    func testTheAppStaysResidentWhileTheHotkeyIsRegistered() {
        XCTAssertFalse(WindowHotkey.terminatesAfterLastWindow(dropdownEnabled: false, windowHotkey: true, hasTabs: false))
        XCTAssertFalse(WindowHotkey.terminatesAfterLastWindow(dropdownEnabled: true, windowHotkey: false, hasTabs: false))
        XCTAssertTrue(WindowHotkey.terminatesAfterLastWindow(dropdownEnabled: false, windowHotkey: false, hasTabs: false))
        XCTAssertFalse(WindowHotkey.terminatesAfterLastWindow(dropdownEnabled: false, windowHotkey: false, hasTabs: true))
    }

    /// Codex hold 2026-11-30: with two windows in the active workspace, the
    /// one focused before hiding comes back (it gets the next keystroke).
    func testShowPrefersTheLastFocusedWindowOfTheActiveWorkspace() {
        let two: [WindowHotkey.HostInfo] = [
            .init(workspaceId: "active", hasTabs: true),
            .init(workspaceId: "active", hasTabs: true, lastFocused: true),
        ]
        XCTAssertEqual(WindowHotkey.showTarget(hosts: two, activeWorkspaceId: "active"), .existing(1))
        let focusedElsewhere: [WindowHotkey.HostInfo] = [
            .init(workspaceId: "active", hasTabs: true),
            .init(workspaceId: "other", hasTabs: true, lastFocused: true),
        ]
        XCTAssertEqual(WindowHotkey.showTarget(hosts: focusedElsewhere, activeWorkspaceId: "active"), .existing(0),
                       "a last-focused window of another workspace never wins")
        let focusedEmpty: [WindowHotkey.HostInfo] = [
            .init(workspaceId: "active", hasTabs: false, lastFocused: true),
            .init(workspaceId: "active", hasTabs: true),
        ]
        XCTAssertEqual(WindowHotkey.showTarget(hosts: focusedEmpty, activeWorkspaceId: "active"), .existing(1))
    }
}

