import XCTest
@testable import MemtermCore

/// Founder 2026-12-16: inside a group box the tabs read as one segmented
/// control, because an unselected tab's body is a 4% wash the box tint shows
/// through. A grouped tab's body is opaque, so each tab is its own chip.
final class GroupedTabBodyTests: XCTestCase {
    private let presets = ["#8e8e93", "#0a84ff", "#28c840", "#febc2e", "#ff5f57", "#bf5af2", "#ff9f0a"]
    private let grounds: [ConfigRGB?] = [nil, ConfigRGB(hex: "#1e1f22"), ConfigRGB(hex: "#ffffff"),
                                         ConfigRGB(hex: "#fdf6e3")]

    private func distance(_ a: ConfigRGB, _ b: ConfigRGB) -> Double {
        let dr = Double(a.red - b.red), dg = Double(a.green - b.green), db = Double(a.blue - b.blue)
        return (dr * dr + dg * dg + db * db).squareRoot()
    }

    private func box(_ hex: String, _ ground: ConfigRGB?) -> ConfigRGB {
        ChromeContrast.composite(ConfigRGB(hex: hex)!, over: ground ?? ConfigRGB(red: 0, green: 0, blue: 0),
                                 alpha: GroupedTabBody.boxFillAlpha)
    }

    func testEveryTabStandsApartFromItsGroupBox() {
        for ground in grounds {
            for hex in presets {
                for selected in [false, true] {
                    let chip = GroupedTabBody.fill(ground: ground, tint: nil, selected: selected, hovered: false)
                    let d = distance(chip, box(hex, ground))
                    XCTAssertGreaterThanOrEqual(d, 25, "\(hex) on \(ground?.hexString ?? "default") selected=\(selected): \(d)")
                }
            }
        }
    }

    func testUnselectedChipIsTheStripGround() {
        let ground = ConfigRGB(hex: "#1e1f22")!
        XCTAssertEqual(GroupedTabBody.fill(ground: ground, tint: nil, selected: false, hovered: false), ground)
        XCTAssertEqual(GroupedTabBody.fill(ground: nil, tint: nil, selected: false, hovered: false),
                       ConfigRGB(red: 0, green: 0, blue: 0), "no theme = memterm's black ground")
    }

    func testSelectedAndHoveredWashTowardTheLabelColor() {
        let dark = ConfigRGB(hex: "#1e1f22")!
        let light = ConfigRGB(hex: "#ffffff")!
        let darkSelected = GroupedTabBody.fill(ground: dark, tint: nil, selected: true, hovered: false)
        let darkHovered = GroupedTabBody.fill(ground: dark, tint: nil, selected: false, hovered: true)
        XCTAssertGreaterThan(darkSelected.red, darkHovered.red, "selected is lighter than hovered on dark chrome")
        XCTAssertGreaterThan(darkHovered.red, dark.red)
        let lightSelected = GroupedTabBody.fill(ground: light, tint: nil, selected: true, hovered: false)
        XCTAssertLessThan(lightSelected.red, light.red, "light chrome washes toward black")
    }

    func testTintedTabsAreFlattenedOntoTheGround() {
        let ground = ConfigRGB(hex: "#1e1f22")!
        let tint = ConfigRGB(hex: "#28c840")!
        XCTAssertEqual(GroupedTabBody.fill(ground: ground, tint: tint, selected: true, hovered: false), tint)
        XCTAssertEqual(GroupedTabBody.fill(ground: ground, tint: tint, selected: false, hovered: false),
                       ChromeContrast.composite(tint, over: ground, alpha: 0.32))
        XCTAssertEqual(GroupedTabBody.fill(ground: ground, tint: tint, selected: false, hovered: true),
                       ChromeContrast.composite(tint, over: ground, alpha: 0.45))
    }
}
