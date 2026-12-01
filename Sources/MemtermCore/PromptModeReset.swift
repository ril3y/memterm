/// Input-reporting modes (and the keyboard protocol) a program turns on for
/// itself and must turn off on exit. One that dies first (an SSH session that drops mid-tmux, a crashed
/// TUI) leaves the terminal reporting every mouse move to the shell as text
/// (`35;210;1M35;208;1M…`), and the pane is unusable until `reset`.
///
/// memterm's own zsh precmd prints this right before its OSC 133;A, so it
/// travels in the shell's output stream: ordered with everything else the
/// pane receives, and only ever from the local shell drawing its prompt (a
/// remote shell's or program's own 133;A changes nothing). It only changes
/// the terminal's state; nothing is sent to shell input and nothing runs.
public enum PromptModeReset {
    /// 1000 X11 mouse, 1001 highlight, 1002 button-event, 1003 any-event,
    /// 1004 focus in/out, 1005 UTF-8, 1006 SGR, 1015 urxvt, 1016 SGR-pixel.
    /// The screen buffer (1049) and bracketed paste (2004, the shell's own)
    /// are left alone.
    public static let modes = [1000, 1001, 1002, 1003, 1004, 1005, 1006, 1015, 1016]

    /// The kitty keyboard protocol (founder bug 2026-11-30, second report:
    /// Claude Code over SSH turned it on, the session dropped, and Ctrl+C
    /// arrived as `ESC[99;5u`, so nothing could be interrupted). Pop every
    /// pushed mode (the stack holds at most 16), then set the flags to zero.
    public static let keyboardProtocolReset = "\u{1b}[<16u\u{1b}[=0;1u"

    public static let sequence: String = modes.map { "\u{1b}[?\($0)l" }.joined() + keyboardProtocolReset

    /// The same sequence as a printf format (`\e` escapes), for the zsh
    /// precmd in `ShellIntegration`.
    public static let zshPrintfFormat: String = sequence.replacingOccurrences(of: "\u{1b}", with: "\\e")
}
