import Foundation

// Compiled-in adapter classification (§8, FR-34/35/37/38): what was running
// in a pane, and the exact command that would bring it back. Offers are
// consent-gated (FR-29) — memterm NEVER auto-executes a captured command,
// and there is no setting to change that.
//
// Shape (extension-architecture stage 1): one protocol conformance per
// adapter behind FR-34's typed interface, explicitly registered in a
// compiled-in array. The `Adapters` facade keeps the public entry points
// (`classify`, `resumeOffer`) byte-for-byte compatible, and two invariants
// live in the facade ON PURPOSE, outside every adapter:
//
//   1. The FR-30 denylist. It runs BEFORE any offer exists — raw-argv check
//      ahead of command composition for re-exec adapters, composed-command
//      check on every candidate — and no adapter can skip, reorder, or
//      override it.
//   2. ~/.claude parsing (`claudeProjectSlug` / `claudeSessionId` /
//      `isValidClaudeSessionId`). Version-fragile knowledge stays in ONE
//      place (REQUIREMENTS §8); ClaudeAdapter calls it, never re-implements.

// MARK: - FR-34 typed adapter interface

/// Flat string map journaled in pane_snapshot.adapter_state.
public typealias AdapterState = [String: String]

/// What `detect` may look at. v0 carries argv + cwd (exe is argv[0]);
/// pid and process-tree fields arrive with later FRs without breaking
/// conformances.
public struct AdapterDetectContext {
    public let argv: [String]
    public let cwd: String?

    public init(argv: [String], cwd: String?) {
        self.argv = argv
        self.cwd = cwd
    }
}

/// FR-34 fidelity class: what a restore of this adapter's pane actually
/// recovers. Metadata for chips/labels — never consulted by the consent or
/// denylist paths.
public enum AdapterFidelity: String {
    /// The original session itself comes back (claude --resume <uuid>).
    case sessionResume = "session-resume"
    /// Identical re-exec of the captured argv; process-internal / remote
    /// state is honestly NOT restored (ssh reconnect, watcher re-run).
    case reexec
    /// A device reconnect ACTION — no command string exists at all (serial).
    case reconnect
    /// Ghost scrollback + cwd + fresh shell only.
    case snapshotOnly = "snapshot-only"
}

/// A candidate restore offer composed by an adapter. NOT yet consent-checked:
/// the `Adapters` facade gates every candidate through the FR-30 denylist
/// before it can become an offer, and core alone types it on ⌘R (FR-29).
public struct RestoreCommand: Equatable {
    public let label: String
    public let command: String

    public init(label: String, command: String) {
        self.label = label
        self.command = command
    }
}

/// FR-34: the typed, compiled-in adapter interface. Conformances are Swift
/// types registered in `Adapters.registry` — code-reviewed, never
/// string-matched, never registerable from outside this module.
public protocol PaneAdapter {
    /// The name journaled in pane_snapshot.adapter ("" = plain shell).
    static var name: String { get }

    /// FR-34 fidelity class of this adapter's restore.
    var fidelityClass: AdapterFidelity { get }

    /// True when restore re-executes captured argv verbatim. The facade then
    /// runs the raw-argv denylist (wrapper unwrap, quote-hidden pipelines)
    /// BEFORE this adapter is asked to compose anything.
    var restoresByReexec: Bool { get }

    /// Classify a foreground process; nil = not this adapter's process.
    func detect(_ context: AdapterDetectContext) -> AdapterState?

    /// Candidate restore offer for a snapshot; nil degrades the pane to
    /// snapshot-only restore. Composition only — the FR-30 denylist is the
    /// facade's job, structurally outside every conformance.
    func restoreCommand(for snapshot: SnapshotRow, cwdUnavailable: Bool) -> RestoreCommand?
}

extension PaneAdapter {
    /// FR-34 `degrade()`: in v0 every adapter degrades the same way — when
    /// `restoreCommand` yields nil the pane restores snapshot-only (ghost
    /// scrollback + cwd + fresh shell). Nothing is ever auto-executed on the
    /// degrade path either.
    public func degrade() -> AdapterFidelity { .snapshotOnly }

    /// FR-34 label/badge: the adapter's human name. Offer labels are richer
    /// and per-snapshot (see `RestoreCommand.label`).
    public var label: String { Self.name }
}

// MARK: - Conformances (one per adapter, compiled-in)

/// FR-35 — the Claude Code adapter (the hero). Detection recognizes both the
/// `claude` binary and its node entrypoint; session-id resolution delegates
/// to the single ~/.claude parsing site on `Adapters`.
public struct ClaudeAdapter: PaneAdapter {
    public static let name = "claude"
    public var fidelityClass: AdapterFidelity { .sessionResume }
    public var restoresByReexec: Bool { false }

    /// Injected for tests; defaults to the real ~/.claude/projects.
    public let projectsDir: URL

    public init(projectsDir: URL = Adapters.defaultClaudeProjectsDir) {
        self.projectsDir = projectsDir
    }

    public func detect(_ context: AdapterDetectContext) -> AdapterState? {
        guard let first = context.argv.first else { return nil }
        let base = (first as NSString).lastPathComponent
        guard base == "claude"
            || (base == "node" && context.argv.contains {
                $0.hasSuffix("/claude") || $0.contains("/.claude/")
            })
        else { return nil }
        var state: AdapterState = [:]
        if let cwd = context.cwd,
           let sessionId = ClaudeSessionLookup.shared.sessionId(forCwd: cwd, projectsDir: projectsDir) {
            state["sessionId"] = sessionId
        }
        return state
    }

