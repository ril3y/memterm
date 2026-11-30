import Foundation
import MemtermRemoteKit

// Config model + parsing, AppKit-free so it is testable headlessly. Colors are
// plain RGB triples here; the executable maps them to NSColor / SwiftTerm
// colors, and resolves font *names* chosen by `resolveFontName` into NSFonts.

public struct ConfigRGB: Equatable {
    public let red: Int
    public let green: Int
    public let blue: Int

    public init(red: Int, green: Int, blue: Int) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// `#rrggbb` (leading `#` optional). The single hex parser for config
    /// values, presets, and scheme imports.
    public init?(hex: String) {
        var h = hex.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("#") { h.removeFirst() }
        guard h.count == 6, let v = Int(h, radix: 16) else { return nil }
        self.init(red: (v >> 16) & 0xff, green: (v >> 8) & 0xff, blue: v & 0xff)
    }

    public var hexString: String {
        String(format: "#%02x%02x%02x", red, green, blue)
    }
}

public struct Config {
    public var fontFamily: String?
    public var fontSize: Double = 13
    public var copyOnSelect = true
    /// Founder UX: the always-visible workspace bar under the tab bar. Shown
    /// by default (the founder wants to SEE workspaces); `workspace_bar =
    /// false` hides it.
    public var workspaceBar = true
    /// Spec 2026-10-02 §7: where the workspace bar sits — `top` (the row
    /// above the tab strip, default) or a `left` / `right` sidebar.
    public var workspaceBarPosition = WorkspaceBarPosition.top
    /// DEPRECATED NO-OP (custom-tab-chrome stage 2): memterm's own tab strip
    /// is the window's titlebar surface and is always visible — collapsing it
    /// would orphan titles, rename, drag, and activity. The key stays parsed
    /// (and written back) so existing config files round-trip without noise.
    public var alwaysShowTabBar = true
    public var scrollbackLines = 10_000
    /// Founder-amended FR-56 retention: archived sessions (closed tabs'
    /// frozen scrollback + history) older than this many days are deleted at
    /// launch. 0 keeps the archive forever. Age-based rather than a size cap:
    /// "how far back can I search" is the promise users can reason about.
    public var archiveRetentionDays = 90
    public var shell: String?
    /// FR-5 / per-tab history: spawn zsh panes through the ZDOTDIR wrapper
    /// (per-tab ↑ history, OSC 7 cwd, OSC 133 prompt marks). `false` spawns
    /// shells exactly as before the feature existed. zsh only this stage;
    /// other shells always spawn plain.
    public var shellIntegration = true
    /// iTerm2 parity: ⌘T/⌘N (and the tab bar's "+") open in the key pane's
    /// current directory (kernel-truth cwd — works without shell integration).
    public var newTabSameCwd = true
    /// iTerm2 parity: Option sends Esc+ (meta) for readline/emacs word chords.
    /// SwiftTerm's default; `false` restores macOS special-character typing.
    public var optionAsMeta = true
    /// One of `bellStyles` (SwiftTerm BellStyle tagNames).
    public var bellStyle = "sound"
    /// A named macOS sound from `bellSounds`, or nil for the system beep.
    /// Only heard when `bellStyle` includes sound.
    public var bellSound: String?
    /// One of `cursorStyles`, mapped onto SwiftTerm's six CursorStyle cases.
    public var cursorStyle = "blink-block"
    /// Founder confirm-quit stage: ⌘Q with running foreground jobs asks first
    /// (plain shells quit instantly either way — FR-20 stays lossless).
    public var confirmQuit = true
    /// Founder ask 2026-09-09: the hover ✕ / Close Tab ask first; the sheet's
    /// "Don't ask me again" box writes this back as false.
    public var confirmCloseTab = true

