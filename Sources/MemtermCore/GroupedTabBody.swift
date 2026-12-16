import Foundation

/// Founder 2026-12-16: inside a tab group's box the tabs read as one segmented
/// control, because an unselected tab's body is a faint wash the box's tint
/// shows through. A grouped tab's body is OPAQUE: the strip's ground with the
/// tab's wash flattened onto it, so every tab is its own chip sitting in the
/// group's tinted box (the enclosure mockup, look A).
public enum GroupedTabBody {
    /// The group box's fill (TabGroupBoxView): the group color at this alpha
    /// over the strip ground.
    public static let boxFillAlpha = 0.16
    /// Label-color wash on an untinted grouped tab. Unselected is the bare
    /// ground: darker than every box on dark chrome, so the box's color shows
    /// as a frame around each chip.
    public static let unselectedWash = 0.0
    public static let hoveredWash = 0.06
    public static let selectedWash = 0.18
    /// A tinted tab keeps its usual alphas (TabItemView), flattened.
    public static let tintedUnselected = 0.32
    public static let tintedHovered = 0.45

    /// The opaque body color. `ground` is the theme background the chrome
    /// rows are painted with (nil = memterm's black). The wash goes toward
    /// white on dark chrome and black on light chrome (the label color).
    public static func fill(ground: ConfigRGB?, tint: ConfigRGB?, selected: Bool, hovered: Bool) -> ConfigRGB {
        let base = ground ?? ConfigRGB(red: 0, green: 0, blue: 0)
        if let tint {
            if selected { return tint }
            return ChromeContrast.composite(tint, over: base, alpha: hovered ? tintedHovered : tintedUnselected)
        }
        let label = ChromeContrast.prefersLightChrome(themeBackground: base)
            ? ConfigRGB(red: 0, green: 0, blue: 0)
            : ConfigRGB(red: 255, green: 255, blue: 255)
        let alpha = selected ? selectedWash : (hovered ? hoveredWash : unselectedWash)
        return ChromeContrast.composite(label, over: base, alpha: alpha)
    }
}