    /// v0 of FR-26/27 for claude, incl. FR-25's second half: on a fallback
    /// cwd, `claude --continue` would resume the WRONG directory's most
    /// recent session and is suppressed; `claude --resume <uuid>` (verified
    /// to work from any cwd) stays, with a caveat in the label.
    public func restoreCommand(for snapshot: SnapshotRow, cwdUnavailable: Bool) -> RestoreCommand? {
        if let sessionId = snapshot.adapterState["sessionId"],
           Adapters.isValidClaudeSessionId(sessionId) {
            var label = "claude (\(sessionId.prefix(8))…)"
            if cwdUnavailable { label += " — project directory unavailable" }
            return RestoreCommand(label: label, command: "claude --resume \(sessionId)")
        }
        if cwdUnavailable { return nil }
        return RestoreCommand(label: "claude (most recent session here)",
                              command: "claude --continue")
    }
}

/// The OpenAI Codex CLI adapter — Claude's sibling: a coding agent whose
/// sessions resume losslessly by id. Detection recognizes the `codex` binary
/// and its npm node entrypoint (`node …/bin/codex` / `…/codex.js`, which is
/// what the pty's foreground job looks like for an npm install); session-id
/// resolution delegates to the single ~/.codex parsing site on `Adapters`.
public struct CodexAdapter: PaneAdapter {
    public static let name = "codex"
    public var fidelityClass: AdapterFidelity { .sessionResume }
    public var restoresByReexec: Bool { false }

    /// Injected for tests; defaults to the real ~/.codex/sessions.
    public let sessionsDir: URL

    public init(sessionsDir: URL = Adapters.defaultCodexSessionsDir) {
        self.sessionsDir = sessionsDir
    }

    public func detect(_ context: AdapterDetectContext) -> AdapterState? {
        guard let first = context.argv.first else { return nil }
        let base = (first as NSString).lastPathComponent
        guard base == "codex"
            || (base == "node" && context.argv.dropFirst().contains {
                let name = ($0 as NSString).lastPathComponent
                return name == "codex" || name == "codex.js"
            })
        else { return nil }
        var state: AdapterState = [:]
        if let cwd = context.cwd,
           let sessionId = CodexRolloutIndex.shared.sessionId(forCwd: cwd, sessionsDir: sessionsDir) {
            state["sessionId"] = sessionId
        }
        return state
    }

    /// Codex runs its agent in the CURRENT directory (its session id does not
    /// carry the cwd back the way `claude --resume` does), so on FR-25's
    /// fallback cwd BOTH offers are suppressed: resuming there would point a
    /// coding agent at the wrong tree. `codex resume --last` is cwd-filtered
    /// by Codex itself — "the most recent session here".
    public func restoreCommand(for snapshot: SnapshotRow, cwdUnavailable: Bool) -> RestoreCommand? {
        if cwdUnavailable { return nil }
        if let sessionId = snapshot.adapterState["sessionId"],
           Adapters.isValidCodexSessionId(sessionId) {
            return RestoreCommand(label: "codex (\(sessionId.prefix(8))…)",
                                  command: "codex resume \(sessionId)")
        }
        return RestoreCommand(label: "codex (most recent session here)",
                              command: "codex resume --last")
    }
}

/// FR-61 — the Gemini CLI adapter. Detected so agent status (working /
/// blocked / idle / done) can follow it; it makes NO resume offer yet (the
/// CLI's resume flag is unverified), so a restored Gemini pane degrades to
/// snapshot-only like any unclaimed process. Detection recognizes the
/// `gemini` binary and its npm node entrypoint (`node …/bin/gemini`,
/// `node …/@google/gemini-cli/…`).
public struct GeminiAdapter: PaneAdapter {
    public static let name = "gemini"
    public var fidelityClass: AdapterFidelity { .snapshotOnly }
    public var restoresByReexec: Bool { false }

    public init() {}

    public func detect(_ context: AdapterDetectContext) -> AdapterState? {
        guard let first = context.argv.first else { return nil }
        let base = (first as NSString).lastPathComponent
        guard base == "gemini"
            || (base == "node" && context.argv.dropFirst().contains {
                ($0 as NSString).lastPathComponent == "gemini" || $0.contains("/gemini-cli/")
            })
        else { return nil }
        return [:]
    }

    public func restoreCommand(for snapshot: SnapshotRow, cwdUnavailable: Bool) -> RestoreCommand? { nil }
}

/// FR-37 — SSH adapter: capture exact argv; restore by identical re-exec
/// ("reconnect" — remote session state is honestly not restored). Reconnects
/// are cwd-independent and survive a fallback cwd (FR-25).
public struct SSHAdapter: PaneAdapter {
    public static let name = "ssh"
    public var fidelityClass: AdapterFidelity { .reexec }
    public var restoresByReexec: Bool { true }

    public init() {}

    public func detect(_ context: AdapterDetectContext) -> AdapterState? {
        guard let first = context.argv.first,
              (first as NSString).lastPathComponent == "ssh" else { return nil }
        return [:]
    }

    public func restoreCommand(for snapshot: SnapshotRow, cwdUnavailable: Bool) -> RestoreCommand? {
        Adapters.reexecCandidate(argv: snapshot.argv)
    }
}

/// FR-38 — read-only watcher adapter (tmux-resurrect's battle-tested set).
/// Watcher argv routinely holds relative paths, so a fallback cwd suppresses
/// the offer entirely (FR-25).
public struct WatcherAdapter: PaneAdapter {
    public static let name = "watcher"
    public var fidelityClass: AdapterFidelity { .reexec }
    public var restoresByReexec: Bool { true }