    // Quake-style drop-down terminal (founder ask 2026-09-09), the [dropdown]
    // table. Off by default: a GLOBAL hotkey must be the user's choice.
    public var dropdownEnabled = false
    /// DropdownTrigger spelling: a combo ("ctrl+`", "cmd+shift+t", "f12") or
    /// "double-tap ctrl|opt|shift|cmd|esc".
    public var dropdownHotkey = "ctrl+`"
    /// Founder ask 2026-11-30: with the drop-down off, the hotkey hides
    /// memterm and brings it back. Opt-in (registers a global hotkey).
    public var dropdownWindowHotkey = false
    /// DropdownLayout.Edge raw value: top | left | right.
    public var dropdownEdge = "top"
    /// Fractions of the screen's visible frame (DropdownLayout.sizeRange).
    public var dropdownWidth = 1.0
    public var dropdownHeight = 0.5
    /// DropdownLayout.Align raw value for the top edge: left | center | right.
    public var dropdownAlign = "center"
    public var dropdownHideOnFocusLoss = true
    /// Which screen the panel drops on: mouse | main.
    public var dropdownScreen = "mouse"
    /// Slide duration; 0 = instant.
    public var dropdownAnimationMs = 150

    public static let dropdownScreens = ["mouse", "main"]
    public static let dropdownAnimationRange = 0...600
    /// Vertical line-spacing multiplier (SwiftTerm's lineSpacing), 1.0–1.6.
    public var lineSpacing = 1.0
    /// Terminal mouse reporting (vim/htop capture the mouse). SwiftTerm's
    /// allowMouseReporting; false forces native selection everywhere.
    public var allowMouseReporting = true
    /// feature/serial: what Enter transmits in NEW serial panes — one of
    /// `serialLineEndings` (per-pane override in the connect sheet; per-device
    /// profiles remember the last choice). CRLF is the research consensus
    /// default for Arduino/ESP-class monitors.
    public var serialTxLineEnding = "crlf"
    /// feature/serial: local echo default for NEW serial panes (most firmware
    /// echoes for itself, so off by default).
    public var serialLocalEcho = false
    /// Window background opacity, 0.3–1.0 (1.0 = opaque). Applied as
    /// background-color alpha, never window alpha — text stays crisp.
    public var windowOpacity = 1.0
    /// Behind-window blur (NSVisualEffectView). Only meaningful when
    /// `windowOpacity` < 1.
    public var windowBlur = false
    public var themeBackground: ConfigRGB?
    public var themeForeground: ConfigRGB?
    public var themeCursor: ConfigRGB?
    /// Selection highlight (SwiftTerm selectedTextBackgroundColor).
    public var themeSelection: ConfigRGB?
    /// Display label for the preset/import the theme keys came from. Derived,
    /// never authoritative (FR-44: the color keys are the source of truth);
    /// cleared whenever a color is edited by hand.
    public var themePreset: String?
    public var ansiColors: [ConfigRGB]?  // exactly 16 when present

    // Remote attach (decision doc 2026-09-19), the [remote] table. OFF by
    // default and opt-in per install: REQUIREMENTS' "no accounts, no cloud,
    // no telemetry" means an untouched memterm never opens an outbound
    // socket. The relay is blind (end-to-end encrypted) and self-hostable,
    // so the URL is a plain string the user may point at their own box.
    public var remoteEnabled = false
    public var remoteRelayURL = "wss://memterm-relay.fly.dev"
    /// Where the browser client is served from.
    ///
    /// The default is this repository's GitHub Pages site, built by its own
    /// CI from `relay/web`. That is the security review's C1 answer:
    /// whoever serves the page chooses the JavaScript that encrypts for a
    /// browser device, so it can read every pane and type into the Mac —
    /// and the relay, which used to serve it, is now only a forwarder of
    /// bytes. The trust moves to GitHub and to a public commit history.
    ///
    /// Empty is still meaningful, and now means the SELF-HOSTED case: the
    /// relay serves the page too, so the QR points at the relay's own
    /// origin. A self-hoster sets this to their relay's https origin, or to
    /// any other static host holding a copy of `relay/web`.
    public static let defaultRemoteWebURL = "https://ril3y.github.io/memterm/"
    public var remoteWebURL = Config.defaultRemoteWebURL
    /// Why a `web_url` in the file was ignored, if one was (security
    /// re-review N1). Set by `parse`, never written back to the file, and
    /// logged once by the remote host — the parser stays pure, and the user
    /// still finds out rather than silently pairing against the default
    /// while their config says otherwise.
    public var remoteWebURLWarning: String?

