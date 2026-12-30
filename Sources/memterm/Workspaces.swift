import AppKit
import MemtermCore

// Group G (FR-49..52, FR-59): workspace runtime — switching, park/reopen,
// forget — plus the switcher menu and the Settings-gear popup plumbing.
//
// FR-59 (founder decision 2026-08-31): SWITCHING IS NON-DESTRUCTIVE. Every
// pane's pty and process stays alive across a switch; switching back presents
// the same tab/pane objects with no restore pipeline, no "restored" divider,
// no respawn. The journal → resurrect pipeline runs ONLY when the processes
// are actually gone: app launch, and reopening a PARKED workspace. Park stays
// the explicit destructive-but-remembered gesture (capture + close windows +
// keep rows).
//
// CUSTOM-TAB-CHROME (stage 2): switching is a TAB-SET SWAP. In the common
// case the window the user is looking at never moves or hides — the visible
// host swaps the incoming workspace's tab group into its strip + content IN
// PLACE (same NSWindow, same frame — the founder's in-place presentation is
// the primitive now, not an adopted-frame special case), and the incoming
// group's former hidden host becomes the hidden holder of the outgoing group.
// Slots beyond the overlap show or hide whole (plain) hosts. Hidden hosts
// keep their tabs, order, and selection as first-class model state — capture
// reads them via captureGroups over hosts; the native-tab era's hiddenLayouts
// bookkeeping is gone (orderOut of a plain window dissolves nothing).

extension MemtermAppDelegate {

    /// The 6 preset chip colors (FR-50 recolor).
    static let workspaceColorPresets: [(name: String, hex: String)] = [
        ("Graphite", "#8e8e93"),
        ("Blue", "#0a84ff"),
        ("Green", "#28c840"),
        ("Yellow", "#febc2e"),
        ("Red", "#ff5f57"),
        ("Purple", "#bf5af2"),
    ]

    // MARK: - Core operations

    /// FR-59: switch = tab-set swap. The outgoing workspace is captured
    /// (scoped save); controllers stay in `controllers`, ptys and child
    /// processes untouched, capture keeps polling them. A target with LIVE
    /// tabs (hidden holders) is swapped into the visible hosts in place —
    /// same NSWindow the user is looking at, same frame, no window movement,
    /// ever. ONLY a target with no live tabs (parked, or never materialized
    /// this session) goes through the journal → resurrect pipeline (which
    /// builds fresh hosts; its primary adopts the key frame). Switching to a
    /// parked workspace reopens (unparks) it.
    func switchToWorkspace(_ id: String) {
        guard let engine = memory else { return }
        let panelWasDown = dropdown.isShowing
        let workspaces = engine.store.listWorkspaces()
        guard let target = workspaces.first(where: { $0.id == id }) else { return }
        // In its own window: just bring that window forward.
        if let own = hosts.first(where: { $0.ownWindow && $0.workspaceId == id }) {
            own.focusWindow()
            if !navigatingTabHistory, let shown = own.selectedTab { tabHistory.visit(shown.tabId) }
            return
        }
        guard id != activeWorkspaceId else {
            focusWindows(ofWorkspace: id)
            return
        }
        // FR-67: a real switch clears every strip's multi-selection, paired
        // or not (an outgoing window hidden whole must not come back
        // selected).
        for host in hosts { host.tabStrip.clearSelection() }
        // Capture the outgoing workspace while its tabs are still presented.
        engine.flushSync()
        if target.isParked {
            engine.store.setWorkspaceParked(id, parked: false)  // reopen
        }
        let outgoingId = activeWorkspaceId
        // Quake style on: no window-level crossfade (spec §7) — it overlaps
        // the outgoing and incoming windows on screen. In-window fades of a
        // swap are unaffected (same window).
        let fade = switchFadeEnabled && !isDropdownMode
        isSwitchingWorkspaces = true
        // Slot order: the KEY host first — the in-place presentation swaps
        // the incoming primary group into the window the user is looking at.
        // With quake style on that window IS the panel (spec §7), so a swap
        // keeps the panel and simply shows the other workspace's tabs in it.
        var outgoing = hosts.filter { $0.workspaceId == outgoingId && !$0.ownWindow }
        if let keyWindow = NSApp.keyWindow ?? NSApp.mainWindow
            ?? lastFocusedHost?.window,
           let keyIndex = outgoing.firstIndex(where: { $0.window === keyWindow }),
           keyIndex != 0 {
            outgoing.swapAt(0, keyIndex)
        }
        let incoming = hosts.filter { $0.workspaceId == id && !$0.ownWindow }
        if !incoming.isEmpty {
            swapTabSets(incoming: incoming, outgoing: outgoing, fade: fade)
        } else if controllers.contains(where: { $0.workspaceId == id }) {
            // Live tabs with no host (mid re-homing): open a fresh window
            // for the workspace and hide the outgoing windows like the
            // resurrect path does.
            let adoptFrame = outgoing.first?.restingFrame
            // Quake style on: the outgoing window leaves the screen BEFORE
            // anything incoming appears — never two at once (spec §7).
            if isDropdownMode { for host in outgoing { host.orderOutReleasingSurfaces() } }
            let fresh = openNewWindow(in: id)
            if let adoptFrame { fresh.window?.setFrame(adoptFrame, display: true) }
            for host in outgoing { host.orderOutReleasingSurfaces() }
        } else {
            // Resurrect path: no live tabs for this workspace exist — journal
            // rows become fresh tab models in fresh hosts; the primary host
            // adopts the outgoing key frame so the switch still presents in
            // place. The outgoing hosts hide whole (plain windows — nothing
            // dissolves; their tabs, order, and selection stay first-class).
            // The RESTING frame: a panel's geometry is not a window's (§7).
            let adoptFrame = outgoing.first?.restingFrame
            // Quake style on: hide the outgoing window first; restoreWindows
            // then leaves the incoming windows hidden for dropdown.show().
            if isDropdownMode { for host in outgoing { host.orderOutReleasingSurfaces() } }
            fadeInPending = fade
            let restored = engine.store.loadState(workspaceId: id)
            if restored.isEmpty {
                let fresh = openNewWindow(in: id)
                if let adoptFrame { fresh.window?.setFrame(adoptFrame, display: true) }
                if fade { fresh.window?.alphaValue = 0 }
            } else {
                restoreWindows(restored, workspaceId: id, adoptingFrame: adoptFrame)
            }
            fadeInPending = false
            crossfadeInResurrected(incomingId: id, outgoingId: outgoingId,
                                   outgoing: outgoing, fade: fade)
        }
        isSwitchingWorkspaces = false
        // The outgoing workspace stays materialized: its tabs are live
        // (hidden), so its topology keeps being captured in scope.
        materializedWorkspaceIds.insert(id)
        activeWorkspaceId = id
        // Back/Forward: the tab this switch shows is the visit, once (a new
        // workspace's window is built hidden, so its own selection was not;
        // the outgoing set's hidden reselection never is).
        if !navigatingTabHistory, let shown = primaryHost(ofWorkspace: id)?.selectedTab {
            tabHistory.visit(shown.tabId)
        }
        workspaceMRU.removeAll { $0 == outgoingId }
        workspaceMRU.insert(outgoingId, at: 0)
        // Founder UX: switching to a workspace sees its output — the chip's
        // activity mark (pulse/unseen ring) clears now.
        workspaceActivitySeen(id)
        engine.store.setMeta("active_workspace_id", id)
        rebuildWorkspaceMenu()
        engine.scheduleTopologySave()
        // Quake style on: the incoming workspace's window is the panel, down.
        dropdown.activeWorkspaceChanged(panelWasDown: panelWasDown)
    }

