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
}
