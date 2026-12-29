import AppKit
import MemtermCore
import SwiftTerm

// The capture side of the memory engine (§7.3): layout on every mutation,
// kernel cwd + foreground process every 2 s, scrollback every 5 s when
// changed, full flush on quit and poweroff. All UI reads happen on the main
// thread; all disk writes go through the StateStore writer queue.

final class MemoryEngine {
    let store: StateStore
    private unowned let app: MemtermAppDelegate
    private let scrollbackLines: Int
    /// Exposed so workspace-forget can purge scrollback files (FR-57).
    let scrollbackDir: URL

    /// Per-tab shell history (.hist files, written by the zsh hooks; FR-56/57
    /// delete them alongside scrollback).
    let historyDir: URL
    /// The timeline archive (founder-amended FR-56, schema v6): closed tabs'
    /// frozen scrollback + history live here as <session-rowid>/ dirs. NFR-10
    /// applies — 0700 dir, 0600 files, local-only.
    let archiveDir: URL
    /// Settings ▸ Memory: archived sessions older than this are TRUE-deleted
    /// at launch (config key archive_retention_days; <= 0 keeps forever).
    private let archiveRetentionDays: Int
    /// The ZDOTDIR wrapper dir panes spawn with. nil = shell_integration off,
    /// or the install failed (never point ZDOTDIR at a half-written dir — a
    /// missing .zshrc there would silently skip the user's rc).
    let shellIntegrationDir: URL?

    private var pollTimer: Timer?
    private var scrollbackTimer: Timer?
    private var topologyDebounce: DispatchWorkItem?
    private var frameDebounce: DispatchWorkItem?
    private var lastScrollbackHash: [String: Int] = [:]
    private var loggedScrollbackWriteFailure = false
    /// FR-18: same-boot vs reboot, decided by comparing the STORED boot UUID
    /// against the live one before the new value is stamped (same UX in v0.1;
    /// prerequisite for FR-28's HUD and the v0.4 adopt-vs-resurrect branch).
    let launchKind: LaunchKind

    /// MEMTERM_STATE_DIR overrides the state location so --smoke (and tests)
    /// run hermetically instead of rewriting the founder's real journal.
    static var baseDir: URL {
        if let override = ProcessInfo.processInfo.environment["MEMTERM_STATE_DIR"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("memterm")
    }

    init(app: MemtermAppDelegate, config: Config) {
        self.app = app
        self.scrollbackLines = config.scrollbackLines
        self.scrollbackDir = MemoryEngine.baseDir.appendingPathComponent("scrollback")
        self.historyDir = MemoryEngine.baseDir.appendingPathComponent("history")
        self.archiveDir = MemoryEngine.baseDir.appendingPathComponent("archive")
        self.archiveRetentionDays = config.archiveRetentionDays
        for dir in [scrollbackDir, historyDir, archiveDir] {
            try? FileManager.default.createDirectory(at: dir,
                                                     withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
        }
        // createDirectory applies the attributes to the leaf only; the base
        // dir (which holds state.db and its WAL sidecars) needs 0700 too
        // (NFR-10 — plaintext scrollback must not be other-user readable,
        // and the archive holds exactly the same plaintext).
        for dir in [MemoryEngine.baseDir, scrollbackDir, historyDir, archiveDir] {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700],
                                                   ofItemAtPath: dir.path)
        }
        // Shell integration (FR-5 / per-tab history): the wrapper files are
        // rewritten at every launch so they always match this build
        // (version-stamped). Installed even with shell_integration = false so
        // flipping it on in Settings works for new panes without a relaunch —
        // the SPAWN path is what the config key gates. Lives under the state
        // dir, so MEMTERM_STATE_DIR isolation covers it too.
        let integrationDir = MemoryEngine.baseDir.appendingPathComponent("shell-integration")
        shellIntegrationDir = ShellIntegration.install(into: integrationDir)
            ? integrationDir : nil
        if shellIntegrationDir == nil {
            NSLog("memterm: shell-integration install failed at %@ — panes spawn plain",
                  integrationDir.path)
        }
        store = StateStore(url: MemoryEngine.baseDir.appendingPathComponent("state.db"))
        let liveBootUUID = ProcessInspector.bootSessionUUID()
        launchKind = BootSession.launchKind(
            storedBootUUID: store.getMeta("boot_session_uuid"),
            liveBootUUID: liveBootUUID)
        if let liveBootUUID {
            store.setMeta("boot_session_uuid", liveBootUUID)
        }
    }

