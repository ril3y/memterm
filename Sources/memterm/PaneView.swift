import AppKit
import MemtermCore
import MemtermRemoteKit
import SwiftTerm

// One terminal pane: a LocalProcessTerminalView plus the Stage-1 UX behaviors
// (copy-on-select, middle-click paste, focus dimming) and per-pane state the
// window controller reads for titles and split inheritance.

class PaneView: LocalProcessTerminalView {
    /// In the drop-down, the first click into a pane lands even while memterm
    /// is not the active app (founder bug 2026-11-23). Normal windows keep
    /// the standard macOS behavior: the first click activates.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        (window as? HostWindow)?.presentsAsPanel == true || super.acceptsFirstMouse(for: event)
    }

    /// Ends this pane's shell when the pane or its tab closes (every close
    /// and park path). Codex review 2026-12-27: SwiftTerm's terminate() alone
    /// sends SIGTERM, which an interactive zsh ignores, and stops watching for
    /// the exit, so the shell kept running with the pty master open behind a
    /// pending read, and a shell that did exit was never reaped.
    /// terminate() still closes SwiftTerm's I/O and cancels its exit watcher
    /// (so the reaper is the pid's only owner); ChildReaper then hangs up the
    /// shell, kills it only if that same child ignores the hangup, and reaps
    /// it. A shell that already exited and was reaped is left alone.
    /// Codex review 2026-12-27 (blocking): SwiftTerm's `running` does not say
    /// who reaps the shell. End-of-file clears it while the exit handler (the
    /// only waitpid) is still pending, and the exit handler calls us before it
    /// clears it. Both run on the main queue, as every close does, so memterm
    /// tracks it itself: `shellReaped` once SwiftTerm has waited on the pid,
    /// `shellHandedOff` once a close gave it to the reaper. Exactly one owner.
    private var shellReaped = false
    private var shellHandedOff = false

    override func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        // SwiftTerm calls this right after its waitpid: the pid is not ours now.
        shellReaped = true
        super.processTerminated(source, exitCode: exitCode)
    }

    func endShell() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !shellReaped, !shellHandedOff, let process else { return }
        let pid = process.shellPid
        guard pid > 1 else { return }  // never started
        // Not reaped yet, so still our child (alive or a zombie) even after
        // end-of-file: terminate() may signal it, and it cancels SwiftTerm's
        // exit monitor, so the reaper is the only waiter from here on.
        shellHandedOff = true
        Self.probeShellHandoffs += 1
        terminate()
        ChildReaper.shared.adopt(pid)
    }
    /// How many shells were handed to the reaper (the UI probe checks a shell
    /// that exited by itself is never handed off or signalled).
    nonisolated(unsafe) static var probeShellHandoffs = 0

    var copyOnSelect = true
    var paneTitle = ""
    /// Local filesystem path from OSC 7, when the shell reports one.
    var currentLocalDirectory: String?

    // -- Memory engine state --
    /// Stable identity across relaunches; keys the panes table and scrollback file.
    var paneId = UUID().uuidString
    /// When this pane object came to life (schema v6 sessions.opened_at):
    /// honest for the live session; a restored pane's clock restarts — the
    /// archive records the life that actually ran, not its ancestry.
    let openedAtEpoch = Int(Date().timeIntervalSince1970)
    /// Best-known cwd: kernel truth when the poller has one, else OSC 7,
    /// seeded at spawn so a pre-poll topology save never writes NULL.
    var lastKnownCwd: String?
    var cwdSource = "spawn"
    /// FR-25/FR-27: the restored snapshot and unavailable saved cwd this pane
    /// keeps journaling until the user replaces them (see RestoredCarry).
    var restoredCarry = RestoredCarry()
    /// The cwd written to the journal: the saved folder while the shell still
    /// sits in the FR-25 fallback, else `lastKnownCwd`.
    var journalCwd: String? { restoredCarry.journalCwd(observed: lastKnownCwd) }
    /// The captured command ⌘R types into the pty (never executed — FR-29).
    var pendingResumeCommand: String? {
        get { restoreSlot.offer }
        set { restoreSlot.offer = newValue }  // any assignment ends a Restore All hand-off
    }
    /// The offer and Restore All's hand-off for it (MemtermCore.RestoreOfferSlot).
    var restoreSlot = RestoreOfferSlot()
    /// Stage 3 (claude-browser badges): the session id of the claude this
    /// pane's foreground process classified as, kept current by
    /// MemoryEngine.pollPane (nil whenever the fg process is not claude).
    /// Read by ExtensionHostRuntime.claudeTabSessions().
    var lastClaudeSessionId: String?
    /// FR-61: the coding agent this pane's foreground process classified as
    /// (claude / codex / gemini), kept current by MemoryEngine.pollPane; nil
    /// when the foreground is anything else. AgentStatusController evaluates
    /// only panes where this is set.
    var agentKind: AgentKind?
    /// FR-59 guard rail: how many "── restored ──" dividers were ever fed into
    /// this pane. The resurrect path increments it; a workspace switch must
    /// not (switching is hide/show, never restore) — the smoke gate asserts
    /// this stays 0 across a switch round-trip.
    var restoredDividerCount = 0
    /// Shell executable this pane spawned; restored panes respawn the same one.
    var shellPath: String?
    /// Set on a Hosts pane: the host's shared SSH connection (2026-12-07).
    var hostConnection: HostConnection?
    /// Spec 2026-12-14: the host this pane's agent runs on, for the Agents
    /// list (a Hosts tab's label, an ssh tab's destination); nil on this Mac.
    /// Set by the 2 s poll.
    var agentHost: String?
    /// The agent this Hosts pane runs on its host, as journaled.
    var hostAgentMemory: HostAgentMemory?
    /// A restored Hosts pane's resume command, armed for ⌘R once connected.
    var hostResumeOffer: String?
    /// The resume command it armed, while ⌘R hasn't typed it.
    var hostArmedOffer: String?
    /// The host this pane belongs to, kept even when its connection couldn't
    /// be set up this launch, so a save never drops the pane's mapping.
    var hostSlotEnrollmentId: String?
    /// Its wrapper's private wake folder (Connect asks it to connect here).
    var hostWakeDirectory: String?

    /// Waiting at memterm's own connect/reconnect prompt.
    var hostWaitingAttempt: String? {
        hostWakeDirectory.flatMap { HostConnection.waitingAttempt(directory: $0) }
    }

    // MARK: Reopen as a Hosts tab

    /// The plain `ssh host` running in this pane right now (and which ssh
    /// process it is), while it qualifies for the offer.
    private(set) var hostsOffer: (endpoint: HostEndpoint, identity: String)?
    var dismissedHostsOffer: String?
    private var hostsOfferChip: HostsOfferChip?

    private var hostsOfferChipIdentity: String?
    /// A Reopen's temporary tab, while it exists: a second click does nothing.
    weak var hostsReopenLogin: TerminalWindowController?
    private var replaceOriginalChip: HostsOfferChip?
    private var replaceOriginalAction: (label: String, action: () -> Void)?

    /// On a Reopen's temporary pane: the person confirms the new session
    /// works, and it replaces the original pane.
    func showReplaceOriginal(label: String, action: @escaping () -> Void) {
        hideReplaceOriginal()
        replaceOriginalAction = (label, action)
        let chip = HostsOfferChip(title: "Replace the original pane", symbol: "arrow.left.arrow.right",
                                  tooltip: "Once you're logged in to \(label): this session takes the original pane's place, "
                                      + "and the original moves to an \"Original SSH\" tab.")
        chip.translatesAutoresizingMaskIntoConstraints = false
        chip.onOpen = action
        chip.onDismiss = { [weak self] in self?.hideReplaceOriginal() }
        addSubview(chip)
        NSLayoutConstraint.activate([
            chip.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            chip.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
        ])
        replaceOriginalChip = chip
    }

    func hideReplaceOriginal() {
        replaceOriginalChip?.removeFromSuperview()
        replaceOriginalChip = nil
    }

    /// Brings back a dismissed Replace button (Reopen clicked again).
    func restoreReplaceOriginal() {
        guard replaceOriginalChip == nil, let saved = replaceOriginalAction else { return }
        showReplaceOriginal(label: saved.label, action: saved.action)
    }

    /// Read now, not from the last poll: the pane's true foreground job (never
    /// a background child) is a plain interactive `ssh` (Codex review 2).
    func liveHostsOfferCandidate() -> (endpoint: HostEndpoint, identity: String)? {
        guard hostConnection == nil, let process, process.running,
              let pgid = ProcessInspector.foregroundPgid(masterFd: process.childfd), pgid != process.shellPid,
              let start = ProcessInspector.startTime(of: pgid), let argv = ProcessInspector.argv(of: pgid)
        else { return nil }
        return hostsOfferCandidate(foregroundPid: pgid, start: start, argv: argv)
    }

    /// The offer for a foreground job the caller already sampled (argv read
    /// between two start-time reads). Codex review 2026-12-27 §4: the 2 s
    /// poll used to inspect the foreground job a second time for this, even
    /// for local non-ssh jobs; it now passes its own sample, and argv decides
    /// first, so only a plain `ssh host` costs the kernel executable check
    /// (and the start-time recheck that pins it to the same process).
    func hostsOfferCandidate(foregroundPid pid: pid_t, start: Int64,
                             argv: [String]) -> (endpoint: HostEndpoint, identity: String)? {
        guard hostConnection == nil,
              let endpoint = HostsOfferSample.endpoint(argv: argv, confirm: {
                  ProcessInspector.executablePath(of: pid).map(Self.isSupportedSSH) == true
                      && ProcessInspector.startTime(of: pid) == start
              }),
              (NSApp.delegate as? MemtermAppDelegate)?.hostsEnrollmentMatches(endpoint).count ?? 0 <= 1
        else { return nil }
        return (endpoint, "\(pid):\(start)")
    }

    /// The system OpenSSH, or Homebrew's (by its real path, not argv[0]).
    static func isSupportedSSH(_ path: String) -> Bool {
        path == "/usr/bin/ssh"
            || ((path.hasPrefix("/opt/homebrew/") || path.hasPrefix("/usr/local/")) && path.hasSuffix("/bin/ssh"))
    }

    /// Called by the 2 s poll. The chip shows for a qualifying ssh process
    /// until it exits or is dismissed (dismissal lasts for that process).
    func setHostsOffer(_ offer: (endpoint: HostEndpoint, identity: String)?) {
        let offer = hostConnection == nil ? offer : nil
        hostsOffer = offer
        // A chip from another ssh process (A then B between polls) goes.
        if hostsOfferChipIdentity != offer?.identity {
            hostsOfferChip?.removeFromSuperview()
            hostsOfferChip = nil
            hostsOfferChipIdentity = nil
        }
        guard let offer, offer.identity != dismissedHostsOffer else {
            hostsOfferChip?.removeFromSuperview()
            hostsOfferChip = nil
            hostsOfferChipIdentity = nil
            return
        }
        guard hostsOfferChip == nil else { return }
        let account = offer.endpoint.alias ?? (offer.endpoint.user.isEmpty ? offer.endpoint.hostname
                                               : "\(offer.endpoint.user)@\(offer.endpoint.hostname)")
        let chip = HostsOfferChip(account: account)
        chip.translatesAutoresizingMaskIntoConstraints = false
        chip.onDismiss = { [weak self] in
            self?.dismissedHostsOffer = offer.identity
            self?.setHostsOffer(self?.hostsOffer)
        }
        chip.onOpen = { [weak self] in
            guard let self, let app = NSApp.delegate as? MemtermAppDelegate else { return }
            // Re-read at the click: the same ssh process, the same destination.
            guard let live = self.liveHostsOfferCandidate(), live.identity == offer.identity,
                  live.endpoint == offer.endpoint else {
                self.setHostsOffer(self.liveHostsOfferCandidate())
                NSSound.beep()
                return
            }
            // The chip stays while the reopen is pending: clicking it again
            // returns to the pending tab. A completed Replace silences it.
            app.reopenAsHostsTab(live.endpoint, from: self, sourceIdentity: live.identity)
        }
        addSubview(chip)
        NSLayoutConstraint.activate([
            chip.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            chip.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
        ])
        hostsOfferChip = chip
        hostsOfferChipIdentity = offer.identity
    }
    /// Set by the host controller: pty output arrived (tab activity
    /// indicator). Fired from dataReceived on the main thread; the controller
    /// coalesces, so this stays cheap per chunk.
    var onOutputActivity: (() -> Void)?
    /// Set by the host controller: BEL arrived. Fired after super applied the
    /// configured bellStyle (sound/visual/none — SwiftTerm handles those); the
    /// controller adds the app-level responses (tab dot, dock attention).
    var onBell: (() -> Void)?
    /// `bell_sound`: a named macOS sound replacing the default system beep.
    /// nil keeps SwiftTerm's delegate default (NSSound.beep()).
    var bellSoundName: String?

    // -- SCROLL UX: selection survives scroll --
    /// The user's `allow_mouse_reporting` config intent. SwiftTerm's own
    /// `allowMouseReporting` flag DOUBLES as "clear the native selection on
    /// every output chunk" (AppleTerminalView.feedPrepare — internal, not
    /// overridable — and MacTerminalView.linefeed both call selectNone
    /// whenever it is true, verified in SwiftTerm 1.20.0). That was the
    /// founder bug "selecting text loses selection when output scrolls":
    /// with the flag at its default, ANY streaming output killed the
    /// selection, even with no app tracking the mouse. The view-level flag
    /// is therefore DERIVED, never set directly:
    ///     allowMouseReporting = configured && terminal.mouseMode != .off
    /// Every SwiftTerm mouse-forwarding site tests
    /// `allowMouseReporting && mouseMode.sendXxx()`, so routing to vim/htop
    /// is unchanged the moment they enable tracking. `mouseMode` only
    /// mutates while bytes are parsed, and every byte path into a pane is
    /// ours (dataReceived below; SerialPaneView.ingest), so syncing on both
    /// sides of each feed holds the invariant everywhere. The Terminal layer
    /// already anchors selections to buffer content
    /// (SelectionScrollAnchoringTests); this makes that anchoring reach the
    /// screen.
    var mouseReportingConfigured = true {
        didSet { syncAllowMouseReporting() }
    }

    func syncAllowMouseReporting() {
        let effective = MouseReportingPolicy.effectiveAllowMouseReporting(
            configured: mouseReportingConfigured,
            mouseModeActive: getTerminal().mouseMode != .off)
        if allowMouseReporting != effective { allowMouseReporting = effective }
    }

    // -- SCROLL UX: overlay scrollbar --
    /// The auto-hiding per-pane scroll band (OverlayScrollerView.swift).
    /// Installed lazily on first superview attach; serial panes inherit it.
    private(set) var scrollerOverlay: OverlayScrollerView?
    /// Space reserved at the pane's bottom edge (the serial footer bar) that
    /// the scroll band must not cover.
    var scrollerBottomInset: CGFloat = 0 {
        didSet { scrollerOverlay?.bottomInset = scrollerBottomInset }
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        installScrollUXIfNeeded()
    }

    private func installScrollUXIfNeeded() {
        guard scrollerOverlay == nil, superview != nil else { return }
        // Retire SwiftTerm's built-in NSScroller: as a STANDALONE overlay
        // scroller it never flashes on scroll activity, and its .knobSlot
        // (click-to-page) case is unimplemented upstream — while it still
        // reserves a right-edge gutter (reservedScrollerWidth goes to 0 once
        // it is hidden; verified in MacTerminalView.swift). The overlay band
        // replaces it without costing columns.
        // Hidden first (reservedScrollerWidth keys off isHidden), then OUT of
        // the tree: a dead hidden view whose constraints anchor to the pane
        // is pointless layout-engine load. (Note: removing it does NOT cure
        // the quiet-probe stale-frame quirk — see
        // ProbeLegs.probeRepairPaneFrame — window-level autolayout manages
        // pane frames regardless; this removal is cleanup, not the fix.)
        for sub in subviews where sub is NSScroller {
            sub.isHidden = true
            sub.removeFromSuperview()
        }
        let overlay = OverlayScrollerView()
        overlay.pane = self
        overlay.bottomInset = scrollerBottomInset
        addSubview(overlay)
        overlay.updateFrameToBand()
        scrollerOverlay = overlay
        // Recompute cols against the reclaimed gutter width — DEFERRED:
        // viewDidMoveToSuperview fires inside addSubview, possibly inside a
        // layout pass, and a reentrant setFrameSize there corrupts the
        // layout engine's frame bookkeeping for reparented panes.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.setFrameSize(self.frame.size)
        }
    }

    /// TerminalViewDelegate scroll tick (LocalProcessTerminalView routes it
    /// here; open — verified). Fires for BOTH user scrolls (wheel/keyboard →
    /// scrollTo) and output-driven scrolling, per scrolled line during
    /// floods — noteScrollActivity is O(1)-cheap by contract.
    override func scrolled(source: TerminalView, position: Double) {
        super.scrolled(source: source, position: position)
        scrollerOverlay?.noteScrollActivity()
    }

    // -- Search state (FR-4, plumbing in FindBar.swift) --
    /// This pane's ⌘F find bar, created lazily on first use.
    var findBar: PaneFindBar?
    /// Set while search moves the selection to highlight a match, so
    /// copy-on-select doesn't clobber the clipboard on every jump.
    var searchIsDrivingSelection = false

    /// Whole buffer (scrollback + visible grid) as plain text, wrapped rows
    /// re-joined, trailing blank grid rows trimmed, capped to maxLines
    /// (assembly logic lives in MemtermCore.ScrollbackText).
    ///
    /// ENGINE SEAM: this method is the single SwiftTerm-facing capture surface
    /// for persistence (see the seam-status note in TerminalEngine.swift).
    /// Never let MemoryEngine/StateStore reach into SwiftTerm buffer types
    /// anywhere else.
    func scrollbackText(maxLines: Int) -> String {
        let terminal = getTerminal()
        var rows: [ScrollbackText.Row] = []
        var row = terminal.buffer.totalLinesTrimmed
        while let line = terminal.getScrollInvariantLine(row: row) {
            // skipNullCellsFollowingWide: a wide glyph's padding cell is code 0
            // too — dropped here so ScrollbackText's never-written-cell →
            // space normalization (founder bug 2026-09-09) can't add a
            // phantom space after every CJK/emoji glyph.
            rows.append(ScrollbackText.Row(
                text: line.translateToString(trimRight: true,
                                             skipNullCellsFollowingWide: true),
                isWrapped: line.isWrapped))
            row += 1
        }
        return ScrollbackText.assemble(rows: rows, maxLines: maxLines)
    }
    override func selectionChanged(source: Terminal) {
        super.selectionChanged(source: source)
        if copyOnSelect, !searchIsDrivingSelection, let text = getSelection(), !text.isEmpty {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
        }
    }

    /// FR-58: right-click context menu. SwiftTerm's MacTerminalView overrides
    /// neither rightMouseDown nor menu(for:) (verified by grep — right-clicks
    /// never reach the pty, even under mouse reporting), so this override
    /// replaces nothing. The host window controller builds the menu because it
    /// owns splits, workspaces, and memory actions.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let host = window?.delegate as? WindowHostController,
              let controller = host.tab(containing: self) else {
            return super.menu(for: event)
        }
        return controller.contextMenu(for: self,
                                      link: detectedLink(atWindowPoint: event.locationInWindow))
    }

    // MARK: - Path / URL under a right-click (founder ask 2026-10-29)

    /// The file path or URL under a window point, or nil. The cell math,
    /// wrapped-row joining and token rules are TerminalLinkDetect's
    /// (L1-tested); this only reads SwiftTerm's grid into it.
    func detectedLink(atWindowPoint windowPoint: NSPoint) -> DetectedLink? {
        let point = convert(windowPoint, from: nil)
        let terminal = getTerminal()
        let size = cellSize()
        let hit = TerminalLinkDetect.cell(atX: Double(point.x), y: Double(point.y),
                                          viewHeight: Double(frame.height),
                                          cellWidth: Double(size.width),
                                          cellHeight: Double(size.height),
                                          cols: terminal.cols, rows: terminal.rows)
        var rows: [[TerminalCellText]] = []
        var wrapped: [Bool] = []
        for row in 0..<terminal.rows {
            guard let line = terminal.getLine(row: row) else {
                rows.append([])
                wrapped.append(false)
                continue
            }
            rows.append((0..<min(terminal.cols, line.count)).map { col in
                let cell = line[col]
                return TerminalCellText(character: terminal.getCharacter(for: cell),
                                        width: Int(cell.width))
            })
            wrapped.append(line.isWrapped)
        }
        let logical = TerminalLinkDetect.logicalLine(rows: rows, wrapped: wrapped,
                                                     clickRow: hit.row, clickCol: hit.col)
        return TerminalLinkDetect.link(in: logical.text, at: logical.index)
    }

    /// SwiftTerm's cell size (its cellDimension is internal), computed the
    /// way AppleTerminalView.computeFontDimensions does: the "W" advance and
    /// ascent+descent+leading times lineSpacing, snapped to the pixel grid.
    func cellSize() -> CGSize {
        let f = font
        let height = ceil((CTFontGetAscent(f) + CTFontGetDescent(f) + CTFontGetLeading(f)) * lineSpacing)
        let width = f.advancement(forGlyph: f.glyph(withName: "W")).width
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        return CGSize(width: max(1, (width * scale).rounded() / scale),
                      height: max(1, ceil(height * scale) / scale))
    }

    /// The directory a relative path on screen is relative to: OSC 7 when
    /// the shell reports it, else the poller's kernel cwd.
    var directoryForRelativePaths: String? {
        currentLocalDirectory ?? lastKnownCwd
    }

    /// Founder UX: live tab-activity marks. LocalProcess delivers pty data on
    /// DispatchQueue.main (its default dispatchQueue — verified in
    /// LocalProcess.swift), so this runs on the main thread; super parses the
    /// bytes into the terminal first.
    ///
    /// SCROLL UX: allowMouseReporting is synced on BOTH sides of the feed —
    /// before, so SwiftTerm's feed-time selection clears see the derived
    /// value (selection survives streaming output while no app tracks the
    /// mouse); after, so a mouse-mode change parsed from THIS chunk reaches
    /// event routing before the next click.
    /// Bytes the pty has printed (a Reopen waits for its new session's first output).
    private(set) var outputSeen = 0

    override func dataReceived(slice: ArraySlice<UInt8>) {
        outputSeen += slice.count
        syncAllowMouseReporting()
        super.dataReceived(slice: slice)
        syncAllowMouseReporting()
        scrollbackDirty = true
        onOutputActivity?()
        // Remote attach (Task 8): taps run LAST, after the terminal has the
        // bytes and the local activity hook has fired, so a remote viewer can
        // never change what the local pane does with a chunk.
        fanOutToOutputTaps(slice)
    }

    /// BEL (0x07). super consults `bellStyle` (public var, default .sound —
    /// verified in MacTerminalView.swift:3357) for the in-view response; the
    /// hook lets the controller mark the tab and request dock attention.
    /// Overriding the open class method (not the TerminalViewDelegate default)
    /// keeps the dispatch real: LocalProcessTerminalView satisfies the
    /// delegate's bell via a protocol extension, which a subclass can't hook.
    override func bell(source: Terminal) {
        // Custom bell sound (`bell_sound`): the .sound half of bellStyle
        // normally dispatches to the TerminalViewDelegate default, which is
        // NSSound.beep() via a protocol extension — not overridable from
        // here (LocalProcessTerminalView is its own terminalDelegate). So
        // the sound half is suppressed for one dispatch (super still runs
        // the visual half) and the named sound plays instead.
        if let name = bellSoundName, let sound = NSSound(named: name),
           bellStyle == .sound || bellStyle == .soundAndVisual {
            let saved = bellStyle
            bellStyle = saved == .soundAndVisual ? .visual : .none
            super.bell(source: source)
            bellStyle = saved
            sound.stop()  // restart on rapid-fire BELs instead of dropping them
            sound.play()
        } else {
            super.bell(source: source)
        }
        onBell?()
    }

    override func otherMouseDown(with event: NSEvent) {
        // Middle-click paste, unless the program asked for mouse reporting.
        if event.buttonNumber == 2 && getTerminal().mouseMode == .off {
            paste(self)
            return
        }
        super.otherMouseDown(with: event)
    }

    // MARK: - Pasting images and files (founder ask 2026-12-07)

    private static var pastedImageCounter = 0

    /// Claude Code and Codex attach an image whose path is pasted, so an
    /// image on the clipboard is saved and its path pasted, and files copied
    /// in Finder paste their paths. Text pastes exactly as before.
    override func paste(_ sender: Any) {
        humanInputCount += 1
        let board = NSPasteboard.general
        let urls = (board.readObjects(forClasses: [NSURL.self],
                                      options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        let hasText = board.string(forType: .string) != nil
        let hasImage = board.canReadObject(forClasses: [NSImage.self], options: nil)
        switch ImagePaste.classify(hasText: hasText, fileURLs: urls, hasImage: hasImage) {
        case .text:
            super.paste(sender)
        case .paths:
            pasteFiles(urls.filter(\.isFileURL).map(\.path))
        case .image:
            guard let path = Self.savePastedImage(from: board) else { NSSound.beep(); return }
            pasteFiles([path])
        }
    }

    /// Pastes files as paths: here, their local paths; on a Hosts pane, the
    /// paths of copies made on the host (a local path means nothing there).
    func pasteFiles(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        if hostConnection == nil, let offer = hostsOffer {
            // A plain `ssh host` pane: a Mac path means nothing over there,
            // and only a Hosts connection can copy the file across.
            offerHostsTabForPaste(offer)
            return
        }
        if let connection = hostConnection {
            upload(paths, over: connection)
        } else if let text = ImagePaste.pasteText(forPaths: paths) {
            pasteAsTyped(text)
        } else {
            NSSound.beep()  // a name with control characters: refuse it all
        }
    }

    /// The pane's own interactive ssh on this host: its "pid:start" and the
    /// exact generation it is on (from its own ControlPath). Control
    /// operations (`-O check`) aren't a session. nil while the pane sits at
    /// a connect/reconnect prompt.
    func hostSession() -> (identity: String, generation: HostConnection.Generation)? {
        guard let connection = hostConnection, let process, process.running else { return nil }
        let marker = "ControlPath=\(connection.controlPath)-"
        // The wrapper's own descendants, a few levels down: a joining ssh is
        // its child, the logging-in one runs under lockf (wrapper → lockf → ssh).
        var candidates: [pid_t] = []
        var frontier = [process.shellPid]
        for _ in 0..<3 {
            frontier = frontier.flatMap { ProcessInspector.childPids(of: $0) }
            candidates += frontier
        }
        for pid in candidates {
            guard let start = ProcessInspector.startTime(of: pid), let argv = ProcessInspector.argv(of: pid),
                  argv.first.map({ ($0 as NSString).lastPathComponent == "ssh" }) == true, !argv.contains("-O"),
                  let socket = argv.first(where: { $0.hasPrefix(marker) }),
                  let generation = connection.generation(String(socket.dropFirst(marker.count))),
                  ProcessInspector.startTime(of: pid) == start else { continue }
            return ("\(pid):\(start)", generation)
        }
        return nil
    }

    func hostSessionIdentity() -> String? { hostSession()?.identity }

    /// Hosts pane: copies each file into the host's store over the shared
    /// connection, then pastes the host paths, all or nothing (Codex
    /// reviews 2026-12-07). It never opens a new connection or prompts. The
    /// paste lands only if this pane is still on the same ssh session that
    /// it started on; otherwise nothing is typed and the person is told.
    private func upload(_ paths: [String], over connection: HostConnection) {
        let host = connection.enrollment.label
        // The pane's own session and the exact generation it is on: every
        // copy goes over that one, never whatever the selector says now.
        guard let session = hostSession() else {
            showUploadFailure(host: host, reasons: ["Not connected: log in to \(host) in this tab first."])
            return
        }
        let generation = session.generation
        Task.detached(priority: .userInitiated) {
            // Only once that generation's master answers (not mid-login).
            guard MemtermAppDelegate.connectionAnswers(connection, generation: generation) else {
                await MainActor.run { [weak self] in
                    self?.showUploadFailure(host: host, reasons: ["Not connected: log in to \(host) in this tab first."])
                }
                return
            }
            // Every source is checked before anything is sent.
            var sources: [(path: String, fd: Int32, size: Int)] = []
            var failures: [String] = []
            for path in paths {
                switch Self.openSource(path) {
                case .success(let source): sources.append((path, source.fd, source.size))
                case .failure(let reason): failures.append("\((path as NSString).lastPathComponent): \(reason.text)")
                }
            }
            var remote: [String] = []
            if failures.isEmpty {
                for source in sources {
                    switch Self.runUpload(source: source, connection: connection, generation: generation) {
                    case .success(let copied): remote.append(copied)
                    case .failure(let reason):
                        failures.append("\((source.path as NSString).lastPathComponent): \(reason.text)")
                    }
                    if !failures.isEmpty { break }
                }
            }
            for source in sources { close(source.fd) }
            let copied = remote, failed = failures
            let pasted: Bool = await MainActor.run { [weak self] in
                guard let self, failed.isEmpty, let now = self.hostSession(),
                      now.identity == session.identity, now.generation == generation,
                      let text = ImagePaste.pasteText(forPaths: copied) else { return false }
                self.pasteAsTyped(text)
                return true
            }
            if !pasted {
                // Copies already on the host are left alone (deleting them
                // later can't prove they are still ours) and listed instead.
                var reasons = failed.isEmpty ? ["This tab's connection changed before the copy finished."] : failed
                if !copied.isEmpty { reasons.append("Already copied, not pasted: " + copied.joined(separator: ", ")) }
                let shown = reasons
                await MainActor.run { [weak self] in self?.showUploadFailure(host: host, reasons: shown) }
            }
        }
    }

    private func showUploadFailure(host: String, reasons: [String]) {
        NSSound.beep()
        let alert = NSAlert()
        alert.messageText = "Couldn't copy to \(host)"
        alert.informativeText = reasons.joined(separator: "\n") + "\n\nNothing was pasted."
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    enum UploadFailure: Error {
        case notAFile, empty, tooLarge, unreadable, changed, disconnected, refused, noFreeSession
        var text: String {
            switch self {
            case .notAFile: return "not a regular file"
            case .empty: return "the file is empty"
            case .tooLarge: return "larger than 64 MB"
            case .unreadable: return "couldn't be read"
            case .changed: return "changed while it was being copied"
            case .disconnected: return "not connected (log in to the host in this tab first)"
            case .refused: return "the host refused it"
            case .noFreeSession:
                return "this tab's login to the host has no free session (the server's MaxSessions limit, 10 unless set). "
                    + "Open a new tab on the host and paste there (it opens another login if this one is full), "
                    + "or raise MaxSessions in the host's sshd_config"
            }
        }
    }

    static let uploadLimit = 64 * 1024 * 1024

    /// Opens without blocking (a FIFO can't stall the paste), then checks
    /// the opened file itself.
    nonisolated private static func openSource(_ path: String) -> Result<(fd: Int32, size: Int), UploadFailure> {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .failure(.unreadable) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { close(fd); return .failure(.unreadable) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { close(fd); return .failure(.notAFile) }
        guard info.st_size > 0 else { close(fd); return .failure(.empty) }
        guard info.st_size <= uploadLimit else { close(fd); return .failure(.tooLarge) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        return .success((fd, Int(info.st_size)))
    }

    /// Streams exactly the checked size into ssh under one deadline
    /// (BoundedProcess: a host that stops reading can't hang the paste; only
    /// a still-running ssh is ever signalled). The host publishes only if
    /// exactly that many bytes arrived.
    nonisolated private static func runUpload(source: (path: String, fd: Int32, size: Int), connection: HostConnection,
                                              generation: HostConnection.Generation) -> Result<String, UploadFailure> {
        let name = ImagePaste.remoteFileName(forLocalPath: source.path)
        // The reader owns its own descriptor and is its only closer. A plain
        // dup would clear close-on-exec and let a terminal started meanwhile
        // inherit the file; F_DUPFD_CLOEXEC duplicates with the flag set.
        let fd = fcntl(source.fd, F_DUPFD_CLOEXEC, 3)
        guard fd >= 0 else { return .failure(.unreadable) }
        let reader = SourceReader(fd: fd, size: source.size)
        let outcome = BoundedProcess.run(executable: "/usr/bin/ssh",
                                         arguments: connection.uploadArguments(fileName: name, size: source.size,
                                                                               generation: generation),
                                         input: .chunks({ try reader.next() }), deadline: 60, outputLimit: 4096)
        // A timeout returns at once; a reader still stuck (a stalled mount)
        // closes its descriptor whenever its thread lets go of it.
        switch HostConnection.uploadExit(timedOut: outcome.timedOut, status: outcome.status, stderr: outcome.stderr,
                                         shortRead: reader.shortRead, inputWritten: outcome.inputWritten) {
        case .disconnected: return .failure(.disconnected)
        case .noFreeSession: return .failure(.noFreeSession)
        case .changed: return .failure(.changed)
        case nil: break
        }
        guard outcome.succeeded,
              let path = HostConnection.parseUploadReply(outcome.stdout, expectedName: name) else { return .failure(.refused) }
        return .success(path)
    }


    private func offerHostsTabForPaste(_ offer: (endpoint: HostEndpoint, identity: String)) {
        let endpoint = offer.endpoint
        let name = endpoint.alias ?? endpoint.hostname
        let alert = NSAlert()
        alert.messageText = "Copy this to \(name)?"
        alert.informativeText = "This pane is a plain SSH session, so memterm can't copy files to \(name) from here. "
            + "Open \(name) as a Hosts tab, log in there, and paste again: memterm copies the file over and pastes its path on \(name)."
        alert.addButton(withTitle: "Open Hosts Tab")
        alert.addButton(withTitle: "Cancel")
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .alertFirstButtonReturn,
                  let app = NSApp.delegate as? MemtermAppDelegate else { return }
            // Re-read when the button is pressed: the sheet may have sat open.
            guard let live = self.liveHostsOfferCandidate(), live.endpoint == endpoint,
                  live.identity == offer.identity else { NSSound.beep(); return }
            app.reopenAsHostsTab(live.endpoint, from: self, sourceIdentity: live.identity)
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
    }

    /// A paste the program sees as one (bracketed when it asked for that).
    func pasteAsTyped(_ text: String) {
        humanInputCount += 1
        send(data: ArraySlice(ImagePaste.payload(text, bracketed: getTerminal().bracketedPasteMode)))
    }

    /// Writes the clipboard's image as a PNG in a private temporary folder
    /// (no spaces in the path; the system clears it after a few days unused).
    static func savePastedImage(from board: NSPasteboard) -> String? {
        var png = board.data(forType: .png)
        if png == nil, let image = NSImage(pasteboard: board), let tiff = image.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: tiff) {
            png = bitmap.representation(using: .png, properties: [:])
        }
        guard let png else { return nil }
        return saveImageData(png, fileExtension: "png")
    }

    /// Saves image bytes in the private paste folder; returns the path.
    static func saveImageData(_ data: Data, fileExtension: String) -> String? {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("memterm-pasted", isDirectory: true)
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            // The folder is shared by every memterm copy on this Mac: a random
            // part in the name, and a write that never replaces a file.
            for _ in 0..<5 {
                pastedImageCounter += 1
                let tag = UInt32.random(in: 0...UInt32.max)
                let name = (ImagePaste.fileName(date: Date(), counter: pastedImageCounter) as NSString)
                    .deletingPathExtension + "-" + String(tag, radix: 16) + "." + fileExtension
                let file = folder.appendingPathComponent(name)
                guard (try? data.write(to: file, options: .withoutOverwriting)) != nil else { continue }
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                return file.path
            }
            return nil
        } catch {
            return nil
        }
    }

    // MARK: - Remote attach (Task 8)

    // The seam between a live pane and the remote-attach host. Three surfaces:
    // output taps (what the pty printed), `remoteInput` (what a remote client
    // typed), and `visibleScreenBytes` (what a fresh viewer must be shown so
    // its first frame matches the local one). A remote client can do nothing a
    // local keyboard cannot: input goes down the same `send(data:)` path.
    //
    // THREADING: everything here is main-thread-only. LocalProcess delivers
    // pty data on DispatchQueue.main (its default dispatchQueue), so
    // `dataReceived` — and therefore every tap — runs on the main thread, and
    // SwiftTerm's `send(data:)` asserts the same thread in DEBUG. A host that
    // reads bytes off a socket queue must hop to main before calling in.

    /// Output taps: called with a copy of every pty chunk AFTER the terminal
    /// has parsed it. Keyed by the token `addOutputTap` hands back.
    /// Main-thread only, like `dataReceived` itself.
    /// Scrollback capture gate (founder memory spike 2026-09-21): true when
    /// bytes arrived since MemoryEngine last captured this pane's scrollback.
    /// The 5 s flush used to rebuild and hash EVERY pane's full scrollback —
    /// hidden workspaces included — just to learn nothing changed; with 24
    /// panes × 10k lines that is a recurring multi-hundred-MB transient. Now
    /// only dirty panes are rebuilt (a slow safety pass still catches reflow
    /// and clears, which change text without bytes arriving).
    private(set) var scrollbackDirty = true
    func markScrollbackCaptured() { scrollbackDirty = false }
    func markScrollbackDirty() { scrollbackDirty = true }

    private(set) var outputTaps: [UUID: (Data) -> Void] = [:]

    /// Registers a tap; keep the returned token to remove it again.
    @discardableResult
    func addOutputTap(_ tap: @escaping (Data) -> Void) -> UUID {
        let id = UUID()
        outputTaps[id] = tap
        return id
    }

    func removeOutputTap(_ id: UUID) {
        outputTaps.removeValue(forKey: id)
    }

    /// Iterating `Array(values)` (not the live view) so a tap that removes
    /// itself — the last remote viewer leaving mid-chunk — can't invalidate
    /// the iteration.
    private func fanOutToOutputTaps(_ slice: ArraySlice<UInt8>) {
        guard !outputTaps.isEmpty else { return }
        let chunk = Data(slice)
        for tap in Array(outputTaps.values) { tap(chunk) }
    }

    /// Remote keystrokes. Same path the local keyboard takes
    /// (`TerminalView.send(data:)`), so a remote client is exactly as
    /// privileged as someone at the machine — no more.
    /// UI probe (FR-66): every byte this pane sends to its pty, so a leg can
    /// assert that agent mail never writes into a terminal.
    private(set) var probeInputBytes = 0

    /// Keystrokes and pastes the person made in this pane (not terminal
    /// replies): Restore All never types into a pane once this moves.
    /// Input the person sent this pane from any source: keys (the app's key
    /// monitor, since SwiftTerm's keyDown is not open), pastes, the phone.
    /// Restore All types only into a pane that has never had any.
    var humanInputCount = 0
    /// This pane's zsh has the Restore All widget bound (it said so).
    var restoreWidgetReady = false
    /// Restore All's hand-off now in progress for this pane, if any.
    var restoreHandoff: RestoreHandoff? {
        get { restoreSlot.handoff }
        set { restoreSlot.handoff = newValue }
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        probeInputBytes += data.count
        super.send(source: source, data: data)
    }

    /// What this pane's wheel goes to (MacTerminalView.scrollWheel): the
    /// program when it tracks the mouse and reporting is allowed, or arrow
    /// keys on the alternate screen with alternate scroll mode (DECSET 1007).
    var wantsAppScroll: Bool {
        let terminal = getTerminal()
        return (mouseReportingConfigured && terminal.mouseMode != .off)
            || (terminal.isCurrentBufferAlternate && terminal.alternateScrollMode)
    }

    /// A remote viewer's swipe, `lines` wheel steps (positive: toward older
    /// output), encoded as this pane's own wheel would be, with its modes at
    /// this moment. Nothing happens when the program no longer wants the
    /// wheel (a stale swipe after it exited is dropped, not typed).
    func remoteScroll(lines: Int) {
        let terminal = getTerminal()
        let bounded = max(-RemoteMessage.maxScrollLines, min(RemoteMessage.maxScrollLines, lines))
        guard bounded != 0, wantsAppScroll else { return }
        let up = bounded > 0
        let count = abs(bounded)
        if mouseReportingConfigured && terminal.mouseMode != .off {
            let flags = terminal.encodeButton(button: up ? 4 : 5, release: false, shift: false, meta: false, control: false)
            let x = max(terminal.cols / 2, 0), y = max(terminal.rows / 2, 0)
            // sendEvent writes through the terminal's delegate: this pane's pty.
            for _ in 0..<count { terminal.sendEvent(buttonFlags: flags, x: x, y: y) }
        } else {
            let key = terminal.applicationCursor ? (up ? "\u{1b}OA" : "\u{1b}OB") : (up ? "\u{1b}[A" : "\u{1b}[B")
            send(data: ArraySlice(Array(String(repeating: key, count: count).utf8)))
        }
        humanInputCount += 1
    }

    func remoteInput(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        humanInputCount += 1  // the phone types too
        send(data: ArraySlice(bytes))
    }

    /// The visible grid as bytes a fresh remote viewer can feed to its own
    /// emulator: clear + home, the `rows` on-screen lines joined by CRLF, then
    /// a cursor-position report. Plain text, no attributes (v1).
    ///
    /// Row addressing: `getScrollInvariantLine` counts from the start of the
    /// scroll buffer INCLUDING lines already trimmed out of it, while `yDisp`
    /// indexes the live lines array — so the scroll-invariant index of the top
    /// visible row is `totalLinesTrimmed + yDisp`. They agree until the
    /// scrollback fills and starts trimming; after that, `yDisp` alone would
    /// walk the wrong rows.
    ///
    /// Cursor: `getCursorLocation()` is the only public accessor (the buffer's
    /// `yBase` is internal to SwiftTerm), so the reported row is right whenever
    /// the viewport sits at the bottom — the case a live pane is in except
    /// while someone is scrolled up reading history. It is clamped on screen
    /// either way.
    func visibleScreenBytes(live: Bool = false, styled: Bool = false) -> (cols: Int, rows: Int, bytes: Data, historyStart: Int?) {
        let terminal = getTerminal()
        let cols = terminal.cols
        let rows = terminal.rows
        let top = live ? liveScreenTop() : terminal.buffer.totalLinesTrimmed + terminal.buffer.yDisp

        var head = live && terminal.isCurrentBufferAlternate ? "\u{1b}[?1049h" : ""
        head += "\u{1b}[2J\u{1b}[H"
        var parts: [(separator: String, text: String)] = []
        for offset in 0..<rows {
            let line = terminal.getScrollInvariantLine(row: top + offset)
            let separator = offset > 0 && !(live && line?.isWrapped == true) ? "\r\n" : ""
            let continues = live && offset + 1 < rows
                && terminal.getScrollInvariantLine(row: top + offset + 1)?.isWrapped == true
            var text = ""
            if let line {
                text = styled ? line.remoteANSI(in: terminal, trimRight: !continues) : ScrollbackText.normalizeCells(line.translateToString(
                    trimRight: !continues, skipNullCellsFollowingWide: true))
            }
            parts.append((separator, text))
        }
        // A plain screen (a plain request, or the fallback when a styled one
        // cannot fit) is bounded too, so it always fits one relay frame.
        var screen = styled ? parts.map { $0.separator + $0.text }.joined() : RemoteScreenBudget.boundPlainRows(parts)

        let cursor = terminal.getCursorLocation()
        let cursorRow = min(max(cursor.y, 0), max(rows - 1, 0))
        let cursorCol = min(max(cursor.x, 0), max(cols - 1, 0))

        if styled {
            // A subsequent output chunk can inherit the current rendition.
            screen += terminal.currentAttribute.remoteSGR
            screen += "\u{1b}[\(cursorRow + 1);\(cursorCol + 1)H"
            // The live screen is budgeted first; history fills what is left,
            // newest rows first, whole rows only (RemoteScreenBudget).
            var older: [String] = []
            if live && !terminal.isCurrentBufferAlternate {
                let first = max(terminal.buffer.totalLinesTrimmed, top - RemoteLimits.historyLines)
                var size = head.utf8.count + screen.utf8.count
                if first < top {
                    for index in (first..<top).reversed() {
                        guard let line = terminal.getScrollInvariantLine(row: index) else { break }
                        let wraps = terminal.getScrollInvariantLine(row: index + 1)?.isWrapped == true
                        let part = line.remoteANSI(in: terminal, trimRight: !wraps) + (wraps ? "" : "\r\n")
                        size += part.utf8.count
                        guard size <= RemoteLimits.styledFrameBytes else { break }
                        older.append(part)
                    }
                }
            }
            guard let assembled = RemoteScreenBudget.assemble(head: head, historyNewestFirst: older, body: screen) else {
                return visibleScreenBytes(live: live)
            }
            // The rows `assemble` kept are the newest ones, so the oldest of
            // them is where a viewer's paging starts.
            let kept = RemoteScreenBudget.keptCount(head: head, historyNewestFirst: older, body: screen)
            return (cols, rows, Data(assembled.utf8), pagingStart(live: live, top: top, sent: kept))
        }
        screen = head + screen
        screen += "\u{1b}[\(cursorRow + 1);\(cursorCol + 1)H"
        return (cols, rows, Data(screen.utf8), pagingStart(live: live, top: top, sent: 0))
    }

    /// FR-61: the LIVE screen (the bottom `rows` lines of the buffer) as
    /// plain text, one row per line — what agent rules read. Unlike
    /// visibleScreenBytes this ignores the viewport: a user scrolled up into
    /// history must not make a waiting agent look idle. The buffer's own
    /// line count is internal to SwiftTerm, so the live bottom is found by
    /// probing getScrollInvariantLine (exponential, then binary search).
    private func liveScreenTop() -> Int {
        let terminal = getTerminal()
        let rows = max(1, terminal.rows)
        let viewTop = terminal.buffer.totalLinesTrimmed + terminal.buffer.yDisp
        var last = viewTop + rows - 1
        if terminal.getScrollInvariantLine(row: last + 1) != nil {
            var step = rows
            var lo = last + 1
            var hi = lo + step
            while terminal.getScrollInvariantLine(row: hi) != nil {
                lo = hi
                step *= 2
                hi = lo + step
            }
            while hi - lo > 1 {  // lo valid, hi invalid
                let mid = (lo + hi) / 2
                if terminal.getScrollInvariantLine(row: mid) != nil { lo = mid } else { hi = mid }
            }
            last = lo
        }
        return last - rows + 1
    }

    /// Rows preceding the live screen. Walk backwards so capture cost is
    /// bounded even if the Mac keeps hundreds of thousands of rows.
    func remoteScrollback() -> (start: Int?, text: String) {
        let page = remoteHistoryPage(before: liveScreenTop(), floorBack: RemoteLimits.historyLines)
        return (getTerminal().isCurrentBufferAlternate ? nil : page.start, page.text)
    }

    /// Where a viewer that was sent `sent` history rows above the live
    /// screen starts paging: nil when it is not following the live screen,
    /// or the alternate screen (which has no history) is up.
    private func pagingStart(live: Bool, top: Int, sent: Int) -> Int? {
        guard live, !getTerminal().isCurrentBufferAlternate else { return nil }
        return top - sent
    }

    /// Plain history rows older than Mac row `before` (never the live
    /// screen), for a viewer paging back through what this pane holds.
    /// `floorBack` limits how far back from `before` one call looks.
    func remoteHistoryPage(before: Int, floorBack: Int? = nil) -> (start: Int, text: String) {
        let terminal = getTerminal()
        guard !terminal.isCurrentBufferAlternate else { return (before, "") }
        let before = min(before, liveScreenTop())
        var floor = terminal.buffer.totalLinesTrimmed
        if let floorBack { floor = max(floor, before - floorBack) }
        let page = RemoteHistoryPage.take(before: before, floor: floor) { index in
            terminal.getScrollInvariantLine(row: index).map {
                ($0.translateToString(trimRight: true, skipNullCellsFollowingWide: true), $0.isWrapped)
            }
        }
        let rows = page.rows.map { ScrollbackText.Row(text: $0.text, isWrapped: $0.isWrapped) }
        return (page.start, ScrollbackText.assemble(rows: rows, maxLines: rows.count))
    }

    /// Codex review 2026-12-27 §4: agent status rebuilt liveScreenText (every
    /// cell of the screen) for every agent pane on every pass. This is the
    /// cheap "has the live screen changed" key: which buffer is up, where the
    /// live screen starts, and each of its rows' BufferLine identity plus
    /// mutation generation (SwiftTerm bumps it on every cell, wrap, image or
    /// recycle change). One line lookup per row instead of every cell, and it
    /// sees feed(text:) and hidden panes alike — a redraw hook would not:
    /// SwiftTerm defers redraws while a pane is hidden (background tabs).
    func screenChangeKey() -> AgentDetectionCache.ScreenKey {
        let terminal = getTerminal()
        let rows = terminal.rows
        let top = liveScreenTop()
        var hasher = Hasher()
        hasher.combine(terminal.isCurrentBufferAlternate)
        hasher.combine(top)
        for row in top..<(top + rows) {
            if let line = terminal.getScrollInvariantLine(row: row) {
                hasher.combine(ObjectIdentifier(line))
                hasher.combine(line.generation)
            } else {
                hasher.combine(-1)
            }
        }
        return AgentDetectionCache.ScreenKey(fingerprint: hasher.finalize(), rows: rows, cols: terminal.cols)
    }

    func liveScreenText() -> String {
        let terminal = getTerminal()
        let rows = terminal.rows
        let top = liveScreenTop()
        var lines: [String] = []
        lines.reserveCapacity(rows)
        for row in top..<(top + rows) {
            guard let line = terminal.getScrollInvariantLine(row: row) else {
                lines.append("")
                continue
            }
            lines.append(ScrollbackText.normalizeCells(
                line.translateToString(trimRight: true, skipNullCellsFollowingWide: true)))
        }
        return lines.joined(separator: "\n")
    }

    func updateLocalDirectory(fromOSC7 directory: String?) {
        guard let directory else { return }
        if let url = URL(string: directory), url.isFileURL {
            currentLocalDirectory = url.path
        } else if directory.hasPrefix("/") {
            currentLocalDirectory = directory
        }
    }
}



/// Reads exactly `size` bytes of an upload's source, in chunks; a file that
/// ends early is a short read (it changed while being copied). It owns its
/// descriptor and closes it once, when the last reference goes. The read
/// itself runs without the lock, so nothing ever waits on a stuck read.
final class SourceReader: @unchecked Sendable {
    private let lock = NSLock()
    private let fd: Int32
    private var remaining: Int
    private var short = false

    init(fd: Int32, size: Int) {
        self.fd = fd
        self.remaining = size
    }

    deinit { close(fd) }

    struct Short: Error {}

    var shortRead: Bool { lock.lock(); defer { lock.unlock() }; return short }

    /// Called by one writer thread at a time.
    func next() throws -> Data? {
        lock.lock(); let want = min(64 * 1024, remaining); lock.unlock()
        guard want > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: want)
        let count = read(fd, &buffer, want)
        lock.lock(); defer { lock.unlock() }
        guard count > 0 else { short = true; throw Short() }
        remaining -= count
        return Data(buffer[0..<count])
    }
}