    // FR-61 / FR-62 — agent status and alerts, the [agents] table. On by
    // default: everything stays on this Mac and nothing is ever typed or run.
    public var agentsStatus = true
    /// FR-66: agents in panes can message each other through memterm's
    /// mailbox (`memterm agent …`). Off by default; panes enroll when their
    /// shell starts while this is on.
    public var agentsMessaging = false
    public var agentsNotifyBlocked = true
    public var agentsNotifyDone = true
    public var agentsDockBadge = true
    /// A named macOS sound from `bellSounds` played with each alert; nil = silent.
    public var agentsSound: String?

    public init() {}

    // Nerd-font-first default chain: the founder's powerline prompt renders "?"
    // boxes without one of these. SFMono-Regular is SF Mono's PostScript name.
    public static let fontCandidates = [
        "MesloLGS NF", "MesloLGS Nerd Font",
        "JetBrainsMono Nerd Font Mono", "JetBrainsMono Nerd Font",
        "Hack Nerd Font Mono", "FiraCode Nerd Font Mono",
        "SF Mono", "SFMono-Regular", "Menlo",
    ]

    /// Valid `bell_style` values — SwiftTerm's BellStyle tagNames verbatim.
    public static let bellStyles = ["none", "sound", "visual", "soundAndVisual"]

    /// Valid `bell_sound` values — the classic named macOS system sounds
    /// (present in /System/Library/Sounds on every supported macOS).
    public static let bellSounds = ["Basso", "Blow", "Bottle", "Frog", "Funk",
                                    "Glass", "Hero", "Morse", "Ping", "Pop",
                                    "Purr", "Sosumi", "Submarine", "Tink"]

    /// `line_spacing` bounds (SwiftTerm honors any multiplier; beyond 1.6 the
    /// grid falls apart visually).
    public static let lineSpacingRange = 1.0...1.6
    /// `window_opacity` bounds (below 30% the terminal stops being readable).
    public static let windowOpacityRange = 0.3...1.0

    /// Valid `cursor_style` values, in the order Settings shows them.
    public static let cursorStyles = ["blink-block", "steady-block",
                                      "blink-underline", "steady-underline",
                                      "blink-bar", "steady-bar"]

    /// Valid `serial_tx_line_ending` values (SerialLineEnding raw values).
    public static let serialLineEndings = SerialLineEnding.configValues

    /// MEMTERM_CONFIG_PATH overrides the config location, parallel to
    /// MEMTERM_STATE_DIR (TESTING.md §2.2): probe/smoke runs and the verify
    /// config matrix point this at generated files so gate coverage never
    /// silently depends on — or writes into — the runner's ~/.config/memterm.
    public static var configURL: URL {
        if let override = ProcessInfo.processInfo.environment["MEMTERM_CONFIG_PATH"],
           !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/memterm/config.toml")
    }

    /// The configured family if installed, else the first installed candidate,
    /// else nil (caller falls back to the system monospaced font).
    public static func resolveFontName(preferred: String?,
                                       isAvailable: (String) -> Bool) -> String? {
        if let preferred, !preferred.isEmpty, isAvailable(preferred) { return preferred }
        return fontCandidates.first(where: isAvailable)
    }