    public init() {}

    public func detect(_ context: AdapterDetectContext) -> AdapterState? {
        guard let first = context.argv.first,
              Adapters.watcherNames.contains((first as NSString).lastPathComponent)
        else { return nil }
        return [:]
    }

    public func restoreCommand(for snapshot: SnapshotRow, cwdUnavailable: Bool) -> RestoreCommand? {
        cwdUnavailable ? nil : Adapters.reexecCandidate(argv: snapshot.argv)
    }
}

/// The 'serial' conformance. Serial panes are created by the serial UI and
/// journal their own state (`SerialAdapter.journalState`) — never classified
/// from argv — and restore via `SerialAdapter.reconnectOffer`, a reconnect
/// ACTION with no command string, handled by the app BEFORE `resumeOffer` is
/// consulted. Both methods therefore return nil by design: the FR-30 command
/// path stays untouched for serial (asserted in tests).
public struct SerialPaneAdapter: PaneAdapter {
    public static let name = SerialAdapter.name
    public var fidelityClass: AdapterFidelity { .reconnect }
    public var restoresByReexec: Bool { false }

    public init() {}

    public func detect(_ context: AdapterDetectContext) -> AdapterState? { nil }

    public func restoreCommand(for snapshot: SnapshotRow, cwdUnavailable: Bool) -> RestoreCommand? { nil }
}

/// The implicit fallback: a pane whose foreground process no adapter claims
/// journals adapter="" and restores snapshot-only. Never detects — `classify`
/// returns nil for non-adapter processes and MemoryEngine writes the empty
/// adapter name, exactly as before this refactor.
public struct PlainShellAdapter: PaneAdapter {
    public static let name = ""
    public var fidelityClass: AdapterFidelity { .snapshotOnly }
    public var restoresByReexec: Bool { false }

    public init() {}

    public func detect(_ context: AdapterDetectContext) -> AdapterState? { nil }

    public func restoreCommand(for snapshot: SnapshotRow, cwdUnavailable: Bool) -> RestoreCommand? { nil }
}

// MARK: - Facade: registry, classification, consent-gated offers, denylist

public enum Adapters {

    public static let watcherNames: Set<String> = ["tail", "less", "more", "man", "htop", "top", "watch"]

    /// Test seam (stage 3): MEMTERM_CLAUDE_DIR points the ONE ~/.claude
    /// parsing site at a fixture tree (<dir>/projects, <dir>/sessions) so
    /// probes exercise the kit's claude.* surface hermetically. Read per
    /// call — a probe leg may set it mid-process — and never set outside
    /// automated runs; the real app resolves ~/.claude as ever.
    public static var claudeDirOverride: URL? {
        guard let dir = ProcessInfo.processInfo.environment["MEMTERM_CLAUDE_DIR"],
              !dir.isEmpty else { return nil }
        return URL(fileURLWithPath: dir, isDirectory: true)
    }