    /// The FR-59 swap: slot-matched over the two workspaces' ordered host
    /// lists. A slot occupied on both sides swaps IN PLACE — the visible host
    /// keeps its window and frame and swaps the incoming group into its
    /// strip + content (in-window crossfade under the snapshot overlay); the
    /// incoming group's former hidden host becomes the hidden holder of the
    /// outgoing group. An incoming group beyond the overlap shows its own
    /// host at its existing frame; an outgoing host beyond the overlap orders
    /// out whole. Frames are trivially stable: no window ever moves.
    private func swapTabSets(incoming: [WindowHostController],
                             outgoing: [WindowHostController], fade: Bool) {
        let pairs = min(incoming.count, outgoing.count)
        for slot in 0..<pairs {
            let visible = outgoing[slot]
            let holder = incoming[slot]
            let incomingTabs = holder.tabs
            let incomingSelected = holder.selectedTab
            let outgoingTabs = visible.tabs
            let outgoingSelected = visible.selectedTab
            if fade { visible.beginContentCrossfade() }
            visible.setTabs(incomingTabs, selecting: incomingSelected)
            holder.setTabs(outgoingTabs, selecting: outgoingSelected)
            // The holder stays (or goes) hidden — and gives its drawables
            // back on the way (it is normally hidden already, in which case
            // releasing is the no-op its content view's state says it is).
            holder.orderOutReleasingSurfaces()
        }
        // Incoming groups beyond the overlap: show their hosts as-is —
        // except with quake style on, where the panel is the one window and
        // extras stay hidden holders (spec §7).
        if incoming.count > outgoing.count, !isDropdownMode {
            for host in incoming[outgoing.count...] {
                guard let window = host.window else { continue }
                host.restoreGPUSurfaces()
                if fade { window.alphaValue = 0 }
                window.orderFront(nil)
            }
        }
        // Outgoing hosts beyond the overlap: hide whole, after the fade.
        let extraOutgoing = outgoing.count > incoming.count
            ? Array(outgoing[incoming.count...]) : []
        if fade {
            let shownExtras = incoming.count > outgoing.count
                ? Array(incoming[outgoing.count...]) : []
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                for host in shownExtras { host.window?.animator().alphaValue = 1 }
                for host in extraOutgoing { host.window?.animator().alphaValue = 0 }
            }, completionHandler: { [weak self] in
                guard let self else { return }
                for host in extraOutgoing {
                    // Re-switch during the fade: hide only what is still not
                    // the active workspace's (the swap may have re-homed it).
                    if host.workspaceId != self.activeWorkspaceId {
                        host.orderOutReleasingSurfaces()
                    }
                    host.window?.alphaValue = 1
                }
            })
        } else {
            for host in extraOutgoing { host.orderOutReleasingSurfaces() }
        }
        (outgoing.first ?? incoming.first)?.focusWindow()
    }

    /// Resurrect-path presentation: the freshly built hosts rise from alpha 0
    /// (fadeInPending) over the still-visible outgoing windows, which hide
    /// after the fade — alphas restored while hidden. orderOut fires no
    /// delegate events, so nothing here needs the isSwitchingWorkspaces guard
    /// once the fade ends.
    private func crossfadeInResurrected(incomingId: String, outgoingId: String,
                                        outgoing: [WindowHostController], fade: Bool) {
        guard fade else {
            for host in outgoing { host.orderOutReleasingSurfaces() }
            return
        }
        let incomingWindows = hosts.filter { $0.workspaceId == incomingId }
            .compactMap(\.window)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            incomingWindows.forEach { $0.animator().alphaValue = 1 }
            outgoing.forEach { $0.window?.animator().alphaValue = 0 }
        }, completionHandler: { [weak self] in
            guard let self else { return }
            for host in outgoing {
                // Re-switch during the fade: leave the now-active alone.
                if host.workspaceId != self.activeWorkspaceId {
                    host.orderOutReleasingSurfaces()
                }
                host.window?.alphaValue = 1
            }
        })
    }

    /// Founder-amended 2026-09-10 (supersedes the stage-2 auto-remove):
    /// closing the LAST tab of a non-Default workspace PARKS the now-empty
    /// workspace — chip kept as "(parked)", name and color kept, reopenable;
    /// nothing is deleted. The stage-2 rule deleted the workspace outright,
    /// and the red close button (which closes every tab in a window) turned
    /// "close a few windows" into six deleted workspaces in twenty seconds
    /// (archive evidence, 2026-09-09 22:48). FR-56: only an EXPLICIT Forget
    /// deletes. Called from the tab teardown path for USER closes only —
    /// quit, park, forget, and a shell dying on its own never park.
    func workspaceEmptiedByUserClose(_ workspaceId: String) {
        guard workspaceId != StateStore.defaultWorkspaceId,
              let engine = memory,
              !controllers.contains(where: { $0.workspaceId == workspaceId }),
              let row = engine.store.listWorkspaces().first(where: { $0.id == workspaceId }),
              !row.isParked else { return }
        engine.store.setWorkspaceParked(workspaceId, parked: true)
        materializedWorkspaceIds.remove(workspaceId)
        workspaceActivityForgotten(workspaceId)
        // activeWorkspaceId may still name the parked workspace for a
        // moment: the deferred MRU surfacing (activeWorkspaceWindowClosed)
        // switches away, and the launch path's active-workspace fallback
        // covers a quit in between.
        rebuildWorkspaceMenu()
        refreshWorkspaceChips()
    }

    /// Park = capture, close the windows, keep every journal row (FR-51).
    /// FR-59: park stays destructive-but-remembered — parking a workspace with
    /// live processes may terminate them; that is what the explicit gesture
    /// means. (Switching away first only HIDES, so parking the active
    /// workspace must close its now-hidden windows itself.) The last open
    /// workspace can't be parked — the app always has a window.
    func parkWorkspace(_ id: String) {
        guard let engine = memory else { return }
        let workspaces = engine.store.listWorkspaces()
        guard let parking = workspaces.first(where: { $0.id == id }) else { return }
        // A Connect still in flight for a host with sessions here must not
        // wake or focus anything in this workspace (others carry on).
        let nonParked = workspaces.filter { !$0.isParked }
        if nonParked.count <= 1, nonParked.first?.id == id { return }
        // Only once the park will happen.
        var affected = Set(controllers.filter { $0.workspaceId == id }.flatMap { $0.allPanes() }
            .compactMap { $0.hostConnection?.enrollment.id ?? $0.hostSlotEnrollmentId })
        if let host = parking.hostEnrollmentId { affected.insert(host) }
        for host in affected { HostConnectCoordinator.shared.invalidate(host) }
        if id == activeWorkspaceId {
            guard let fallback = nonParked.first(where: { $0.id != id }) else { return }
            switchToWorkspace(fallback.id)  // hides this one; capture ran in the switch
        }
        if controllers.contains(where: { $0.workspaceId == id }) {
            engine.flushSync()  // capture the (possibly hidden) windows before closing
            isSwitchingWorkspaces = true
            for controller in controllers.filter({ $0.workspaceId == id }) { controller.close() }
            isSwitchingWorkspaces = false
            materializedWorkspaceIds.remove(id)
        }
        engine.store.setWorkspaceParked(id, parked: true)
        rebuildWorkspaceMenu()
    }

    /// Forget = purge journal rows AND scrollback files AND (founder-amended
    /// FR-56: an EXPLICIT Forget is true deletion) the workspace's archived
    /// sessions (FR-50/57). The last remaining workspace can't be forgotten.
    /// Like park, this closes the workspace's (possibly hidden) windows
    /// itself — switching only hides.
    func forgetWorkspace(_ id: String) {
        guard let engine = memory else { return }
        let workspaces = engine.store.listWorkspaces()
        guard workspaces.count > 1, workspaces.contains(where: { $0.id == id }) else { return }
        if id == activeWorkspaceId {
            let others = workspaces.filter { $0.id != id }
            guard let fallback = others.first(where: { !$0.isParked }) ?? others.first else { return }
            switchToWorkspace(fallback.id)
        }
        if controllers.contains(where: { $0.workspaceId == id }) {
            isSwitchingWorkspaces = true
            for controller in controllers.filter({ $0.workspaceId == id }) { controller.close() }
            isSwitchingWorkspaces = false
        }
        engine.store.forgetWorkspace(id, scrollbackDir: engine.scrollbackDir,
                                     historyDir: engine.historyDir,
                                     archiveDir: engine.archiveDir)
        engine.store.barrier()
        materializedWorkspaceIds.remove(id)
        workspaceActivityForgotten(id)
        rebuildWorkspaceMenu()
        extensionRuntime?.emit(.archiveChanged)
    }

    @discardableResult
    func createWorkspace(named name: String, hostEnrollmentId: String? = nil) -> String? {
        guard let store = memory?.store else { return nil }
        // Founder polish (2026-09-01): a new workspace gets a RANDOM color,
        // drawn from the presets no existing workspace is using — only when
        // all six are taken does the draw fall back to the full list. The
        // candidate math is the pure MemtermCore.WorkspaceColorPick seam
        // (unit-tested); the random draw itself is free app-layer randomness.
        let presets = Self.workspaceColorPresets.map(\.hex)
        let used = store.listWorkspaces().map(\.color)
        let color = WorkspaceColorPick.candidates(presets: presets, used: used)
            .randomElement() ?? "#8e8e93"
        let id = store.createWorkspace(name: name, color: color, hostEnrollmentId: hostEnrollmentId)
        rebuildWorkspaceMenu()
        return id
    }

    func focusWindows(ofWorkspace id: String) {
        // Quake style on: the panel is the workspace's one window; never
        // bring a hidden secondary window forward (spec §7).
        if isDropdownMode, id == activeWorkspaceId {
            dropdown.show()
            return
        }
        hosts.first { $0.workspaceId == id }?.focusWindow()
    }

    /// FR-58: reassigns a live tab to another workspace, then FOLLOWS the tab
    /// (switches to the target) so the FR-59 invariant — exactly the active
    /// workspace's windows are visible — holds. The next scoped topology save
    /// rewrites both workspaces' rows (old without this tab, new with it; both
    /// are in captureScope via materializedWorkspaceIds / the controllers
    /// list). Moving a tab into a parked workspace reopens it.
    /// Whether every one of these tabs may move to that workspace (a host's
    /// workspace holds only that host's sessions).
    func canMoveTabs(_ tabs: [TerminalWindowController], toWorkspace id: String) -> Bool {
        guard let target = memory?.store.listWorkspaces().first(where: { $0.id == id }) else { return false }
        guard let host = target.hostEnrollmentId else { return true }
        return tabs.allSatisfy { $0.allPanes().allSatisfy { $0.hostConnection?.enrollment.id == host } }
    }

    func moveTab(_ controller: TerminalWindowController, toWorkspace id: String) {
        guard controller.workspaceId != id, let engine = memory,
              let target = engine.store.listWorkspaces().first(where: { $0.id == id })
        else { return }
        // A host's workspace holds only that host's sessions (Hosts sidebar).
        if let host = target.hostEnrollmentId,
           !controller.allPanes().allSatisfy({ $0.hostConnection?.enrollment.id == host }) {
            NSSound.beep()
            let alert = NSAlert()
            alert.messageText = "This tab can't move there"
            alert.informativeText = "That workspace is on a host, so it only holds sessions on that host."
            alert.runModal()
            return
        }
        // FR-66: a moved shell leaves its workspace's mailbox and stays
        // unenrolled until a new spawn.
        for pane in controller.allPanes() { agentMail.revoke(paneId: pane.paneId) }
        if target.isParked { engine.store.setWorkspaceParked(id, parked: false) }
        // The scoped topology save that follows rewrites ALL of the target
        // workspace's rows from live windows — so a target with journal rows
        // but no windows (parked this session) must be materialized through
        // the standard restore pipeline FIRST, or the save would erase its
        // stored tabs, a forget the user never asked for (FR-51: park keeps
        // every journal row; FR-56: only a user gesture forgets). A target
        // with HIDDEN live windows needs nothing: its windows are live and in
        // capture scope already (FR-59).
        if !controllers.contains(where: { $0.workspaceId == id }) {
            let stored = engine.store.loadState(workspaceId: id)
            if !stored.isEmpty {
                restoreWindows(stored, workspaceId: id)
            }
        }
        // Re-home the TabController: detach from its current host (an emptied
        // host closes its window — no teardown, the tab just moved) and join
        // the target workspace's host, or a fresh one.
        controller.tabGroupId = nil   // FR-67: leaves its group
        controller.host?.detach(controller)
        controller.setWorkspace(id)
        if let target = hosts.first(where: { $0.workspaceId == id }) {
            target.attach(controller, select: true)
        } else {
            let fresh = makeHost(frame: nil)
            fresh.attach(controller, select: true)
            fresh.showWindow(nil)
        }
        materializedWorkspaceIds.insert(id)
        rebuildWorkspaceMenu()
        engine.scheduleTopologySave()
        // Follow the tab: the target becomes the visible workspace. (If the
        // old workspace lost its last tab it simply hides with zero windows.)
        if id != activeWorkspaceId {
            switchToWorkspace(id)
        } else {
            controller.host?.focusWindow()
        }
    }

    // MARK: - Menu actions

    @objc func switchWorkspaceItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        switchToWorkspace(id)
    }

    @objc func newWorkspaceAction(_ sender: Any?) {
        let count = memory?.store.listWorkspaces().count ?? 0
        promptForText(title: "New Workspace",
                      message: "Name the new workspace:",
                      initial: "Workspace \(count + 1)", verb: "Create") { [weak self] name in
            guard let self, let id = self.createWorkspace(named: name) else { return }
            self.switchToWorkspace(id)
        }
    }

    @objc func renameWorkspaceAction(_ sender: Any?) {
        guard let store = memory?.store,
              let workspace = store.listWorkspaces().first(where: { $0.id == activeWorkspaceId })
        else { return }
        promptForText(title: "Rename Workspace",
                      message: "New name for “\(workspace.name)”:",
                      initial: workspace.name, verb: "Rename") { [weak self] name in
            guard let self else { return }
            self.memory?.store.renameWorkspace(workspace.id, name: name)
            self.rebuildWorkspaceMenu()
        }
    }

    @objc func recolorWorkspaceItem(_ sender: NSMenuItem) {
        guard let hex = sender.representedObject as? String else { return }
        memory?.store.recolorWorkspace(activeWorkspaceId, color: hex)
        rebuildWorkspaceMenu()
    }

    @objc func parkActiveWorkspaceAction(_ sender: Any?) {
        parkWorkspace(activeWorkspaceId)
    }

    /// FR-50: deleting offers "park" vs "forget".
    @objc func deleteWorkspaceAction(_ sender: Any?) {
        confirmDeleteWorkspace(activeWorkspaceId)
    }

    /// Council #1: a window sheet (never a screen-centered runModal), with a
    /// title that agrees with its buttons — the choice IS park vs forget, so
    /// the title asks exactly that — and destructive styling on Forget.
    /// Choosing a workspace under Parked (founder ask 2026-10-02: "clicking
    /// on one should bring up a question to restore, close etc").
    ///
    /// Deliberately NOT `confirmDeleteWorkspace`: that one offers Park, which
    /// is meaningless for a workspace that is already parked. The verbs here
    /// are the two things that can still happen to it, and "Forget" is the
    /// word this app already uses for permanent deletion — including the
    /// scrollback files — so it keeps that meaning rather than inventing a
    /// gentler-sounding synonym for the destructive option.
    func confirmParkedWorkspace(_ id: String) {
        guard let store = memory?.store,
              let workspace = store.listWorkspaces().first(where: { $0.id == id }),
              let window = keyHost()?.window
        else { return }
        let alert = NSAlert()
        alert.messageText = "Restore “\(workspace.name)”?"
        alert.informativeText = """
            Restore brings back its tabs, layout, and scrollback and switches \
            to it. Forget removes them permanently, including the scrollback \
            files on disk.
            """
        alert.addButton(withTitle: "Restore")
        let forget = alert.addButton(withTitle: "Forget")
        forget.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            switch response {
            // Switching to a parked workspace is what un-parks it; that path
            // already materializes its stored windows.
            case .alertFirstButtonReturn: self.switchToWorkspace(workspace.id)
            case .alertSecondButtonReturn: self.forgetWorkspace(workspace.id)
            default: break
            }
        }
    }

    func confirmDeleteWorkspace(_ id: String) {
        guard let store = memory?.store,
              let workspace = store.listWorkspaces().first(where: { $0.id == id }),
              let window = keyHost()?.window
        else { return }
        let alert = NSAlert()
        alert.messageText = "Park or forget “\(workspace.name)”?"
        alert.informativeText = """
            Park keeps its tabs, layout, and scrollback in the journal so it can \
            be reopened later. Forget removes them permanently, including the \
            scrollback files on disk.
            """
        alert.addButton(withTitle: "Park")
        let forget = alert.addButton(withTitle: "Forget")
        forget.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn: self.parkWorkspace(workspace.id)
            case .alertSecondButtonReturn: self.forgetWorkspace(workspace.id)
            default: break
            }
        }
    }

    @objc func nextWorkspace(_ sender: Any?) { cycleWorkspace(by: 1) }
    @objc func previousWorkspace(_ sender: Any?) { cycleWorkspace(by: -1) }

    /// ⌃⌘←/→ cycle among the OPEN (non-parked) workspaces; parked ones are
    /// reopened deliberately from the switcher, never by cycling into them.
    private func cycleWorkspace(by offset: Int) {
        guard let store = memory?.store else { return }
        let open = store.listWorkspaces().filter { !$0.isParked }
        guard open.count > 1,
              let current = open.firstIndex(where: { $0.id == activeWorkspaceId }) else { return }
        let next = (current + offset + open.count) % open.count
        switchToWorkspace(open[next].id)
    }

    // MARK: - Tabs (FR-52: ⌘1–⌘8 tab N, ⌘9 last tab)

    @objc func selectTab(_ sender: NSMenuItem) {
        guard let host = keyHost() else { return }
        let index = sender.tag == 9 ? host.tabs.count - 1 : sender.tag - 1
        host.selectTab(at: index)
    }

    // MARK: - Switcher menu

    /// Rebuilds the Shell ▸ Workspace submenu in place (its ⌃⌘n / ⌃⌘arrow key
    /// equivalents must exist in the menu bar to fire) and refreshes chips.
    func rebuildWorkspaceMenu() {
        populateWorkspaceMenu(workspaceMenu)
        refreshWorkspaceChips()
    }

    /// A fresh copy for the Settings gear's right-click popup (an NSMenu
    /// can't be shown in two places at once).
    func makeWorkspacePopUpMenu() -> NSMenu {
        let menu = NSMenu(title: "Workspace")
        populateWorkspaceMenu(menu)
        return menu
    }

    /// FR-58: the Workspace submenu of the pane context menu — the full
    /// switcher (switch-to items, New/Rename/Color, Park, Delete…) plus the
    /// tab-scoped items: "New Workspace from Tab…" and "Move Tab to
    /// Workspace ▸". Creating a workspace is reachable by right-click alone.
    func makeWorkspaceContextMenu(for controller: TerminalWindowController) -> NSMenu {
        let menu = NSMenu(title: "Workspace")
        populateWorkspaceMenu(menu)
        menu.addItem(.separator())

        let newFromTab = NSMenuItem(title: "New Workspace from Tab…",
                                    action: #selector(newWorkspaceFromTabItem(_:)),
                                    keyEquivalent: "")
        newFromTab.target = self
        newFromTab.representedObject = MoveTabRequest(controller: controller, workspaceId: nil)
        menu.addItem(newFromTab)

        let moveItem = NSMenuItem(title: "Move Tab to Workspace", action: nil, keyEquivalent: "")
        moveItem.submenu = makeMoveTabSubmenu(for: controller)
        menu.addItem(moveItem)
        return menu
    }

    /// "Move Tab to Workspace ▸" submenu — shared between the pane context
    /// menu (FR-58) and the tab-strip right-click menu (founder UX stage).
    func makeMoveTabSubmenu(for controller: TerminalWindowController) -> NSMenu {
        let moveMenu = NSMenu(title: "Move Tab to Workspace")
        if let store = memory?.store {
            for workspace in store.listWorkspaces() {
                let isCurrent = workspace.id == controller.workspaceId
                let item = NSMenuItem(
                    title: workspace.isParked ? "\(workspace.name) — parked" : workspace.name,
                    // The tab's own workspace is shown checked and inert.
                    action: isCurrent ? nil : #selector(moveTabToWorkspaceItem(_:)),
                    keyEquivalent: "")
                item.target = isCurrent ? nil : self
                item.image = Self.chipImage(hex: workspace.color)
                item.state = isCurrent ? .on : .off
                item.representedObject = MoveTabRequest(controller: controller,
                                                        workspaceId: workspace.id)
                moveMenu.addItem(item)
            }
        }
        return moveMenu
    }

    // MARK: - Workspace-bar chip menu (founder UX: right-click a chip)

    /// The per-workspace menu the bar chips pop on right-click: Rename
    /// (inline, in the bar), Color ▸, Park / Reopen, Delete…. Unlike the
    /// switcher menu these target the CLICKED workspace, not the active one.
    @objc func connectHostItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let enrollment = memory?.store.hostEnrollments().first(where: { $0.id == id }) else { return }
        connectHost(enrollment)
    }

    func makeWorkspaceChipMenu(for id: String) -> NSMenu? {
        guard let store = memory?.store,
              let workspace = store.listWorkspaces().first(where: { $0.id == id })
        else { return nil }
        let menu = NSMenu(title: workspace.name)

        func add(_ title: String, _ action: Selector, represented: Any) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = represented
            menu.addItem(item)
        }
        // Top bar has no host headers: a host workspace's chip connects it.
        if let host = workspace.hostEnrollmentId,
           let enrollment = store.hostEnrollments().first(where: { $0.id == host }) {
            add("Connect to \(enrollment.label)", #selector(connectHostItem(_:)), represented: host)
            menu.addItem(.separator())
        }
        if !isDropdownMode {
            if hosts.contains(where: { $0.ownWindow && $0.workspaceId == id }) {
                add("Move Back to Main Window", #selector(returnWorkspaceToMainWindowItem(_:)), represented: id)
            } else {
                add("Open in New Window", #selector(openWorkspaceInNewWindowItem(_:)), represented: id)
            }
        }
        add("Rename", #selector(chipRenameWorkspaceItem(_:)), represented: id)

        let colorItem = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
        let colorMenu = NSMenu(title: "Color")
        for preset in Self.workspaceColorPresets {
            let item = NSMenuItem(title: preset.name,
                                  action: #selector(recolorWorkspaceTargetItem(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = WorkspaceColorRequest(workspaceId: id, color: preset.hex)
            item.image = Self.chipImage(hex: preset.hex)
            item.state = preset.hex == workspace.color ? .on : .off
            colorMenu.addItem(item)
        }
        colorItem.submenu = colorMenu
        menu.addItem(colorItem)
        menu.addItem(.separator())

        if workspace.isParked {
            add("Reopen", #selector(reopenWorkspaceItem(_:)), represented: id)
        } else {
            let canPark = store.listWorkspaces().filter { !$0.isParked }.count > 1
            let item = NSMenuItem(title: "Park", action: canPark
                                  ? #selector(parkWorkspaceItem(_:)) : nil, keyEquivalent: "")
            item.target = canPark ? self : nil
            item.representedObject = id
            menu.addItem(item)
        }
        let canDelete = store.listWorkspaces().count > 1
        let delete = NSMenuItem(title: "Delete…", action: canDelete
                                ? #selector(deleteWorkspaceItem(_:)) : nil, keyEquivalent: "")
        delete.target = canDelete ? self : nil
        delete.representedObject = id
        menu.addItem(delete)
        return menu
    }

    @objc func chipRenameWorkspaceItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        keyHost()?.beginWorkspaceRename(id)
    }

    @objc func recolorWorkspaceTargetItem(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? WorkspaceColorRequest else { return }
        memory?.store.recolorWorkspace(request.workspaceId, color: request.color)
        rebuildWorkspaceMenu()
    }

    @objc func parkWorkspaceItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        parkWorkspace(id)
    }

    @objc func parkedWorkspaceItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        confirmParkedWorkspace(id)
    }

    @objc func reopenWorkspaceItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        switchToWorkspace(id)  // switching to a parked workspace reopens it
    }

    @objc func deleteWorkspaceItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        confirmDeleteWorkspace(id)
    }

    @objc func newWorkspaceFromTabItem(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? MoveTabRequest,
              let controller = request.controller else { return }
        newWorkspace(fromTab: controller)
    }

    /// Asks for a name, creates the workspace and moves the tab into it (the
    /// tab menu item, and a tab dropped on the bare workspace bar).
    func newWorkspace(fromTab controller: TerminalWindowController) {
        newWorkspace(fromTabs: [controller])
    }

    /// FR-67: a multi-tab drag onto empty bar space moves every dragged tab
    /// into the new workspace behind one prompt.
    func newWorkspace(fromTabs tabs: [TerminalWindowController]) {
        guard !tabs.isEmpty else { return }
        let count = memory?.store.listWorkspaces().count ?? 0
        let title = tabs.count == 1 ? "New Workspace from Tab" : "New Workspace from \(tabs.count) Tabs"
        promptForText(title: title,
                      message: "Name the new workspace:",
                      initial: "Workspace \(count + 1)", verb: "Create") { [weak self] name in
            guard let self, let id = self.createWorkspace(named: name) else { return }
            for tab in tabs { self.moveTab(tab, toWorkspace: id) }
        }
    }

    @objc func moveTabToWorkspaceItem(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? MoveTabRequest,
              let controller = request.controller,
              let workspaceId = request.workspaceId else { return }
        moveTab(controller, toWorkspace: workspaceId)
    }

    private func populateWorkspaceMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let store = memory?.store else { return }
        let list = store.listWorkspaces()

        // The numbered list is the OPEN workspaces: the same set the bar
        // shows. Parked ones moved to their own section below (founder ask
        // 2026-10-02), which also stops ⌃⌘3 meaning "reopen something I
        // parked" — every number now lands on a workspace that is already
        // there.
        for (i, workspace) in WorkspaceVisibility.barRows(list, activeId: activeWorkspaceId).enumerated() {
            let item = NSMenuItem(title: workspace.name,
                                  action: #selector(switchWorkspaceItem(_:)),
                                  keyEquivalent: i < 9 ? String(i + 1) : "")
            item.keyEquivalentModifierMask = [.control, .command]  // ⌃⌘n (FR-52)
            item.target = self
            item.representedObject = workspace.id
            item.state = workspace.id == activeWorkspaceId ? .on : .off
            item.image = Self.chipImage(hex: workspace.color)
            menu.addItem(item)
        }
        menu.addItem(.separator())

        // Parked: everything the bar no longer shows. Present but disabled
        // when there are none, so the section does not appear and disappear
        // under the pointer and a person can see that parking has somewhere
        // to put things.
        let parked = WorkspaceVisibility.parkedRows(list, activeId: activeWorkspaceId)
        let parkedItem = NSMenuItem(title: "Parked", action: nil, keyEquivalent: "")
        if parked.isEmpty {
            parkedItem.isEnabled = false
        } else {
            let parkedMenu = NSMenu(title: "Parked")
            for workspace in parked {
                let item = NSMenuItem(title: workspace.name,
                                      action: #selector(parkedWorkspaceItem(_:)),
                                      keyEquivalent: "")
                item.target = self
                item.representedObject = workspace.id
                item.image = Self.chipImage(hex: workspace.color)
                parkedMenu.addItem(item)
            }
            parkedItem.submenu = parkedMenu
        }
        menu.addItem(parkedItem)
        menu.addItem(.separator())

        let left = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        let right = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        let prev = NSMenuItem(title: "Previous Workspace",
                              action: #selector(previousWorkspace(_:)), keyEquivalent: left)
        prev.keyEquivalentModifierMask = [.control, .command]
        prev.target = self
        menu.addItem(prev)
        let next = NSMenuItem(title: "Next Workspace",
                              action: #selector(nextWorkspace(_:)), keyEquivalent: right)
        next.keyEquivalentModifierMask = [.control, .command]
        next.target = self
        menu.addItem(next)
        menu.addItem(.separator())

        func plain(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        plain("New Workspace…", #selector(newWorkspaceAction(_:)))
        plain("Rename Workspace…", #selector(renameWorkspaceAction(_:)))

        let colorItem = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
        let colorMenu = NSMenu(title: "Color")
        let activeColor = list.first { $0.id == activeWorkspaceId }?.color
        for preset in Self.workspaceColorPresets {
            let item = NSMenuItem(title: preset.name,
                                  action: #selector(recolorWorkspaceItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.hex
            item.image = Self.chipImage(hex: preset.hex)
            item.state = preset.hex == activeColor ? .on : .off
            colorMenu.addItem(item)
        }
        colorItem.submenu = colorMenu
        menu.addItem(colorItem)
        menu.addItem(.separator())

        plain("Park Workspace", #selector(parkActiveWorkspaceAction(_:)))
        plain("Delete Workspace…", #selector(deleteWorkspaceAction(_:)))
    }

    // MARK: - Chips

    /// A chip was dragged to a new place in the bar (founder ask 2026-12-07).
    func reorderWorkspaces(visibleInNewOrder: [String]) {
        guard let store = memory?.store else { return }
        let all = store.listWorkspaces().map(\.id)
        store.reorderWorkspaces(WorkspaceReorder.merge(all: all, visibleInNewOrder: visibleInNewOrder))
        rebuildWorkspaceMenu()
    }

    func refreshWorkspaceChips() {
        guard let store = memory?.store else { return }
        let list = store.listWorkspaces()
        let activity = workspaceActivityStates()
        var byId: [String: WorkspaceRow] = [:]
        for workspace in list { byId[workspace.id] = workspace }
        // `byId` stays built from the FULL list: a host whose own workspace
        // was just parked still needs its name for the gear tooltip, even
        // though that workspace no longer has a chip.
        let barRows = WorkspaceVisibility.barRows(list, activeId: activeWorkspaceId)
        // Codex review 2026-12-27: one enrollments read per refresh, shared by
        // every window's bar (each used to query it 3-4 times).
        let enrollments = store.hostEnrollments()
        for host in hosts {
            let workspace = host.workspaceId.flatMap { byId[$0] }
            host.updateGearTooltip(workspaceName: workspace?.name ?? "Workspace")
            host.updateWorkspaceBar(workspaces: barRows, activeId: activeWorkspaceId,
                                    activity: activity, hosts: enrollments)
        }
        // FR-66: rebuilt chips get their unread-mail counts back.
        if agentMail.isRunning {
            var perWorkspace: [String: Int] = [:]
            for controller in controllers { perWorkspace[controller.workspaceId, default: 0] += controller.unreadMail }
            for host in hosts { host.workspaceBar?.showMailCounts(perWorkspace) }
        }
        // Remote attach: this runs on every topology change the local chrome
        // reacts to (new tab, park, switch, rename, and — since final-review
        // Important 1 — close, via TerminalWindowController.close(pane:) and
        // MemtermAppDelegate.controllerClosed calling refreshWorkspaceChips()
        // directly), so it is the one place a remote viewer's tree can be
        // kept honest without a second set of hooks. No-op when nothing is
        // attached.
        remote.broadcastTreeChanged()
    }

    static func nsColor(hex: String) -> NSColor {
        var h = hex.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("#") { h.removeFirst() }
        guard h.count == 6, let v = Int(h, radix: 16) else { return .systemGray }
        return NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255,
                       green: CGFloat((v >> 8) & 0xff) / 255,
                       blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }

    static func chipImage(hex: String) -> NSImage {
        let size = NSSize(width: 12, height: 12)
        let image = NSImage(size: size, flipped: false) { rect in
            Self.nsColor(hex: hex).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }

    // MARK: - Name prompt (FR-50, council #1: window SHEET, field focused)

    /// The documented sheet pattern (promptRenameTab): beginSheetModal on the
    /// key window, then makeFirstResponder(field) + selectAll AFTER beginSheet
    /// — unlike runModal, which ignores initialFirstResponder for accessory
    /// views and opens with a dead, unfocused field (the founder's pet-peeve;
    /// verified keyWindow-nil live). `verb` names the commit button honestly
    /// ("Create" / "Rename", never "OK"); Enter commits, Esc cancels — both
    /// native NSAlert key equivalents. `then` runs only on commit with a
    /// non-empty trimmed name.
    func promptForText(title: String, message: String, initial: String,
                       verb: String, then: @escaping (String) -> Void) {
        guard let window = keyHost()?.window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: verb)
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = initial
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return }
            then(name)
        }
        alert.window.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }
}

/// representedObject payload for the chip-menu color items: which workspace,
/// which preset.
final class WorkspaceColorRequest: NSObject {
    let workspaceId: String
    let color: String

    init(workspaceId: String, color: String) {
        self.workspaceId = workspaceId
        self.color = color
    }
}

/// representedObject payload for the tab-scoped workspace menu items: which
/// tab, and (for move items) which destination workspace. The controller is
/// weak — a menu can outlive a closing tab.
final class MoveTabRequest: NSObject {
    weak var controller: TerminalWindowController?
    let workspaceId: String?

    init(controller: TerminalWindowController, workspaceId: String?) {
        self.controller = controller
        self.workspaceId = workspaceId
    }
}

// MARK: - Menu validation

extension MemtermAppDelegate: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        // feature/serial: the hex lens reflects and requires a serial pane.
        if item.action == #selector(toggleHexView(_:)) {
            let serial = keyController()?.currentPane() as? SerialPaneView
            item.state = serial?.hexMode == true ? .on : .off
            return serial != nil
        }
        // Council #6 menu hygiene: honest titles and honest enablement.
        if item.action == #selector(closePane(_:)) {
            // ⌘W closes the focused PANE of a split, the TAB otherwise —
            // the title says which one THIS press would do.
            item.title = (keyController()?.allPanes().count ?? 1) > 1
                ? "Close Pane" : "Close Tab"
            return keyController() != nil
        }
        if item.action == #selector(selectTab(_:)) {
            // ⌘1–⌘8 only exist for tabs that exist; ⌘9 (Last Tab) needs a
            // tab to jump to that isn't just "the only tab".
            let count = keyHost()?.tabs.count ?? 0
            return item.tag == 9 ? count > 1 : item.tag <= count
        }
        if item.action == #selector(useSelectionForFind(_:)) {
            return keyController()?.currentPane()?.hasFindableSelection == true
        }
        guard let store = memory?.store else { return true }
        switch item.action {
        case #selector(parkActiveWorkspaceAction(_:)):
            // The last open workspace stays open.
            return store.listWorkspaces().filter { !$0.isParked }.count > 1
        case #selector(deleteWorkspaceAction(_:)):
            return store.listWorkspaces().count > 1
        case #selector(nextWorkspace(_:)), #selector(previousWorkspace(_:)):
            return store.listWorkspaces().filter { !$0.isParked }.count > 1
        case #selector(moveTabToNewWindowAction(_:)):
            // Quake style on: one window only (spec 2026-10-02 §7).
            return !isDropdownMode
        case #selector(toggleDropdown(_:)):
            return isDropdownMode
        default:
            return true
        }
    }
}