    func start() {
        // .common mode: the default mode starves timers while menus track or
        // a modal alert runs — exactly when a crash would flush stale state.
        let poll = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            guard self?.probeHoldTimerPoll != true else { return }
            self?.pollNow()
        }
        RunLoop.main.add(poll, forMode: .common)
        pollTimer = poll
        let scrollback = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.saveScrollback(force: false)
        }
        RunLoop.main.add(scrollback, forMode: .common)
        scrollbackTimer = scrollback
        // Launch-time sweep: scrollback/.hist files for panes the journal no
        // longer references (closed panes, old sessions) are deleted, not
        // hoarded — and archive dirs without a sessions row go with them.
        store.purgeOrphanScrollback(dir: scrollbackDir, historyDir: historyDir,
                                    archiveDir: archiveDir)
        // Retention (Settings ▸ Memory): enforced once per launch.
        store.enforceArchiveRetention(maxAgeDays: archiveRetentionDays,
                                      archiveDir: archiveDir)
    }

    // MARK: - Topology (FR-12)

    func scheduleTopologySave() {
        guard !app.isTerminating, !app.isSwitchingWorkspaces else { return }
        topologyDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveTopologyNow() }
        topologyDebounce = work
        // Near-immediate; the tiny delay coalesces bursts (split + focus).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    /// Window move/resize (debounced ~1 s).
    func scheduleFrameSave() {
        guard !app.isTerminating, !app.isSwitchingWorkspaces else { return }
        frameDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveTopologyNow() }
        frameDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    /// Saves are scoped to the workspaces whose windows can be on screen, so
    /// a capture never erases a parked / switched-away workspace's rows.
    func saveTopologyNow() {
        guard !app.isTerminating, !app.isSwitchingWorkspaces else { return }
        store.saveTopology(snapshotTopology(), groups: Array(app.tabGroups.values), forWorkspaces: app.captureScope(),
                           hosts: hostTopology())
    }

    /// FR-59: grouping and focus come from app.captureGroups() — first-class
    /// model state (each host's ordered tabs + selection), read identically
    /// for visible hosts and hidden holders. The journal's tab/pane ids are
    /// the controllers' own, unchanged across the custom-chrome migration, so
    /// a pre-migration state.db restores as-is (PreMigrationRestoreTests).
    /// Which live panes are Hosts panes, saved with the panes in one
    /// transaction so a Hosts tab comes back as one (Codex review 2026-12-07).
    private func hostTopology() -> HostTopologyUpdate {
        let slots = app.controllers.flatMap { $0.allPanes() }.compactMap { pane -> HostPaneSlotRow? in
            guard let host = pane.hostConnection?.enrollment.id ?? pane.hostSlotEnrollmentId else { return nil }
            return HostPaneSlotRow(paneId: pane.paneId, enrollmentId: host,
                                   hostWorkspaceId: "", slotId: pane.paneId)
        }
        return HostTopologyUpdate(slots: slots, syncRows: [])
    }

    private func snapshotTopology() -> [WindowSnap] {
        app.captureGroups().compactMap { group in
            let tabs = group.members.compactMap { $0.snapshotTab() }
            guard !tabs.isEmpty, let firstWindow = group.members[0].window else { return nil }
            // Spec 2026-10-02 §7: the resting frame, never panel geometry.
            let f = group.restingFrame ?? firstWindow.frame
            let frame = "\(Int(f.origin.x)),\(Int(f.origin.y)),\(Int(f.width)),\(Int(f.height))"
            return WindowSnap(id: tabs[0].id, frame: frame, focusedTab: group.focusedTabId,
                              tabs: tabs, workspaceId: group.members[0].workspaceId, role: group.role)
        }
    }

    // MARK: - Kernel poll (FR-13/14)

    func pollNow() {
        guard !app.isTerminating else { return }
        // app.controllers, never visible windows: hidden workspaces' panes
        // (FR-59) are live and keep being captured exactly like visible ones.
        // Codex review 2026-12-27 §4: the whole tick is journaled in one
        // call; the store skips what is unchanged and commits the rest in
        // one transaction, still within this tick.
        var samples: [PanePollSample] = []
        for controller in app.controllers {
            for pane in controller.allPanes() {
                var sample = PanePollSample(paneId: pane.paneId)
                pollPane(pane, into: &sample)
                if sample.cwd != nil || sample.snapshot != nil { samples.append(sample) }
            }
        }
        if !samples.isEmpty { store.journalPollTick(samples) }
    }

    private func pollPane(_ pane: PaneView, into sample: inout PanePollSample) {
        // feature/serial: a serial pane has no shell/pty — its snapshot is the
        // 'serial' adapter with port identity + line settings, so restore can
        // surface the consent-gated reconnect offer. Journaled whether or not
        // the device is currently attached (the identity is the memory).
        if let serial = pane as? SerialPaneView {
            sample.snapshot = .upsert(exe: "", argv: [], pid: 0, procStart: 0,
                                      adapter: SerialAdapter.name,
                                      adapterState: serial.adapterStateForJournal())
            return
        }
        guard let process = pane.process, process.running else { return }
        let shellPid = process.shellPid

        // cwd: kernel truth first, OSC 7 as corroboration/fallback.
        // FR-25: while the shell still sits in a restore fallback folder, the
        // journal keeps the saved folder (RestoredCarry).
        if let cwd = ProcessInspector.cwd(of: shellPid) {
            pane.lastKnownCwd = cwd
            pane.cwdSource = "kernel"
            disarmStaleRestoreOffer(pane, pane.restoredCarry.observe(cwd: cwd))
            sample.cwd = pane.journalCwd ?? cwd
            sample.cwdSource = "kernel"
        } else if let cwd = pane.currentLocalDirectory {
            pane.lastKnownCwd = cwd
            pane.cwdSource = "osc7"
            disarmStaleRestoreOffer(pane, pane.restoredCarry.observe(cwd: cwd))
            sample.cwd = pane.journalCwd ?? cwd
            sample.cwdSource = "osc7"
        }

        // Foreground job via the pty master; shell's child as fallback.
        var fgPid = ProcessInspector.foregroundPgid(masterFd: process.childfd)
        if fgPid == nil || fgPid == shellPid {
            fgPid = nil
        }
        // The Hosts offer needs the pty's TRUE foreground job, never the
        // child-pid fallback below (which may be a background job).
        let sampleIsForeground = fgPid != nil
        if fgPid == nil {
            fgPid = ProcessInspector.childPids(of: shellPid).first
        }
        // FR-14 PID-reuse guard: bracket the argv read with proc_start reads —
        // if the pid was recycled between tcgetpgrp and here (or mid-read),
        // the start time changes and the sample is dropped rather than
        // attributing another process's argv to this pane.
        guard let pid = fgPid, pid != shellPid,
              let procStart = ProcessInspector.startTime(of: pid),
              let argv = ProcessInspector.argv(of: pid), !argv.isEmpty,
              ProcessInspector.startTime(of: pid) == procStart else {
            sample.snapshot = journalSnapshot(pane.restoredCarry.snapshotDecision(liveAdapter: nil),
                                              live: nil)
            if pane.hostConnection != nil { mtdrag("hostagent pane=\(pane.paneId.prefix(6)) no foreground process (waiting to connect)") }
            pane.setHostsOffer(nil)
            pane.lastClaudeSessionId = nil
            pane.agentKind = nil
            pane.agentHost = AgentList.agentHost(hostsLabel: pane.hostConnection?.enrollment.label, argv: nil)
            return
        }
        let exe = argv[0]
        // Reopen as a Hosts tab: a plain interactive ssh, this exact process.
        // Codex review 2026-12-27 §4: from this tick's bracketed sample, not
        // a second inspection of the process.
        pane.setHostsOffer(sampleIsForeground
            ? pane.hostsOfferCandidate(foregroundPid: pid, start: procStart, argv: argv) : nil)
        if let hit = Adapters.classify(argv: argv, cwd: pane.lastKnownCwd) {
            sample.snapshot = journalSnapshot(pane.restoredCarry.snapshotDecision(liveAdapter: hit.adapter),
                                              live: (exe, argv, pid, procStart, hit.adapter, hit.state))
            // Stage 3 (claude-browser badges): keep the pane's live claude
            // binding current for ExtensionHostRuntime.claudeTabSessions().
            pane.lastClaudeSessionId = hit.adapter == ClaudeAdapter.name
                ? hit.state["sessionId"] : nil
            // FR-61: agent status evaluates only panes running an agent.
            pane.agentKind = AgentKind(adapterName: hit.adapter)
        } else {
            sample.snapshot = journalSnapshot(pane.restoredCarry.snapshotDecision(liveAdapter: ""),
                                              live: (exe, argv, pid, procStart, "", [:]))
            pane.lastClaudeSessionId = nil
            pane.agentKind = nil
        }
        // An agent on a host (Hosts tab or plain ssh): the local process is
        // ssh, so recognize it from its title and on-screen UI instead.
        pane.agentHost = AgentList.agentHost(hostsLabel: pane.hostConnection?.enrollment.label, argv: argv)
        if pane.agentKind == nil,
           pane.hostConnection != nil || (exe as NSString).lastPathComponent == "ssh" {
            pane.agentKind = RemoteAgentGuess.kind(title: pane.paneTitle, screen: pane.liveScreenText())
        }
        if pane.hostConnection != nil {
            trackHostAgent(pane)
            app.syncHostSessionsIfNeeded(pane)
        }
    }

    /// Hosts panes remember which agent they ran (founder bug 2026-12-07: a
    /// relaunch reconnected to the host but left the agent behind), and a
    /// restored one arms ⌘R with its resume command once it is connected and
    /// back at a shell. Typed, never run.
    private func trackHostAgent(_ pane: PaneView) {
        let connected = pane.hostSession() != nil
        var memory = pane.hostAgentMemory
            ?? HostAgentMemory(recorded: store.hostPaneAgent(paneId: pane.paneId).flatMap(AgentKind.init(rawValue:)))
        // While a resume offer is outstanding, the shell prompt it waits at
        // is not "the agent ended".
        let offerOutstanding = pane.hostResumeOffer != nil
            || (pane.hostArmedOffer != nil && pane.pendingResumeCommand == pane.hostArmedOffer)
        let change = memory.observe(seen: pane.agentKind, connected: connected && !offerOutstanding)
        mtdrag("hostagent pane=\(pane.paneId.prefix(6)) connected=\(connected) seen=\(pane.agentKind?.rawValue ?? "-") recorded=\(memory.recorded?.rawValue ?? "-") offer=\(pane.hostResumeOffer ?? "-") armed=\(pane.pendingResumeCommand ?? "-") change=\(change.map { "\($0)" } ?? "-")")
        if case .record(let kind)? = change {
            store.setHostPaneAgent(paneId: pane.paneId, agent: kind?.rawValue)
        }
        pane.hostAgentMemory = memory
        guard let offer = pane.hostResumeOffer else { return }
        if pane.agentKind != nil {
            pane.hostResumeOffer = nil  // already running again
        } else if connected, pane.pendingResumeCommand == nil {
            pane.pendingResumeCommand = offer
            pane.hostArmedOffer = offer
            pane.hostResumeOffer = nil
        }
    }

    /// ⌘R rechecks the shell's cwd first, so a restore offer that depends on
    /// its folder is never typed after a cd the 2 s poll hasn't seen yet.
    /// Returns false when such an offer can't be verified (cwd unreadable):
    /// it stays armed but is not typed. Other offers always may proceed.
    func restoreOfferMayType(_ pane: PaneView) -> Bool {
        guard let process = pane.process, process.running,
              let cwd = ProcessInspector.cwd(of: process.shellPid) else {
            return !pane.restoredCarry.armedOfferNeedsCwd(pane.pendingResumeCommand)
        }
        disarmStaleRestoreOffer(pane, pane.restoredCarry.observe(cwd: cwd))
        return true
    }

    /// UI probe only: hold the 2 s timer poll so a leg can drive the ⌘R
    /// recheck deterministically (explicit pollNow calls still run).
    var probeHoldTimerPoll = false

    /// Leaving the folder a restored pane started in disarms the ⌘R offer
    /// restore armed there when it depends on that folder — only if it is
    /// still the armed one (a newer offer, e.g. from an extension, stays).
    private func disarmStaleRestoreOffer(_ pane: PaneView, _ stale: String?) {
        if let stale, pane.pendingResumeCommand == stale { pane.pendingResumeCommand = nil }
    }

    /// FR-27: a restored pane's offer stays journaled until a live adapter
    /// replaces it (RestoredCarry), so relaunching without using ⌘R offers it again.
    private func journalSnapshot(_ decision: RestoredCarry.SnapshotDecision,
                                 live: (exe: String, argv: [String], pid: pid_t, procStart: Int64,
                                        adapter: String, state: [String: String])?) -> PanePollSample.Snapshot {
        switch decision {
        case .clear:
            return .clear
        case .journalCarried(let snap):
            return .upsert(exe: snap.exe, argv: snap.argv, pid: 0, procStart: 0,
                           adapter: snap.adapter, adapterState: snap.adapterState)
        case .journalLive:
            guard let live else { return .clear }
            return .upsert(exe: live.exe, argv: live.argv, pid: live.pid, procStart: live.procStart,
                           adapter: live.adapter, adapterState: live.state)
        }
    }

    // MARK: - Scrollback (FR-16, v0: plain text, change-detected)

    /// Every Nth 5 s tick rebuilds even clean panes: resize reflow and ⌘K
    /// change the text without bytes arriving, and the dirty flag cannot see
    /// them. 12 ticks = once a minute, bounded cost.
    private static let scrollbackSafetyEvery = 12
    private var scrollbackTick = 0
    /// Probe seam: how many panes the LAST saveScrollback call rebuilt text
    /// for (the dirty-gate leg asserts one pane's output costs one rebuild).
    private(set) var probeScrollbackBuilt = 0
    /// Probe seam: ticks left before the next safety pass (so a leg can step
    /// past it and measure a plain dirty-gated tick).
    var probeTicksUntilSafetyPass: Int {
        Self.scrollbackSafetyEvery - scrollbackTick % Self.scrollbackSafetyEvery
    }

    func saveScrollback(force: Bool) {
        guard force || !app.isTerminating else { return }
        scrollbackTick &+= 1
        let safetyPass = force || scrollbackTick % Self.scrollbackSafetyEvery == 0
        probeScrollbackBuilt = 0
        var livePaneIds = Set<String>()
        // app.controllers: hidden workspaces' scrollback keeps flushing (FR-59).
        for controller in app.controllers {
            for pane in controller.allPanes() {
                livePaneIds.insert(pane.paneId)
                // Founder memory spike 2026-09-21: building the text is the
                // expensive part (every line translated, then hashed). Skip
                // panes that saw no bytes since the last capture.
                guard safetyPass || pane.scrollbackDirty else { continue }
                pane.markScrollbackCaptured()
                probeScrollbackBuilt += 1
                let text = pane.scrollbackText(maxLines: scrollbackLines)
                let hash = text.hashValue
                if !force && lastScrollbackHash[pane.paneId] == hash { continue }
                let url = scrollbackURL(for: pane.paneId)
                let paneId = pane.paneId
                store.onWriter { [weak self, weak pane] in
                    do {
                        try text.write(to: url, atomically: true, encoding: .utf8)
                        try? FileManager.default.setAttributes(
                            [.posixPermissions: 0o600], ofItemAtPath: url.path)
                        // Change-detection hash advances only after the bytes
                        // actually landed — a failed write retries next tick.
                        DispatchQueue.main.async {
                            self?.lastScrollbackHash[paneId] = hash
                        }
                    } catch {
                        DispatchQueue.main.async {
                            // Re-arm the dirty gate so the retry is not
                            // deferred to the next safety pass.
                            pane?.markScrollbackDirty()
                            guard let self, !self.loggedScrollbackWriteFailure else { return }
                            self.loggedScrollbackWriteFailure = true
                            NSLog("memterm: scrollback write failed (%@) — capture degraded",
                                  error.localizedDescription)
                        }
                    }
                }
            }
        }
        // Closed panes never come back: drop their change-detection entries.
        lastScrollbackHash = lastScrollbackHash.filter { livePaneIds.contains($0.key) }
    }

    // MARK: - Archive on close (founder-amended FR-56, schema v6)

    /// Freshens the closing panes' scrollback files (a pane can close between
    /// 5 s ticks; the buffer is still readable after terminate) so the frozen
    /// scrollback.txt holds the final screen, then queues the store archive —
    /// writer-queue ordering guarantees the write lands before the move.
    private func freezeScrollback(_ panes: [PaneView]) -> [String: Int] {
        var openedAt: [String: Int] = [:]
        for pane in panes {
            openedAt[pane.paneId] = pane.openedAtEpoch
            let text = pane.scrollbackText(maxLines: scrollbackLines)
            let url = scrollbackURL(for: pane.paneId)
            store.onWriter {
                try? text.write(to: url, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
            lastScrollbackHash[pane.paneId] = nil
        }
        return openedAt
    }

    /// FR-56 (amended): a USER tab close (or its shell exiting) archives —
    /// journal row into `sessions`, scrollback + .hist MOVED into the
    /// timeline archive, live tables cleaned exactly as the old forget did.
    /// The closed tab still never restores; its bytes are now searchable
    /// instead of gone.
    func archiveTab(tabId: String, panes: [PaneView], reason: SessionCloseReason, endingHostSessions: Bool = true) {
        // Only the person closing the tab ends its host sessions. The local
        // attach process exiting (a dropped wrapper, or the remote shell
        // already gone) never asks the host to kill anything.
        if endingHostSessions, reason == .userClose { app.endHostSessions(panes) }
        let openedAt = freezeScrollback(panes)
        store.archiveTabs([tabId], closeReason: reason, scrollbackDir: scrollbackDir,
                          historyDir: historyDir, archiveDir: archiveDir,
                          openedAt: openedAt)
        app.extensionRuntime?.emit(.archiveChanged)
    }

    /// FR-56 (amended) for a pane closed inside a still-open tab.
    func archivePane(_ pane: PaneView, reason: SessionCloseReason) {
        if reason == .userClose { app.endHostSessions([pane]) }
        let openedAt = freezeScrollback([pane])
        store.archivePanes([pane.paneId], closeReason: reason,
                           scrollbackDir: scrollbackDir, historyDir: historyDir,
                           archiveDir: archiveDir, openedAt: openedAt)
        app.extensionRuntime?.emit(.archiveChanged)
    }

    // MARK: - Forget (FR-57: EXPLICIT gestures stay TRUE deletion — archive included)

    /// FR-57 "Forget Pane Memory": rows + scrollback + shell-history files +
    /// any ARCHIVED sessions of this pane go now. For an open pane the next
    /// capture tick starts a fresh trail (the hash reset forces the rewrite
    /// through; the zsh hook recreates the .hist on the next command).
    func forgetPane(_ paneId: String) {
        dropRestoredMemory(paneIds: [paneId])
        store.forgetPanes([paneId], scrollbackDir: scrollbackDir, historyDir: historyDir,
                          archiveDir: archiveDir)
        lastScrollbackHash[paneId] = nil
        app.extensionRuntime?.emit(.archiveChanged)
    }

    /// FR-57 "Forget Tab Memory": the tab's rows, its panes, their snapshots,
    /// their scrollback + history files, and the tab's archived sessions.
    func forgetTab(tabId: String, paneIds: [String]) {
        dropRestoredMemory(paneIds: Set(paneIds))
        store.forgetTabs([tabId], scrollbackDir: scrollbackDir, historyDir: historyDir,
                         archiveDir: archiveDir)
        for paneId in paneIds { lastScrollbackHash[paneId] = nil }
        app.extensionRuntime?.emit(.archiveChanged)
    }

    /// FR-57: a Forget must not be undone by the next capture tick — open
    /// panes drop what they carried from restore (RestoredCarry) and their
    /// armed ⌘R offer. `nil` = every open pane (Forget Everything).
    func dropRestoredMemory(paneIds: Set<String>?) {
        for controller in app.controllers {
            for pane in controller.allPanes() where paneIds?.contains(pane.paneId) ?? true {
                pane.restoredCarry = RestoredCarry()
                pane.pendingResumeCommand = nil
            }
        }
    }

    /// Per-card Forget (timeline / kit requestForget): one archived session,
    /// TRUE-deleted.
    func forgetArchivedSession(_ id: Int64) {
        store.deleteArchivedSession(id: id, archiveDir: archiveDir)
        app.extensionRuntime?.emit(.archiveChanged)
    }

    /// FR-45/57 "Forget Everything" step 1: stop the capture timers and drain
    /// queued writes so the caller can release this engine and purge the state
    /// dir with no writer racing the deletes.
    func shutdown() {
        pollTimer?.invalidate()
        pollTimer = nil
        scrollbackTimer?.invalidate()
        scrollbackTimer = nil
        topologyDebounce?.cancel()
        frameDebounce?.cancel()
        store.barrier()
    }

    func scrollbackURL(for paneId: String) -> URL {
        ScrollbackText.fileURL(dir: scrollbackDir, paneId: paneId)
    }

    func loadScrollback(for paneId: String) -> String? {
        try? String(contentsOf: scrollbackURL(for: paneId), encoding: .utf8)
    }

    // MARK: - Flush (quit / poweroff)

    /// Call BEFORE isTerminating is set: windows must still be open so the
    /// final topology snapshot captures them, not their teardown.
    func flushSync() {
        pollNow()
        store.saveTopology(snapshotTopology(), groups: Array(app.tabGroups.values), forWorkspaces: app.captureScope(),
                           hosts: hostTopology())
        saveScrollback(force: true)
        // Queued after the topology rewrite on the writer queue, so the sweep
        // sees the final pane set (user-closed panes' bytes were already
        // MOVED to the archive at close — the sweep collects only strays).
        store.purgeOrphanScrollback(dir: scrollbackDir, historyDir: historyDir,
                                    archiveDir: archiveDir)
        store.barrier()
    }
}