    public static var defaultClaudeProjectsDir: URL {
        if let override = claudeDirOverride {
            return override.appendingPathComponent("projects")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects")
    }

    /// The compiled-in registry (FR-34: the allowlist is code-reviewed, not
    /// string-matched; nothing outside this module can register into it).
    /// Detection order = declaration order: claude before the generic
    /// matchers; serial and plain-shell never detect.
    public static func registry(claudeProjectsDir: URL = defaultClaudeProjectsDir,
                                codexSessionsDir: URL = defaultCodexSessionsDir)
        -> [any PaneAdapter] {
        [ClaudeAdapter(projectsDir: claudeProjectsDir),
         CodexAdapter(sessionsDir: codexSessionsDir),
         GeminiAdapter(),
         SSHAdapter(),
         WatcherAdapter(),
         SerialPaneAdapter(),
         PlainShellAdapter()]
    }

    /// Registry lookup by journaled adapter name.
    public static func adapter(named name: String,
                               claudeProjectsDir: URL = defaultClaudeProjectsDir)
        -> (any PaneAdapter)? {
        registry(claudeProjectsDir: claudeProjectsDir).first { type(of: $0).name == name }
    }

    /// Classifies a foreground process; returns (adapter, adapter_state) or nil.
    public static func classify(argv: [String], cwd: String?,
                                claudeProjectsDir: URL = defaultClaudeProjectsDir,
                                codexSessionsDir: URL = defaultCodexSessionsDir)
        -> (adapter: String, state: [String: String])? {
        guard let first = argv.first, !first.isEmpty else { return nil }
        let context = AdapterDetectContext(argv: argv, cwd: cwd)
        for adapter in registry(claudeProjectsDir: claudeProjectsDir,
                                codexSessionsDir: codexSessionsDir) {
            if let state = adapter.detect(context) {
                return (type(of: adapter).name, state)
            }
        }
        return nil
    }

    /// The "was running" offer for a restored pane (v0 of FR-26/27):
    /// nil when the pane had no adapter, the adapter degrades (snapshot-only),
    /// or the command is denylisted.
    ///
    /// FR-30 precedence lives HERE, outside every adapter, and is not
    /// reachable from any conformance: the raw-argv denylist (wrapper unwrap,
    /// quote-hidden pipelines) runs BEFORE a re-exec adapter composes
    /// anything, and the composed-command denylist gates every candidate
    /// before it becomes an offer.
    ///
    /// `cwdUnavailable` is FR-25's second half: when the pane fell back to an
    /// ancestor/$HOME, cwd-dependent restores are disabled — each adapter's
    /// `restoreCommand` documents its own handling.
    public static func resumeOffer(for snap: SnapshotRow, cwdUnavailable: Bool = false)
        -> (label: String, command: String)? {
        guard let adapter = adapter(named: snap.adapter) else { return nil }
        if adapter.restoresByReexec {
            guard !snap.argv.isEmpty, !isDenylisted(argv: snap.argv) else { return nil }
        }
        guard let offer = adapter.restoreCommand(for: snap, cwdUnavailable: cwdUnavailable)
        else { return nil }
        return isDenylisted(offer.command) ? nil : (offer.label, offer.command)
    }

    /// Whether a snapshot's offer means the same thing from any cwd, judged
    /// conservatively: never for a re-exec adapter (captured argv may hold
    /// relative paths — `ssh -F ./project.conf prod`), otherwise only when the
    /// adapter offers the identical command with its project directory
    /// unavailable (its own FR-25 declaration: `claude --resume <uuid>` yes;
    /// `claude --continue` and codex no). RestoredCarry uses it so a
    /// cwd-dependent offer never migrates to another folder.
    public static func offerIsCwdIndependent(_ snap: SnapshotRow) -> Bool {
        guard let adapter = adapter(named: snap.adapter), !adapter.restoresByReexec,
              let here = resumeOffer(for: snap, cwdUnavailable: false),
              let anywhere = resumeOffer(for: snap, cwdUnavailable: true) else { return false }
        return here.command == anywhere.command
    }

    /// Composes a re-exec candidate from captured argv: basename + each
    /// argument shell-quoted. Shared by the re-exec adapters (ssh, watcher);
    /// callers reach it only through `resumeOffer`, which has already run the
    /// raw-argv denylist.
    public static func reexecCandidate(argv: [String]) -> RestoreCommand? {
        guard let first = argv.first else { return nil }
        let base = (first as NSString).lastPathComponent
        let command = ([base] + argv.dropFirst().map(shellQuote)).joined(separator: " ")
        return RestoreCommand(label: base, command: command)
    }

    // MARK: ~/.claude parsing — the ONE version-fragile site (§8)

    /// Claude's projects-dir slug for a cwd: every non-alphanumeric character
    /// becomes '-'. Always map cwd → dir, never invert (§8).
    public static func claudeProjectSlug(forCwd cwd: String) -> String {
        var encoded = ""
        for scalar in cwd.unicodeScalars {
            encoded.unicodeScalars.append(CharacterSet.alphanumerics.contains(scalar) ? scalar : "-")
        }
        return encoded
    }

    /// Most-recently-modified session jsonl under <projectsDir>/<encoded-cwd>/.
    public static func claudeSessionId(forCwd cwd: String,
                                       projectsDir: URL = defaultClaudeProjectsDir) -> String? {
        let dir = projectsDir.appendingPathComponent(claudeProjectSlug(forCwd: cwd))
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
        let newest = files
            .filter { $0.pathExtension == "jsonl" }
            .max { mtime($0) < mtime($1) }
        return newest.map { $0.deletingPathExtension().lastPathComponent }
    }

    private static func mtime(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate ?? .distantPast
    }

    /// Claude session ids come from jsonl filenames (or persisted adapter
    /// state), so before one is interpolated into a command it must look like
    /// a session id — anything with shell metacharacters, spaces, or slashes
    /// falls back to `claude --continue` instead.
    public static func isValidClaudeSessionId(_ s: String) -> Bool {
        !s.isEmpty && s.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil
            && !s.hasPrefix("-")
    }

    // MARK: ~/.codex parsing — Codex's ONE version-fragile site
    //
    // Codex writes each session to <sessions>/YYYY/MM/DD/rollout-<ts>-<id>.jsonl
    // whose FIRST line is {"type":"session_meta","payload":{"id":…,"cwd":…}}
    // (verified against codex-cli 0.154). Parsed defensively like ~/.claude:
    // a malformed file is skipped, never a crash, never a guess.

    /// MEMTERM_CODEX_DIR/sessions (the probe seam, read per call like
    /// MEMTERM_CLAUDE_DIR and never set outside automated runs), else
    /// $CODEX_HOME/sessions when Codex's own override is set, else
    /// ~/.codex/sessions.
    public static var defaultCodexSessionsDir: URL {
        if let dir = ProcessInfo.processInfo.environment["MEMTERM_CODEX_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir, isDirectory: true)
                .appendingPathComponent("sessions")
        }
        if let home = ProcessInfo.processInfo.environment["CODEX_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: home, isDirectory: true)
                .appendingPathComponent("sessions")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/sessions")
    }

    /// Rollouts examined per lookup, newest first. Capture polls every 2 s,
    /// and a live session is always among the most recently written, so the
    /// cap bounds the per-poll cost on a years-deep sessions tree.
    static let codexRolloutScanLimit = 64

    /// The id of the most recently written Codex session whose recorded cwd
    /// is exactly `cwd`. Uncached; live capture goes through
    /// `CodexRolloutIndex.shared` (same answer, a fraction of the file work).
    public static func codexSessionId(forCwd cwd: String,
                                      sessionsDir: URL = defaultCodexSessionsDir) -> String? {
        for (url, _) in codexRolloutsNewestFirst(in: sessionsDir).prefix(codexRolloutScanLimit) {
            guard let read = codexFirstLine(of: url), let meta = codexSessionMeta(read.line),
                  meta.cwd == cwd else { continue }
            return meta.id
        }
        return nil
    }

    /// Every rollout file under `sessionsDir`, most recently written first,
    /// with the file's identity (a file replaced at the same path has a new
    /// one; an append keeps it). Each file's date is read once (the walk
    /// already fetched it).
    public static func codexRolloutsNewestFirst(in sessionsDir: URL) -> [(url: URL, identity: UInt64?)] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileIdentifierKey]
        guard let walker = FileManager.default.enumerator(
            at: sessionsDir, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]) else { return [] }
        return walker.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "jsonl" && $0.lastPathComponent.hasPrefix("rollout-") }
            .map { url -> (URL, Date, UInt64?) in
                let values = try? url.resourceValues(forKeys: Set(keys))
                return (url, values?.contentModificationDate ?? .distantPast, values?.fileIdentifier)
            }
            .sorted { $0.1 > $1.1 }
            .map { ($0.0, $0.2) }
    }

    /// A rollout's session_meta line: its cwd and a valid session id.
    static func codexSessionMeta(_ line: Data) -> CodexRolloutIndex.Meta? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              object["type"] as? String == "session_meta",
              let payload = object["payload"] as? [String: Any],
              let cwd = payload["cwd"] as? String,
              let id = payload["id"] as? String, isValidCodexSessionId(id)
        else { return nil }
        return CodexRolloutIndex.Meta(cwd: cwd, id: id)
    }

    /// Codex session ids are UUIDs; anything else (shell metacharacters, a
    /// leading dash that would read as a flag) never reaches a command.
    public static func isValidCodexSessionId(_ s: String) -> Bool {
        s.range(of: "^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$",
                options: .regularExpression) != nil
    }

    /// The first line of a file, read in chunks (Codex's session_meta line
    /// carries ~20 KB of base instructions), capped at 1 MB. `complete` is
    /// false when the file ends before a newline (Codex may still be writing
    /// it); a line over the cap comes back empty and complete (never a meta).
    static func codexFirstLine(of url: URL) -> (line: Data, complete: Bool)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var buffer = Data()
        while buffer.count < 1 << 20 {
            guard let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty else {
                return buffer.isEmpty ? nil : (buffer, false)
            }
            if let newline = chunk.firstIndex(of: UInt8(ascii: "\n")) {
                buffer.append(chunk[chunk.startIndex..<newline])
                return (buffer, true)
            }
            buffer.append(chunk)
        }
        return (Data(), true)
    }

    // MARK: ~/.claude scanning — SAME one version-fragile site (§8, FR-35)
    //
    // The ExtensionKit claude.* surface (kit v0): typed project/session
    // scans the app's Host implementation maps into kit types, so extensions
    // never touch raw ~/.claude paths or fork jsonl parsing. Everything here
    // is read-only and version-TOLERANT per the FR-35 discipline: undocumented
    // formats are parsed defensively — a malformed file or line is skipped,
    // never a crash, never a guess — and each session surfaces the Claude
    // Code `version` that wrote it so consumers can gate features per release.

    /// One project directory under ~/.claude/projects. The slug encoding is
    /// lossy (cwd → every non-alphanumeric becomes '-'), so it is never
    /// inverted into a path (§8); per-session cwd carries the honest path.
    public struct ClaudeProjectScan: Equatable {
        public let slug: String
        public let sessionCount: Int
        public let lastActivity: Date?
    }

    public struct ClaudeSessionScan: Equatable {
        public let id: String
        public let projectSlug: String
        /// Session jsonl mtime — when Claude last wrote.
        public let lastActivity: Date
        /// The live-session registry (~/.claude/sessions/<pid>.json — FR-35's
        /// primary capture signal) names this session under a pid that is
        /// still alive.
        public let isLive: Bool
        /// HEURISTIC: live but jsonl-quiet past the idle threshold — a
        /// working Claude writes its jsonl continuously, so a live-but-quiet
        /// session is most likely waiting on the user (prompt/permission).
        public let needsAttention: Bool
        public let lastPrompt: String?
        public let cwd: String?
        public let claudeVersion: String?
    }

    public static var defaultClaudeSessionsDir: URL {
        if let override = claudeDirOverride {
            return override.appendingPathComponent("sessions")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/sessions")
    }

    /// Live-but-quiet-this-long ⇒ needsAttention (see ClaudeSessionScan).
    public static let claudeAttentionIdleThreshold: TimeInterval = 30

    /// All project slugs under the projects dir, most recently active first.
    /// A directory with no session jsonls still lists (sessionCount 0).
    public static func claudeProjectScans(projectsDir: URL = defaultClaudeProjectsDir)
        -> [ClaudeProjectScan] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: projectsDir, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        var scans: [ClaudeProjectScan] = []
        for dir in entries {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            else { continue }
            let jsonls = sessionJsonls(in: dir)
            scans.append(ClaudeProjectScan(
                slug: dir.lastPathComponent,
                sessionCount: jsonls.count,
                lastActivity: jsonls.map { mtime($0) }.max()))
        }
        return scans.sorted {
            ($0.lastActivity ?? .distantPast) > ($1.lastActivity ?? .distantPast)
        }
    }

    /// One project's sessions, most recently active first, with liveness and
    /// needs-attention resolved against the live-session registry.
    public static func claudeSessionScans(projectSlug: String,
                                          projectsDir: URL = defaultClaudeProjectsDir,
                                          sessionsDir: URL = defaultClaudeSessionsDir,
                                          now: Date = Date(),
                                          attentionIdleThreshold: TimeInterval = claudeAttentionIdleThreshold,
                                          tailCache: ClaudeTailCache? = .shared)
        -> [ClaudeSessionScan] {
        claudeSessionScans(projectSlug: projectSlug, projectsDir: projectsDir,
                           live: claudeLiveRegistry(sessionsDir: sessionsDir), now: now,
                           attentionIdleThreshold: attentionIdleThreshold, tailCache: tailCache)
    }

    /// The scan against a registry already read (ClaudeScanBatch shares one
    /// read across every project of a refresh).
    static func claudeSessionScans(projectSlug: String, projectsDir: URL,
                                   live: ClaudeLiveRegistry, now: Date,
                                   attentionIdleThreshold: TimeInterval,
                                   tailCache: ClaudeTailCache?) -> [ClaudeSessionScan] {
        let dir = projectsDir.appendingPathComponent(projectSlug)
        var scans: [ClaudeSessionScan] = []
        let files = sessionJsonls(in: dir)
        tailCache?.retain(in: dir, only: files)
        for file in files {
            let id = file.deletingPathExtension().lastPathComponent
            guard isValidClaudeSessionId(id) else { continue }
            let activity = mtime(file)
            let registry = live[id]
            let isLive = registry != nil
            let tail = tailCache?.tail(of: file, in: dir) { claudeJsonlTailRead($0) }
                ?? claudeJsonlTailScan(file)
            scans.append(ClaudeSessionScan(
                id: id,
                projectSlug: projectSlug,
                lastActivity: activity,
                isLive: isLive,
                needsAttention: isLive
                    && now.timeIntervalSince(activity) > attentionIdleThreshold,
                lastPrompt: tail.lastPrompt,
                cwd: registry?.cwd ?? tail.cwd,
                claudeVersion: registry?.version ?? tail.version))
        }
        return scans.sorted { $0.lastActivity > $1.lastActivity }
    }

    typealias ClaudeLiveRegistry = [String: (cwd: String?, version: String?)]

    /// The live-session registry: ~/.claude/sessions/<pid>.json records
    /// ({pid, sessionId, cwd, version, …}) whose pid still names a running
    /// process (kill(pid, 0): success or EPERM = alive). Undocumented format —
    /// any record missing the fields we need is skipped.
    static func claudeLiveRegistry(sessionsDir: URL) -> ClaudeLiveRegistry {
        let limit = 1_048_576
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: sessionsDir, includingPropertiesForKeys: nil) else { return [:] }
        var registry: ClaudeLiveRegistry = [:]
        for file in entries where file.pathExtension == "json" {
            // Codex review 2026-12-27 §3: the size limit is checked before
            // reading (Data(contentsOf:) loaded the whole file first), the
            // read itself is bounded in case the file grew since, and only
            // regular files are opened. A pid that does not fit pid_t is a
            // bad row, not a trap (pid_t(pid) crashed the app on 2147483648).
            let target = file.resolvingSymlinksInPath()
            guard let values = try? target.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, (values.fileSize ?? limit) < limit,
                  let handle = try? FileHandle(forReadingFrom: target) else { continue }
            let data = try? handle.read(upToCount: limit)
            try? handle.close()
            guard let data, data.count < limit,
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let record = object as? [String: Any],
                  let sessionId = record["sessionId"] as? String,
                  isValidClaudeSessionId(sessionId),
                  let rawPid = record["pid"] as? Int, rawPid > 0,
                  let pid = pid_t(exactly: rawPid)
            else { continue }
            let alive = kill(pid, 0) == 0 || errno == EPERM
            guard alive else { continue }
            registry[sessionId] = (cwd: record["cwd"] as? String,
                                   version: record["version"] as? String)
        }
        return registry
    }

    /// Session jsonl files (files only, .jsonl extension) in one project dir.
    private static func sessionJsonls(in dir: URL) -> [URL] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])
        else { return [] }
        return files.filter {
            $0.pathExtension == "jsonl"
                && (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        }
    }

    /// Reads the TAIL of a session jsonl (bounded — jsonls grow to many MB)
    /// and scans lines newest-first for the user's last prompt, the session's
    /// cwd, and the writing Claude Code version. Every line is parsed
    /// defensively: malformed JSON or unknown shapes are skipped.
    static func claudeJsonlTailScan(_ file: URL, maxTailBytes: Int = 262_144)
        -> (lastPrompt: String?, cwd: String?, version: String?) {
        claudeJsonlTailRead(file, maxTailBytes: maxTailBytes) ?? (nil, nil, nil)
    }

    /// The tail scan, or nil when the file could not be read (Codex review:
    /// a failed read is not a transcript with no metadata, and is never
    /// cached as one).
    static func claudeJsonlTailRead(_ file: URL, maxTailBytes: Int = 262_144)
        -> (lastPrompt: String?, cwd: String?, version: String?)? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let offset = size > UInt64(maxTailBytes) ? size - UInt64(maxTailBytes) : 0
        // One byte before the tail too: whether it is a newline says if the
        // tail's first record is whole (Codex review: the cut may also land
        // inside a multi-byte character, so records are split on newline
        // bytes and decoded one by one, never the tail as a whole).
        let start = offset > 0 ? offset - 1 : 0
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.readToEnd() else {
            return nil
        }
        let newline = UInt8(ascii: "\n")
        var records = data.split(separator: newline, omittingEmptySubsequences: false)
        if offset > 0, !records.isEmpty {
            // The first piece is the byte before the tail plus whatever of a
            // cut record follows it: empty when the tail starts on a boundary.
            records.removeFirst()
        }
        var lastPrompt: String?
        var cwd: String?
        var version: String?
        for lineData in records.reversed() where !lineData.isEmpty {
            if lastPrompt != nil, cwd != nil, version != nil { break }
            guard let object = try? JSONSerialization.jsonObject(with: Data(lineData)),
                  let record = object as? [String: Any] else { continue }
            if lastPrompt == nil, record["type"] as? String == "last-prompt",
               let prompt = record["lastPrompt"] as? String, !prompt.isEmpty {
                lastPrompt = prompt
            }
            if cwd == nil, let recordCwd = record["cwd"] as? String, !recordCwd.isEmpty {
                cwd = recordCwd
            }
            if version == nil, let v = record["version"] as? String, !v.isEmpty {
                version = v
            }
        }
        return (lastPrompt, cwd, version)
    }

    // MARK: FR-30 denylist — checked before any offer, outside the adapters

    /// Wrapper commands that execute their arguments — their argv elements are
    /// commands in their own right and get the full denylist check.
    public static let wrapperNames: Set<String> = ["watch", "env", "nohup", "timeout", "xargs", "caffeinate"]

    // MARK: Remote attribution (FR-68/70 Hosts) — same single parsing site
    //
    // A host helper `sample` supplies bounded facts about the foreground job
    // of one bound remote shell. Recognizing the agent and naming its exact
    // session happens here, with the same rules as local capture, and only
    // from proof: an open Codex rollout file, or Claude Code's own per-pid
    // session registry (or a transcript it holds open). Never the newest file
    // in a directory, never `--last`/`--continue` on a remote guess.

    static func isCodexProcess(_ m: HostSampleMember) -> Bool {
        m.comm == "codex" || m.exe == "codex" || m.entry == "codex"
    }

    static func isClaudeProcess(_ m: HostSampleMember) -> Bool {
        m.comm == "claude" || m.exe == "claude" || m.entry == "claude"
    }

    /// The session UUID in `<root>/sessions/YYYY/MM/DD/rollout-<ts>-<uuid>.jsonl`.
    static func codexSessionId(fromRolloutPath path: String, codexHome: String) -> String? {
        let prefix = codexHome.hasSuffix("/") ? codexHome + "sessions/" : codexHome + "/sessions/"
        guard path.hasPrefix(prefix) else { return nil }
        let rel = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard rel.count == 4, rel[0].count == 4, rel[1].count == 2, rel[2].count == 2,
              rel[0...2].allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return nil }
        let name = String(rel[3])
        guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl"), name.count > 8 + 36 + 6 else { return nil }
        let id = String(name.dropLast(6).suffix(36))
        guard name.dropLast(6).dropLast(36).hasSuffix("-"), isValidCodexSessionId(id) else { return nil }
        return id.lowercased()
    }

    /// The session id from Claude Code's per-pid registry, as parsed on the
    /// host by a real JSON parser: accepted only for this pid.
    static func claudeRegistrySession(of m: HostSampleMember) -> String? {
        guard let id = m.registrySession, isValidCodexSessionId(id), m.registryPid == m.pid else { return nil }
        return id.lowercased()
    }

    /// Whether the registry file was written during this process's lifetime.
    /// Both stamps are whole seconds: a write in a LATER second proves it;
    /// the same second can't rule out an earlier process with this pid, so
    /// it needs independent corroboration (`.ambiguous`).
    enum RegistryLifetime { case proven, ambiguous, stale }

    static func registryLifetime(_ m: HostSampleMember) -> RegistryLifetime {
        guard let written = m.registryMtime, let started = m.startEpoch,
              (0...HostSample.maxEpoch).contains(written), (0...HostSample.maxEpoch).contains(started) else { return .stale }
        if written > started { return .proven }
        return written == started ? .ambiguous : .stale
    }

    /// `<config>/projects/<slug(cwd)>/<uuid>.jsonl`, for this cwd only.
    static func claudeSessionId(fromTranscriptPath path: String, configDir: String, cwd: String) -> String? {
        let dir = configDir + "/projects/" + claudeProjectSlug(forCwd: cwd) + "/"
        guard path.hasPrefix(dir) else { return nil }
        let name = String(path.dropFirst(dir.count))
        guard name.hasSuffix(".jsonl"), !name.contains("/") else { return nil }
        let id = String(name.dropLast(6))
        return isValidCodexSessionId(id) ? id.lowercased() : nil
    }

    /// One remote pane from one sample. `home` is the remote account's home
    /// (from the helper's hello). Ambiguity (two different sessions, two
    /// agents) names no session.
    public static func attributeRemote(_ sample: HostSample, home: String) -> RemoteAttribution {
        guard !sample.members.isEmpty else {
            return RemoteAttribution(cwd: sample.shellCwd, programName: nil, agent: nil, evidence: .shellCwd)
        }
        var claims: [(member: HostSampleMember, agent: HostAgentRef, evidence: HostEvidence)] = []
        var agentMembers: [HostSampleMember] = []
        var conflicted = false
        for m in sample.members {
            if isCodexProcess(m) {
                agentMembers.append(m)
                guard !m.filesIncomplete else { conflicted = true; continue }
                let root = m.codexHome ?? home + "/.codex"
                let ids = Set(m.files.compactMap { codexSessionId(fromRolloutPath: $0, codexHome: root) })
                if ids.count == 1, let id = ids.first {
                    claims.append((m, HostAgentRef(kind: .codex, sessionId: id), .openSessionFile))
                } else if ids.count > 1 {
                    conflicted = true
                }
            } else if isClaudeProcess(m) {
                agentMembers.append(m)
                guard !m.filesIncomplete else { conflicted = true; continue }
                let config = m.claudeConfigDir ?? home + "/.claude"
                let cwd = m.cwd ?? sample.shellCwd
                let open = Set(cwd.map { c in m.files.compactMap { claudeSessionId(fromTranscriptPath: $0, configDir: config, cwd: c) } } ?? [])
                let parsed = claudeRegistrySession(of: m)
                let lifetime = registryLifetime(m)
                if let id = parsed, !open.isEmpty, open != [id] {
                    conflicted = true   // live evidence disagrees with the registry
                } else if let id = parsed, lifetime == .proven {
                    claims.append((m, HostAgentRef(kind: .claude, sessionId: id), .sessionRegistry))
                } else if open.count == 1, let id = open.first {
                    // A same-second (ambiguous) or stale registry adds nothing;
                    // the open transcript is the proof.
                    claims.append((m, HostAgentRef(kind: .claude, sessionId: id), .openSessionFile))
                } else if open.count > 1 {
                    conflicted = true
                }
            }
        }
        let distinct = Set(claims.map { "\($0.agent.kind.rawValue):\($0.agent.sessionId)" })
        if !sample.incomplete, !conflicted, distinct.count == 1, let claim = claims.first,
           Set(agentMembers.map(\.pid)).count == claims.count {
            return RemoteAttribution(cwd: claim.member.cwd ?? sample.shellCwd,
                                     programName: String(claim.agent.kind.rawValue),
                                     agent: claim.agent, evidence: claim.evidence)
        }
        let primary = agentMembers.first
            ?? sample.members.first { $0.pid == sample.foregroundGroup } ?? sample.members[0]
        let name = String(primary.comm.prefix(64))
        return RemoteAttribution(cwd: primary.cwd ?? sample.shellCwd,
                                 programName: name.isEmpty ? nil : name, agent: nil,
                                 evidence: primary.cwd != nil ? .shellCwd : .unverified)
    }

    /// FR-30 over raw captured argv, checked BEFORE shell-quoting composes the
    /// command line: quoting used to hide `curl … | sh` inside a single
    /// argument, and wrappers like `watch 'rm -rf x'` re-run their argument.
    public static func isDenylisted(argv: [String]) -> Bool {
        guard let first = argv.first, !first.isEmpty else { return true }
        let base = (first as NSString).lastPathComponent
        for arg in argv.dropFirst() {
            if arg.contains("\n") || arg.contains("\r") { return true }
            // A pipeline hidden inside one argument (defeats post-quoting split).
            if arg.contains("|"), isDenylisted(arg) { return true }
        }
        if wrapperNames.contains(base) {
            for arg in argv.dropFirst() where !arg.hasPrefix("-") {
                if isDenylisted(arg) { return true }
            }
        }
        return false
    }

    /// FR-30 hard denylist — checked before any offer, no override exists.
    public static func isDenylisted(_ command: String) -> Bool {
        // Multiline unknowns are denylisted outright (FR-30); a newline would
        // also defeat the ⌘R types-without-newline guarantee (FR-29).
        if command.contains("\n") || command.contains("\r") {
            return true
        }
        // `curl … | sh` patterns (FR-30): a downloader piped into any shell.
        let segments = command.split(separator: "|").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        if segments.count > 1 {
            let downloaders: Set<String> = ["curl", "wget", "fetch"]
            let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish"]
            let bases = segments.map { seg -> String in
                let first = seg.split(separator: " ").first.map(String.init) ?? ""
                return (first as NSString).lastPathComponent
            }
            if let dl = bases.firstIndex(where: { downloaders.contains($0) }),
               bases[(dl + 1)...].contains(where: { shells.contains($0) }) {
                return true
            }
        }
        let tokens = command.split(separator: " ").map(String.init)
        guard let first = tokens.first else { return true }
        let base = (first as NSString).lastPathComponent
        if ["sudo", "rm", "dd", "kill", "shutdown"].contains(base) || base.hasPrefix("mkfs") {
            return true
        }
        if base == "git", tokens.contains("push"),
           tokens.contains(where: { $0 == "--force" || $0 == "-f" }) {
            return true
        }
        return false
    }

    public static func shellQuote(_ s: String) -> String {
        if !s.isEmpty, s.range(of: "^[A-Za-z0-9_@%+=:,./-]+$", options: .regularExpression) != nil {
            return s
        }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Codex review 2026-12-27 §4: ClaudeAdapter listed the Claude project
/// directory for every claude pane on every 2 s tick. Lookups of one cwd
/// share a listing for `window`, shorter than the tick: several panes in one
/// folder cost one listing per tick, and every tick still reads afresh. The
/// answer is exactly `Adapters.claudeSessionId`'s (still the one parsing site).
public final class ClaudeSessionLookup: @unchecked Sendable {
    public static let shared = ClaudeSessionLookup()
    public static let window: TimeInterval = 1.0

    private let clock: () -> TimeInterval
    private let lock = NSLock()
    private var entries: [String: (at: TimeInterval, sessionId: String?)] = [:]
    private var listingCount = 0

    public init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
    }

    public func sessionId(forCwd cwd: String, projectsDir: URL) -> String? {
        let key = projectsDir.path + "\u{1f}" + cwd
        let now = clock()
        lock.lock()
        if let hit = entries[key], now - hit.at < Self.window {
            lock.unlock()
            return hit.sessionId
        }
        lock.unlock()
        let sessionId = Adapters.claudeSessionId(forCwd: cwd, projectsDir: projectsDir)
        lock.lock()
        defer { lock.unlock() }
        listingCount += 1
        entries = entries.filter { now - $0.value.at < Self.window }
        entries[key] = (now, sessionId)
        return sessionId
    }

    /// Directory listings done (tests).
    public var listings: Int { lock.lock(); defer { lock.unlock() }; return listingCount }
}