// MARK: - Open in New Window (founder ask 2026-12-08)

extension MemtermAppDelegate {
    @objc func openWorkspaceInNewWindowItem(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { openWorkspaceInNewWindow(id) }
    }

    @objc func returnWorkspaceToMainWindowItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        for host in hosts where host.ownWindow && host.workspaceId == id { returnToMainWindow(host) }
    }

    /// A host's workspaces, each in its own window.
    func openHostInNewWindow(_ enrollment: HostEnrollmentRow) {
        let ids = (memory?.store.listWorkspaces() ?? [])
            .filter { $0.hostEnrollmentId == enrollment.id && !$0.isParked }.map(\.id)
        guard !ids.isEmpty else { NSSound.beep(); return }
        for id in ids { openWorkspaceInNewWindow(id) }
    }

    /// Takes workspace `id`'s live sessions (nothing restarts) out of the
    /// main window into a window of their own, kept on screen beside it.
    func openWorkspaceInNewWindow(_ id: String) {
        guard !isDropdownMode, let store = memory?.store,
              let workspace = store.listWorkspaces().first(where: { $0.id == id }) else { return }
        if let own = hosts.first(where: { $0.ownWindow && $0.workspaceId == id }) {
            own.focusWindow()
            return
        }
        let mainFrame = keyHost()?.restingFrame
        if workspace.isParked { store.setWorkspaceParked(id, parked: false) }
        // The main window moves on to another workspace first, so this one's
        // tabs are free to leave it.
        if id == activeWorkspaceId {
            // Only a workspace that can live in the main window (not one
            // already in its own window) can take over there.
            let inOwnWindows = Set(hosts.filter(\.ownWindow).compactMap(\.workspaceId))
            let others = store.listWorkspaces().filter { $0.id != id && !$0.isParked && !inOwnWindows.contains($0.id) }
            let next = workspaceMRU.first { mru in others.contains { $0.id == mru } } ?? others.first?.id
            guard let next else {
                NSSound.beep()   // nothing else to show in the main window
                return
            }
            switchToWorkspace(next)
            guard activeWorkspaceId == next else {
                NSSound.beep()
                return
            }
        }
        if !materializedWorkspaceIds.contains(id) { materializeHidden(id) }
        if !hosts.contains(where: { $0.workspaceId == id }), controllers.contains(where: { $0.workspaceId == id }) {
            // Live tabs with no window (mid re-homing): give them one.
            let tabs = controllers.filter { $0.workspaceId == id && $0.host == nil }
            let fresh = makeHost(frame: nil)
            for tab in tabs { fresh.attach(tab, select: tab === tabs.first) }
        }
        var offset: CGFloat = 32
        for host in hosts where host.workspaceId == id && !host.ownWindow {
            host.ownWindow = true
            if let mainFrame { host.window?.setFrame(mainFrame.offsetBy(dx: offset, dy: -offset), display: false) }
            offset += 32
            host.restoreGPUSurfaces()
            host.window?.alphaValue = 1
            host.showWindow(nil)
            host.focusWindow()
        }
        memory?.scheduleTopologySave()
        refreshWorkspaceChips()
    }

    /// Closing (or Move Back on) a workspace's own window: its tabs stay
    /// live and the workspace goes back to the main window's switcher.
    func returnToMainWindow(_ host: WindowHostController) {
        host.ownWindow = false
        // Hidden like any other background workspace, unless it is the one
        // the main window shows or no main window is showing at all.
        let mainShowing = hosts.contains { $0 !== host && !$0.ownWindow && $0.window?.isVisible == true }
        if host.workspaceId != activeWorkspaceId, mainShowing { host.orderOutReleasingSurfaces() }
        memory?.scheduleTopologySave()
        refreshWorkspaceChips()
    }

    /// Launch: workspaces last open in their own windows come back that way.
    func restoreOwnWindows() {
        guard !isDropdownMode, let store = memory?.store else { return }
        for workspace in store.listWorkspaces() where !workspace.isParked && workspace.id != activeWorkspaceId {
            let stored = store.loadState(workspaceId: workspace.id)
            guard stored.contains(where: \.isOwnWindow) else { continue }
            restoreWindows(stored, workspaceId: workspace.id, presenting: false)
            materializedWorkspaceIds.insert(workspace.id)
        }
    }
}