    public static func load(from url: URL = configURL) -> Config {
        createDefaultFileIfMissing(at: url)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return Config() }
        return parse(text)
    }

    public static func parse(_ text: String) -> Config {
        var c = Config()
        let values = parseTomlSubset(text)

        if let s = string(values["font_family"]), !s.isEmpty { c.fontFamily = s }
        if let n = number(values["font_size"]), n > 4 { c.fontSize = n }
        if let b = boolean(values["copy_on_select"]) { c.copyOnSelect = b }
        if let b = boolean(values["workspace_bar"]) { c.workspaceBar = b }
        if let s = string(values["workspace_bar_position"]),
           let position = WorkspaceBarPosition(rawValue: s) { c.workspaceBarPosition = position }
        if let b = boolean(values["always_show_tab_bar"]) { c.alwaysShowTabBar = b }
        if case .int(let n)? = values["scrollback_lines"], n >= 0 { c.scrollbackLines = n }
        if case .int(let n)? = values["archive_retention_days"], n >= 0 { c.archiveRetentionDays = n }
        if let s = string(values["shell"]), !s.isEmpty { c.shell = s }
        if let b = boolean(values["shell_integration"]) { c.shellIntegration = b }
        if let b = boolean(values["new_tab_same_cwd"]) { c.newTabSameCwd = b }
        if let b = boolean(values["option_as_meta"]) { c.optionAsMeta = b }
        // Unknown style values keep the defaults (never a broken terminal).
        if let s = string(values["bell_style"]), bellStyles.contains(s) { c.bellStyle = s }
        if let s = string(values["bell_sound"]), bellSounds.contains(s) { c.bellSound = s }
        if let s = string(values["cursor_style"]), cursorStyles.contains(s) { c.cursorStyle = s }
        if let s = string(values["serial_tx_line_ending"]), serialLineEndings.contains(s) {
            c.serialTxLineEnding = s
        }
        if let b = boolean(values["serial_local_echo"]) { c.serialLocalEcho = b }
        if let b = boolean(values["confirm_quit"]) { c.confirmQuit = b }
        if let b = boolean(values["confirm_close_tab"]) { c.confirmCloseTab = b }
        if let b = boolean(values["dropdown.enabled"]) { c.dropdownEnabled = b }
        if let b = boolean(values["dropdown.window_hotkey"]) { c.dropdownWindowHotkey = b }
        if let s = string(values["dropdown.hotkey"]), let trigger = DropdownTrigger.parse(s) {
            c.dropdownHotkey = trigger.configString
        }
        if let s = string(values["dropdown.edge"]), DropdownLayout.Edge(rawValue: s) != nil {
            c.dropdownEdge = s
        }
        if let n = number(values["dropdown.width"]) {
            c.dropdownWidth = (DropdownLayout.clamp(n) * 100).rounded() / 100
        }
        if let n = number(values["dropdown.height"]) {
            c.dropdownHeight = (DropdownLayout.clamp(n) * 100).rounded() / 100
        }
        if let s = string(values["dropdown.align"]), DropdownLayout.Align(rawValue: s) != nil {
            c.dropdownAlign = s
        }
        if let b = boolean(values["dropdown.hide_on_focus_loss"]) { c.dropdownHideOnFocusLoss = b }
        if let s = string(values["dropdown.screen"]), dropdownScreens.contains(s) { c.dropdownScreen = s }
        if case .int(let n)? = values["dropdown.animation_ms"] {
            c.dropdownAnimationMs = min(max(n, dropdownAnimationRange.lowerBound),
                                        dropdownAnimationRange.upperBound)
        }
        if let b = boolean(values["remote.enabled"]) { c.remoteEnabled = b }
        // An empty relay_url would leave the host with nothing to dial, so it
        // keeps the default rather than producing a URL that cannot parse.
        if let s = string(values["remote.relay_url"]), !s.isEmpty { c.remoteRelayURL = s }
        // Unlike relay_url, empty is MEANINGFUL here: it means "the relay
        // serves the page as well", the self-hosted case — so a blank value
        // is kept rather than replaced by the Pages default.
        //
        // Anything else is validated (security re-review N1): this key
        // decides which origin a scanned QR opens, and that page is handed
        // the pairing secret, so a plaintext or credential-bearing origin
        // is ignored in favour of the default rather than honoured.
        if let s = string(values["remote.web_url"]) {
            switch RemotePairingPage.check(webURL: s) {
            case .accepted:
                c.remoteWebURL = s
            case .rejected(let reason):
                c.remoteWebURL = defaultRemoteWebURL
                c.remoteWebURLWarning =
                    "[remote] web_url \"\(s)\" ignored — \(reason). Using \(defaultRemoteWebURL)"
            }
        }
        if let b = boolean(values["agents.status"]) { c.agentsStatus = b }
        if let b = boolean(values["agents.messaging"]) { c.agentsMessaging = b }
        if let b = boolean(values["agents.notify_blocked"]) { c.agentsNotifyBlocked = b }
        if let b = boolean(values["agents.notify_done"]) { c.agentsNotifyDone = b }
        if let b = boolean(values["agents.dock_badge"]) { c.agentsDockBadge = b }
        if let s = string(values["agents.sound"]), bellSounds.contains(s) { c.agentsSound = s }
        if let b = boolean(values["allow_mouse_reporting"]) { c.allowMouseReporting = b }
        if let b = boolean(values["window_blur"]) { c.windowBlur = b }
        // Numeric knobs clamp into their sane range (a hand-typed 3.0 line
        // spacing yields the max, never a broken grid), rounded to the 2
        // decimals the serializer writes so round trips are exact.
        if let n = number(values["line_spacing"]) {
            c.lineSpacing = (min(max(n, lineSpacingRange.lowerBound),
                                 lineSpacingRange.upperBound) * 100).rounded() / 100
        }
        if let n = number(values["window_opacity"]) {
            c.windowOpacity = (min(max(n, windowOpacityRange.lowerBound),
                                   windowOpacityRange.upperBound) * 100).rounded() / 100
        }

        c.themeBackground = rgb(string(values["theme.background"]))
        c.themeForeground = rgb(string(values["theme.foreground"]))
        c.themeCursor = rgb(string(values["theme.cursor"]))
        c.themeSelection = rgb(string(values["theme.selection"]))
        if let s = string(values["theme.preset"]), !s.isEmpty { c.themePreset = s }

        var ansi: [ConfigRGB] = []
        for i in 0..<16 {
            guard let hex = string(values["theme.ansi\(i)"]), let color = rgb(hex) else {
                ansi = []
                break
            }
            ansi.append(color)
        }
        if ansi.count == 16 { c.ansiColors = ansi }
        return c
    }

    private static func string(_ v: TomlValue?) -> String? {
        if case .string(let s)? = v { return s }
        return nil
    }

    private static func number(_ v: TomlValue?) -> Double? {
        switch v {
        case .int(let n)?: return Double(n)
        case .double(let d)?: return d
        default: return nil
        }
    }

    private static func boolean(_ v: TomlValue?) -> Bool? {
        if case .bool(let b)? = v { return b }
        return nil
    }

    private static func rgb(_ s: String?) -> ConfigRGB? {
        s.flatMap { ConfigRGB(hex: $0) }
    }

    // MARK: - Serialization (Settings UI writes through here; FR-44 keeps the
    // TOML file the on-disk source of truth)

    private static func hex(_ c: ConfigRGB) -> String {
        c.hexString
    }

    private static func twoDecimals(_ n: Double) -> String {
        let rounded = (n * 100).rounded() / 100
        return rounded == rounded.rounded()
            ? String(format: "%.1f", rounded) : String(format: "%.2f", rounded)
    }

    /// Regenerates the config file body from the current values. Unset
    /// optionals stay as commented guidance so the file remains self-teaching.
    public func serialize() -> String {
        var lines: [String] = [
            "# memterm configuration — edited by Settings (⌘,) and by hand.",
            "",
        ]
        if let fontFamily {
            lines.append("font_family = \"\(fontFamily)\"")
        } else {
            lines.append("# font_family = \"MesloLGS NF\"  # default: first installed nerd font")
        }
        lines.append("font_size = \(fontSize == fontSize.rounded() ? String(Int(fontSize)) : String(fontSize))")
        lines.append("copy_on_select = \(copyOnSelect)")
        lines.append("workspace_bar = \(workspaceBar)")
        lines.append("workspace_bar_position = \"\(workspaceBarPosition.rawValue)\"  # top | left | right (a sidebar under the tabs)")
        lines.append("always_show_tab_bar = \(alwaysShowTabBar)  # no-op: memterm's tab strip is always visible")
        lines.append("scrollback_lines = \(scrollbackLines)")
        lines.append("archive_retention_days = \(archiveRetentionDays)  # closed-tab archive kept this long; 0 = forever")
        if let shell {
            lines.append("shell = \"\(shell)\"")
        } else {
            lines.append("# shell = \"/bin/zsh\"  # default: $SHELL, run as a login shell")
        }
        lines.append("shell_integration = \(shellIntegration)  # per-tab ↑ history + prompt marks (zsh)")
        lines.append("new_tab_same_cwd = \(newTabSameCwd)  # new tabs/windows open in the current directory")
        lines.append("option_as_meta = \(optionAsMeta)  # Option sends Esc+ (readline/emacs word keys)")
        lines.append("confirm_quit = \(confirmQuit)  # ⌘Q asks first when foreground jobs are running")
        lines.append("confirm_close_tab = \(confirmCloseTab)  # the tab ✕ / Close Tab ask first (\"Don't ask me again\" turns this off)")
        lines.append("allow_mouse_reporting = \(allowMouseReporting)  # apps (vim, htop) may capture the mouse")
        lines.append("bell_style = \"\(bellStyle)\"  # \(Self.bellStyles.joined(separator: " | "))")
        if let bellSound {
            lines.append("bell_sound = \"\(bellSound)\"  # macOS sound name; unset = system beep")
        } else {
            lines.append("# bell_sound = \"Glass\"  # \(Self.bellSounds.joined(separator: " | ")); unset = system beep")
        }
        lines.append("cursor_style = \"\(cursorStyle)\"  # \(Self.cursorStyles.joined(separator: " | "))")
        lines.append("serial_tx_line_ending = \"\(serialTxLineEnding)\"  # \(Self.serialLineEndings.joined(separator: " | ")) — Enter in serial panes")
        lines.append("serial_local_echo = \(serialLocalEcho)  # echo typed bytes locally in serial panes")
        lines.append("line_spacing = \(Self.twoDecimals(lineSpacing))  # 1.0–1.6 line-height multiplier")
        lines.append("window_opacity = \(Self.twoDecimals(windowOpacity))  # 0.3–1.0 background opacity (1.0 = opaque)")
        lines.append("window_blur = \(windowBlur)  # blur what's behind a translucent window")
        lines.append("")
        lines.append("# Quake-style drop-down terminal (Settings ▸ Appearance)")
        lines.append("[dropdown]")
        lines.append("enabled = \(dropdownEnabled)  # registers the global hotkey")
        lines.append("hotkey = \"\(dropdownHotkey)\"  # ctrl+`, cmd+shift+t, f12 — or double-tap ctrl|opt|shift|cmd|esc (needs Accessibility)")
        lines.append("window_hotkey = \(dropdownWindowHotkey)  # with the drop-down off, the hotkey hides memterm and brings it back")
        lines.append("edge = \"\(dropdownEdge)\"  # top | left | right — the edge it slides from")
        lines.append("width = \(Self.twoDecimals(dropdownWidth))  # fraction of the screen, 0.2–1.0")
        lines.append("height = \(Self.twoDecimals(dropdownHeight))  # fraction of the screen, 0.2–1.0")
        lines.append("align = \"\(dropdownAlign)\"  # left | center | right (top edge only)")
        lines.append("hide_on_focus_loss = \(dropdownHideOnFocusLoss)  # slide away when another window takes focus")
        lines.append("screen = \"\(dropdownScreen)\"  # mouse | main — which screen it drops on")
        lines.append("animation_ms = \(dropdownAnimationMs)  # slide duration, 0 = instant")
        lines.append("")
        lines.append("# Remote attach (Settings ▸ Remote): see and type into these")
        lines.append("# sessions from a phone, through a blind relay.")
        lines.append("[remote]")
        lines.append("enabled = \(remoteEnabled)  # off = memterm never opens an outbound socket")
        lines.append("relay_url = \"\(remoteRelayURL)\"  # your own relay works too — it holds no secrets")
        lines.append("web_url = \"\(remoteWebURL)\"  # where the browser page comes from; blank = your relay serves it")
        lines.append("")
        lines.append("# Agent status (Claude Code, Codex, Gemini): working / needs you / done")
        lines.append("# on tabs and workspaces, with alerts when an agent needs you.")
        lines.append("[agents]")
        lines.append("status = \(agentsStatus)  # show agent state on tabs and workspace chips")
        lines.append("notify_blocked = \(agentsNotifyBlocked)  # notify when an agent needs your input")
        lines.append("notify_done = \(agentsNotifyDone)  # notify when an agent finishes while you're not looking")
        lines.append("dock_badge = \(agentsDockBadge)  # count agents that need you on the Dock icon")
        lines.append("messaging = \(agentsMessaging)  # agents can message each other (memterm agent …); new shells only")
        if let agentsSound {
            lines.append("sound = \"\(agentsSound)\"  # macOS sound name played with each alert; unset = silent")
        } else {
            lines.append("# sound = \"Glass\"  # \(Self.bellSounds.joined(separator: " | ")); unset = silent")
        }
        lines.append("")
        // [theme] stays LAST: its ansi0…15 keys are bare (untabled) names, so
        // any table written after it would be swallowed into [theme] on the
        // next parse.
        lines.append("[theme]")
        if let themePreset { lines.append("preset = \"\(themePreset)\"  # display label; colors below are the truth") }
        if let themeBackground { lines.append("background = \"\(Self.hex(themeBackground))\"") }
        if let themeForeground { lines.append("foreground = \"\(Self.hex(themeForeground))\"") }
        if let themeCursor { lines.append("cursor = \"\(Self.hex(themeCursor))\"") }
        if let themeSelection { lines.append("selection = \"\(Self.hex(themeSelection))\"") }
        if let ansiColors, ansiColors.count == 16 {
            for (i, c) in ansiColors.enumerated() { lines.append("ansi\(i) = \"\(Self.hex(c))\"") }
        } else {
            lines.append("# ansi0 ... ansi15 override the 16 ANSI colors (all 16 required)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public func save(to url: URL = configURL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? serialize().write(to: url, atomically: true, encoding: .utf8)
    }

    public static func createDefaultFileIfMissing(at url: URL = configURL) {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: url.path) else { return }
        try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        let defaults = """
        # memterm configuration — applied at launch. ⌘, opens this file.

        # Font. Default: first installed of MesloLGS NF / JetBrainsMono Nerd Font /
        # Hack Nerd Font / FiraCode Nerd Font / SF Mono / Menlo.
        # font_family = "MesloLGS NF"
        # font_size = 13

        # Selecting text copies it to the clipboard immediately.
        # copy_on_select = true

        # The workspace bar (chips under the tab bar). false hides it.
        # workspace_bar = true
        # Where it sits: top (a row above the tabs) or a left / right sidebar.
        # workspace_bar_position = "top"

        # No-op (kept for old config files): memterm draws its own tab strip
        # and it is always visible.
        # always_show_tab_bar = true

        # scrollback_lines = 10000
        # archive_retention_days = 90   # closed-tab archive kept this long; 0 = forever

        # Default: $SHELL, run as a login shell.
        # shell = "/bin/zsh"

        # Shell integration (zsh): per-tab ↑ history, prompt marks, and
        # directory tracking, injected at spawn — no dotfile edits. false
        # spawns shells exactly as a plain terminal would.
        # shell_integration = true

        # New tabs and windows open in the current pane's directory.
        # new_tab_same_cwd = true

        # Option sends Esc+ (meta) so Opt-B/Opt-F word movement works in the
        # shell. false makes Option type macOS special characters instead.
        # option_as_meta = true

        # ⌘Q asks first when foreground jobs are still running. Plain shells
        # quit instantly either way (quit always keeps your layout/sessions).
        # confirm_quit = true
        # confirm_close_tab = true   # closing a tab asks first; "Don't ask me again" sets false

        # Let terminal apps (vim, htop) capture the mouse. false keeps native
        # text selection everywhere.
        # allow_mouse_reporting = true

        # What the terminal bell does: none | sound | visual | soundAndVisual.
        # bell_style = "sound"
        # bell_sound = "Glass"  # named macOS sound; unset = system beep

        # Cursor: blink-block | steady-block | blink-underline |
        # steady-underline | blink-bar | steady-bar.
        # cursor_style = "blink-block"

        # Serial panes (Shell > New Serial Connection): what Enter transmits
        # (cr | lf | crlf | none) and whether typed bytes echo locally.
        # serial_tx_line_ending = "crlf"
        # serial_local_echo = false

        # Line-height multiplier, 1.0–1.6.
        # line_spacing = 1.0

        # Window background opacity 0.3–1.0 (text stays opaque), plus optional
        # behind-window blur while translucent.
        # window_opacity = 1.0
        # window_blur = false

        # Quake-style drop-down terminal: a global hotkey slides a terminal in
        # from a screen edge and away again. Off until you enable it.
        # [dropdown]
        # enabled = false
        # hotkey = "ctrl+`"      # ctrl+`, cmd+shift+t, f12 — or "double-tap ctrl" (opt|shift|cmd|esc; needs Accessibility)
        # edge = "top"           # top | left | right
        # width = 1.0            # fraction of the screen, 0.2–1.0
        # height = 0.5           # fraction of the screen, 0.2–1.0
        # align = "center"       # left | center | right (top edge only)
        # hide_on_focus_loss = true
        # screen = "mouse"       # mouse | main
        # animation_ms = 150

        # Remote attach: mirror and type into these sessions from a phone.
        # The relay forwards end-to-end-encrypted envelopes it cannot read,
        # and nothing else: the browser page comes from GitHub Pages, built
        # by this project's CI from its own source. Whoever serves that page
        # can read and type for a browser device, so web_url is who you
        # trust — point it at your own relay or static host to change that.
        # Off until you turn it on in Settings ▸ Remote and pair a device.
        # [remote]
        # enabled = false
        # relay_url = "wss://memterm-relay.fly.dev"       # or your own self-hosted relay
        # web_url = "https://ril3y.github.io/memterm/"    # blank = your relay serves the page too

        # Agent status: Claude Code, Codex and Gemini panes show working /
        # needs you / done on their tab and workspace chip. Read-only.
        # [agents]
        # status = true
        # notify_blocked = true   # notify when an agent needs your input
        # notify_done = true      # ...or finishes while you're not looking
        # dock_badge = true       # count of agents that need you
        # sound = "Glass"         # named macOS sound; unset = silent

        # [theme]
        # preset = "memterm-dark"  # display label set by Settings; colors win
        # background = "#1d1f21"
        # foreground = "#c5c8c6"
        # cursor = "#c5c8c6"
        # selection = "#373b41"
        # ansi0 ... ansi15 override the 16 ANSI colors (all 16 required):
        # ansi0 = "#000000"
        """
        try? (defaults + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}
