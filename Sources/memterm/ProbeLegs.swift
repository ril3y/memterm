import AppKit
import MemtermClaudeBrowser
import MemtermCore
import MemtermExtensionKit
import MemtermRemoteKit
import MemtermTimeline
import SwiftTerm

// MEMTERM_UI_PROBE harness v2 (TESTING.md §2). Every leg from the asyncAfter
// cascade lives on as a NAMED ProbeStep — same assertions (the keep-list is
// verbatim: ObjectIdentifier identity sets, kill(pid,0), tcgetpgrp-backed
// process checks, gesture-path fidelity, journal round-trips, consent-gated
// serial restore), new scheduling and reporting. The runner owns exit: no
// leg can exit(1) silently, no partial run can read green.
//
// FOUNDER-BUG TRACEABILITY (the calibration set — which step catches which):
//   bug 1 (restored splits collapse 0x0 at launch) → "at-launch-geometry"
//     (assertPaneGeometry + assertRendered, first step of every restored/
//     observe run) + SplitLayoutTests (L2).
//   bug 2 (chips invisible at window_opacity 0.37) → "chip-contrast-rendered"
//     (+ the verify.sh config matrix incl. the founder-like config) +
//     ChromeContrastTests (L2).
//   bug 3 (close-pane blanked a restored tab) → "close-pane" run in
//     MEMTERM_PROBE_MODE=restored against the seeded restored split tab.
//   bug 4 (probe false-greens: no sentinel, fixed clocks, fresh-only
//     assumptions) → ProbeRunner's BEGIN/PASS/ABORT protocol + condition-
//     driven steps + the fresh/restored shared manifest (addStateful).
//   bug 5 (dirty/unstamped evidence) → the BEGIN line's build stamp
//     (BuildStamp) + make-app.sh dirty guard + verify.sh identity check.

extension MemtermAppDelegate {

    func runUIProbe() {
        // Belt two of two (main.swift holds the first): structurally unable
        // to touch the founder's real state (TESTING.md §2.2).
        ProbeSupport.refuseRealStateDir(prefix: "UIPROBE")
        let mode = ProbeSupport.mode
        guard ["fresh", "restored", "observe"].contains(mode) else {
            print("UIPROBE-FAIL unknown MEMTERM_PROBE_MODE=\(mode) (fresh|restored|observe)")
            exit(2)
        }
        let probe = ProbeRunner(prefix: "UIPROBE", mode: mode)
        probe.diagnostics = { [weak self] step in self?.probeFailureDump(step: step) }
        buildProbeSteps(probe, mode: mode)
        probe.run()
    }

    /// The standard failure dump (TESTING.md §2.1): tree dumps for every
    /// controller, the window list with frames, tabs debug, and a screenshot
    /// PNG under $MEMTERM_PROBE_OUT.
    private func probeFailureDump(step: String) {
        for (i, controller) in controllers.enumerated() {
            print("UIPROBE-DUMP tree[\(i)] tab=\(controller.tabId.prefix(8)) ws=\(controller.workspaceId):\n\(controller.probeTreeDump())")
        }
        for (i, window) in NSApp.windows.enumerated() {
            print("UIPROBE-DUMP window[\(i)] visible=\(window.isVisible) key=\(window.isKeyWindow) frame=\(Int(window.frame.origin.x)),\(Int(window.frame.origin.y)),\(Int(window.frame.width)),\(Int(window.frame.height)) title=\(window.title)")
        }
        if let host = keyHost() {
            print("UIPROBE-TABS-DEBUG strip_ids=\(host.tabStrip.probeTabIds()) host_tabs=\(host.tabs.map(\.tabId))")
            for (i, h) in hosts.enumerated() {
                print("UIPROBE-TABS-DEBUG host[\(i)] ws=\(h.workspaceId ?? "nil") tabs=\(h.tabs.count) visible=\(h.window?.isVisible == true)")
            }
        }
        if let path = probeScreenshot(keyHost()?.window?.contentView, name: step) {
            print("UIPROBE-DUMP screenshot=\(path)")
        }
    }

    // swiftlint:disable:next function_body_length
    private func buildProbeSteps(_ probe: ProbeRunner, mode: String) {
        let restoredWorld = mode != "fresh"

        // ---------------------------------------------------------------
        // Step: at-launch-geometry — FIRST step of every run; in restored/
        // observe runs it is the bug-1 regression gate: every restored pane
        // must PRESENT with real geometry AND rendered pixels before any
        // step creates fresh state. The old UIPROBE-TREE at_launch print is
        // an assertion now.
        // ---------------------------------------------------------------
        probe.add(ProbeStep(
            name: "at-launch-geometry", timeout: 15,
            condition: { [self] in
                guard let host = keyHost(), host.window != nil,
                      host.isTabStripVisible,
                      (host.tabStripFrameInWindow()?.height ?? 0) > 0,
                      let tab = host.selectedTab,
                      tab.paneRoot.bounds.width >= 1, tab.paneRoot.bounds.height >= 1
                else { return false }
                guard restoredWorld else { return true }
                // Restored worlds also wait for the first real paint of
                // EVERY restored pane (the shells need a beat to draw their
                // prompts) — the assert then re-checks and reports.
                guard let bmp = probeBitmap(tab.paneRoot) else { return false }
                // 64x64 sampling (2026-11-23): a restored pane whose only
                // content is a one-line prompt (~14 pt band in a ~570 pt
                // pane) can fall between the default 16x16 grid's rows —
                // a session saved at drop-down geometry put it exactly
                // there. Denser sampling reduces misses for sparse content;
                // a uniform pane still fails, and geometry is checked apart.
                return tab.allPanes().allSatisfy { pane in
                    let region = pane.convert(pane.bounds, to: tab.paneRoot)
                    return (try? assertRendered(bmp, region: region,
                                                what: "pane paint", grid: 64)) != nil
                }
            },
            assert: { [self] in
                guard let host = keyHost(), host.window != nil else {
                    throw ProbeFailure("no window at launch")
                }
                let visible = host.isTabStripVisible
                let regionHeight = host.tabStripFrameInWindow()?.height ?? 0
                print("UIPROBE-SINGLE tab_bar_visible=\(visible) strip_region_h=\(Int(regionHeight))")
                if let tab = host.selectedTab {
                    print("UIPROBE-TREE at_launch:\n\(tab.probeTreeDump())")
                }
                guard visible, regionHeight > 0 else {
                    throw ProbeFailure("single-tab tab strip not reachable")
                }
                // REGRESSION GATE (founder bug 1, restored-split collapse
                // fixed 2026-09-01 in 0225748): every multi-pane tab in every
                // host must present real pane sizes at launch — vacuous on
                // the fresh path, load-bearing in restored/observe runs.
                for h in hosts {
                    for tab in h.tabs {
                        let panes = tab.allPanes()
                        guard panes.count > 1 else { continue }
                        for pane in panes {
                            do {
                                try assertPaneGeometry(pane, paneId: pane.paneId)
                            } catch {
                                print("UIPROBE-TREE collapsed:\n\(tab.probeTreeDump())")
                                throw error
                            }
                        }
                    }
                }
                if restoredWorld {
                    // The seeded journal (a --smoke=save capture) must have
                    // restored: at least one tab, including the 2-pane split.
                    guard !controllers.isEmpty else {
                        throw ProbeFailure("restored run restored nothing")
                    }
                    guard controllers.contains(where: { $0.allPanes().count >= 2 }) else {
                        throw ProbeFailure("restored run has no multi-pane tab — seed is wrong or restore dropped the split")
                    }
                    // Rendered-pixel truth for every restored pane (bug 1's
                    // 979/0 collapse fails HERE in every restored run).
                    if let tab = host.selectedTab, let bmp = probeBitmap(tab.paneRoot) {
                        for pane in tab.allPanes() {
                            let region = pane.convert(pane.bounds, to: tab.paneRoot)
                            try assertRendered(bmp, region: region,
                                               what: "restored pane \(pane.paneId.prefix(8))",
                                               grid: 64)
                        }
                    }
                    print("UIPROBE-RESTORED tabs=\(controllers.count) panes=\(controllers.flatMap { $0.allPanes() }.count) geometry_ok=true rendered_ok=true")
                    // Council #9 evidence: the restored ghost with its
                    // (collapsed) divider, as composited on screen.
                    probeCompositedShot(host.window, name: "council9-restored-ghost")
                }
            }))

        // ---------------------------------------------------------------
        // observe mode (§2.4): the side-effect quarantine. Launch against
        // the seeded dir, create NOTHING, force NOTHING — assert the bar,
        // tabs, and restored tree exactly as a plain founder launch would
        // present them, then stop. The anti-self-masking gate.
        // ---------------------------------------------------------------
        if mode == "observe" {
            probe.add(ProbeStep(
                name: "observe-quarantine",
                assert: { [self] in
                    guard let host = keyHost(), let window = host.window else {
                        throw ProbeFailure("no window to observe")
                    }
                    if config.workspaceBar {
                        let barFrame = host.workspaceBarFrameInWindow() ?? .zero
                        guard host.workspaceBar?.window === window, barFrame.height >= 20 else {
                            throw ProbeFailure("workspace bar absent on a plain launch")
                        }
                        let chips = host.workspaceBar?.chipTitlesForProbe() ?? []
                        guard !chips.isEmpty else {
                            throw ProbeFailure("no workspace chips rendered")
                        }
                        print("UIPROBE-OBSERVE chips=\(chips)")
                    }
                    // Presented = every journaled tab. Spec 2026-10-02 §7: a
                    // legacy drop-down panel row folds into the normal window
                    // at restore, so its tabs count here too.
                    let rows = memory?.store.loadState(workspaceId: activeWorkspaceId) ?? []
                    let journalTabs = rows.reduce(0) { $0 + $1.tabs.count }
                    let legacyPanelTabs = rows.filter(\.isDropdown).reduce(0) { $0 + $1.tabs.count }
                    let liveTabs = controllers.filter { $0.workspaceId == activeWorkspaceId }.count
                    print("UIPROBE-OBSERVE journal_tabs=\(journalTabs) live_tabs=\(liveTabs) strip_tabs=\(host.tabStrip.probeTabIds().count) legacy_panel_tabs=\(legacyPanelTabs)")
                    guard journalTabs == liveTabs, liveTabs == host.tabStrip.probeTabIds().count else {
                        throw ProbeFailure("presented tabs disagree with the journal on an untouched launch")
                    }
                }))
            // Stage 3: READ-ONLY check of the claude scanner against the
            // REAL ~/.claude (founder rule: reading is allowed for real-data
            // verification; nothing may be modified). Runs in the observe
            // quarantine — the run that creates and forces nothing.
            probe.add(ProbeStep(
                name: "observe-claude-real",
                assert: { [self] in
                    let projectsDir = Adapters.defaultClaudeProjectsDir
                    guard FileManager.default.fileExists(atPath: projectsDir.path) else {
                        probe.skipLine(step: "observe-claude-real",
                                       reason: "no ~/.claude/projects on this machine")
                        return
                    }
                    // List through the KIT surface (the browser's own path).
                    guard let host = extensionRuntime?.host else {
                        throw ProbeFailure("no extension host runtime")
                    }
                    let projects = host.claude.projects()
                    guard !projects.isEmpty else {
                        throw ProbeFailure("real ~/.claude/projects listed zero projects")
                    }
                    let totalSessions = projects.reduce(0) { $0 + $1.sessionCount }
                    guard totalSessions > 0 else {
                        throw ProbeFailure("real ~/.claude holds no sessions")
                    }
                    // mtime half: proved on the LEAST recently active project
                    // — a live foreign claude (this very agent, likely) is
                    // writing the newest project's jsonl right now, so its
                    // mtimes move without us; the oldest project's cannot.
                    func mtimes(under dir: URL) -> [String: Date] {
                        var map: [String: Date] = [:]
                        let attrs = try? FileManager.default.attributesOfItem(atPath: dir.path)
                        map[dir.path] = attrs?[.modificationDate] as? Date
                        let files = (try? FileManager.default.contentsOfDirectory(
                            at: dir, includingPropertiesForKeys: nil)) ?? []
                        for file in files {
                            let a = try? FileManager.default.attributesOfItem(atPath: file.path)
                            map[file.path] = a?[.modificationDate] as? Date
                        }
                        return map
                    }
                    guard let coldest = projects.last(where: { $0.sessionCount > 0 }) else {
                        throw ProbeFailure("no project with sessions to scan")
                    }
                    let coldDir = projectsDir.appendingPathComponent(coldest.slug)
                    let before = mtimes(under: coldDir)
                    // Full-detail scans: the coldest project (mtime-gated)
                    // AND the newest (real live-session coverage; not gated).
                    let coldSessions = host.claude.sessions(coldest)
                    let hotSessions = host.claude.sessions(projects[0])
                    for session in coldSessions + hotSessions {
                        guard Adapters.isValidClaudeSessionId(session.id.raw) else {
                            throw ProbeFailure("scan surfaced an invalid session id \(session.id.raw)")
                        }
                    }
                    guard !coldSessions.isEmpty else {
                        throw ProbeFailure("coldest project scan returned no sessions despite count \(coldest.sessionCount)")
                    }
                    let after = mtimes(under: coldDir)
                    guard before == after else {
                        throw ProbeFailure("mtimes changed under \(coldDir.lastPathComponent) — a read-only scan wrote something")
                    }
                    print("UIPROBE-OBSERVE-CLAUDE projects=\(projects.count) total_sessions=\(totalSessions) cold_scanned=\(coldSessions.count) hot_scanned=\(hotSessions.count) mtimes_unchanged=true")
                }))
            return  // observe registers no gesture steps, by construction
        }

        // ---------------------------------------------------------------
        // Fixtures for the gesture legs. In a restored run these ADD to the
        // restored world (which step 1 already certified untouched).
        // ---------------------------------------------------------------
        var probeWorkspaceId: String?
        // The KEY host's own tab count: a restored world may also carry a
        // hidden drop-down panel whose tab is a controller but not in this
        // strip (2026-09-09).
        let tabsAtLaunch = keyHost()?.tabs.count ?? controllers.count
        probe.addStateful(ProbeStep(
            name: "create-fixtures",
            action: { [self] in
                newWindowForTab(nil)  // second tab in the same host
                probeWorkspaceId = createWorkspace(named: "Probe")
            },
            condition: { [self] in
                guard let host = keyHost() else { return false }
                return host.tabStrip.probeTabIds().count == tabsAtLaunch + 1
                    && host.isTabStripVisible
            },
            onFailure: { [self] in
                if let host = keyHost() {
                    print("UIPROBE-TABS-DEBUG strip_ids=\(host.tabStrip.probeTabIds()) host_tabs=\(host.tabs.map(\.tabId))")
                }
            }))

        // ---------------------------------------------------------------
        // Chrome rows + strip hit-testing (founder: "workspaces on top then
        // tabs below"; gestures target tab bodies and ONLY tab bodies).
        // ---------------------------------------------------------------
        probe.add(ProbeStep(
            name: "chrome-rows-and-hit-test",
            assert: { [self] in
                guard let host = keyHost(), let window = host.window else {
                    throw ProbeFailure("no window")
                }
                let bar = host.workspaceBar
                let barFrame = host.workspaceBarFrameInWindow() ?? .zero
                let stripFrame = host.tabStripFrameInWindow() ?? .zero
                print("UIPROBE window_h=\(Int(window.frame.height)) strip_frame_minY=\(Int(stripFrame.minY))")
                print("UIPROBE bar_frame=\(Int(barFrame.minX)),\(Int(barFrame.minY)),\(Int(barFrame.width)),\(Int(barFrame.height)) in_window=\(bar?.window === window)")
                print("UIPROBE tabs_in_strip=\(host.tabStrip.probeTabIds().count) strip_visible=\(host.isTabStripVisible)")
                print("UIPROBE chips=\(bar?.chipTitlesForProbe() ?? [])")
                if config.workspaceBar {
                    print("UIPROBE bar_above_strip=\(barFrame.minY >= stripFrame.maxY - 1)")
                    guard bar?.window === window, barFrame.height >= 20 else {
                        throw ProbeFailure("workspace bar not installed in the chrome")
                    }
                    guard barFrame.minY >= stripFrame.maxY - 1 else {
                        throw ProbeFailure("workspace bar is not above the tab strip")
                    }
                }
                let strip = host.tabStrip!
                guard let firstId = strip.probeVisibleTabIds().first,
                      let firstFrame = strip.probeItemFrame(of: firstId) else {
                    throw ProbeFailure("no strip items to hit-test")
                }
                let tabHit = strip.probeTabId(atContentX: firstFrame.midX) == firstId
                let backgroundHit = strip.probeTabId(atContentX: 10_000) != nil
                let rowsDisjoint = !config.workspaceBar || !barFrame.intersects(stripFrame)
                print("UIPROBE-STRIP tab_hit=\(tabHit) background_hit=\(backgroundHit) rows_disjoint=\(rowsDisjoint)")
                guard tabHit, !backgroundHit, rowsDisjoint else {
                    throw ProbeFailure("strip hit-testing targets the wrong regions")
                }
            }))

        // ---------------------------------------------------------------
        // Step: chip-contrast-rendered — BUG 2 REGRESSION GATE. The chips'
        // visibility is asserted on the RENDERED chrome bitmap, not on model
        // colors: an invisible chip samples near-uniform and fails. verify.sh
        // runs this across the config matrix — including the founder-like
        // window_opacity=0.37 + blur config that shipped the escape.
        // ---------------------------------------------------------------
        probe.add(ProbeStep(
            name: "chip-contrast-rendered",
            assert: { [self] in
                guard config.workspaceBar else {
                    probe.skipLine(step: "chip-contrast-rendered",
                                   reason: "workspace_bar=false")
                    return
                }
                guard let host = keyHost(), let bar = host.workspaceBar else {
                    throw ProbeFailure("no workspace bar")
                }
                bar.layoutSubtreeIfNeeded()
                guard let bmp = probeBitmap(bar) else {
                    throw ProbeFailure("workspace bar produced no bitmap")
                }
                let chips = bar.probeChipFrames()
                guard !chips.isEmpty else { throw ProbeFailure("no chips rendered") }
                for (id, frame) in chips {
                    try assertChipVisible(chipFrame: frame, in: bmp,
                                          what: "chip \(id.prefix(8))")
                }
                // Text half (meta-gate hardening): the whole-chip sample can
                // be carried by the color dot / active background while the
                // NAME is invisible — sample each label's own region so
                // washed-out text fails on its own.
                let labels = bar.probeChipLabelFrames()
                guard labels.count == chips.count else {
                    throw ProbeFailure("chip labels missing: \(labels.count) labels for \(chips.count) chips")
                }
                for (id, frame) in labels {
                    try assertChipVisible(chipFrame: frame, in: bmp,
                                          what: "chip \(id.prefix(8)) label text")
                }
                // Success-path evidence for the verify report (§3.4 item 5):
                // what the gate SAW, per config, human-eyeballable.
                if let shot = probeScreenshot(bar, name: "chip-bar-opacity-\(config.windowOpacity)") {
                    print("UIPROBE-CHIPS screenshot=\(shot)")
                }
                print("UIPROBE-CHIPS rendered=\(chips.count) contrast_ok=true opacity=\(config.windowOpacity)")
            }))

        // ---------------------------------------------------------------
        // Step: chip-vertical-centering — founder screenshot (2026-09-01):
        // chip content rode LOW in the pill. Gated on RENDERED PIXELS, not
        // a constraint eyeball: sample each chip's region of the bar
        // bitmap, compute the content bounding box (dot + label glyphs;
        // the hover ✕ is alpha 0), and assert its vertical center sits on
        // the chip's own center within tolerance. Frame half: each chip's
        // 19pt pill is centered in the bar's optical band — the 25pt above
        // the 1pt bottom hairline (the old stack offset rode 0.5pt LOW:
        // AppKit centerY constants are positive-down).
        // ---------------------------------------------------------------
        probe.add(ProbeStep(
            name: "chip-vertical-centering",
            assert: { [self] in
                guard config.workspaceBar else {
                    probe.skipLine(step: "chip-vertical-centering",
                                   reason: "workspace_bar=false")
                    return
                }
                guard let host = keyHost(), let bar = host.workspaceBar else {
                    throw ProbeFailure("no workspace bar")
                }
                bar.layoutSubtreeIfNeeded()
                guard let bmp = probeBitmap(bar) else {
                    throw ProbeFailure("workspace bar produced no bitmap")
                }
                let chips = bar.probeChipFrames()
                guard !chips.isEmpty else { throw ProbeFailure("no chips rendered") }
                // Optical mid of the bar: the band ABOVE the 1pt bottom
                // separator hairline.
                let opticalMidY = (bar.bounds.height + 1) / 2
                var measured = 0
                for (id, frame) in chips {
                    let frameOff = frame.midY - opticalMidY
                    guard abs(frameOff) <= 0.5 else {
                        throw ProbeFailure("chip \(id.prefix(8)) pill off-center in the bar: midY=\(frame.midY) optical=\(opticalMidY)")
                    }
                    // Parked chips: the dimmed size-9 "(parked)" suffix's
                    // parens/descender legitimately extend below the shared
                    // baseline (restored worlds carry a parked B), so the
                    // rendered-band assertion measures normal chips only —
                    // their frame centering was asserted above.
                    guard !bar.probeChipIsParked(id) else {
                        print("UIPROBE-CHIP-CENTER id=\(id.prefix(8)) parked=true frame_off=\(String(format: "%.2f", frameOff)) content_band=skipped")
                        continue
                    }
                    measured += 1
                    guard let content = probeContentBoundingBox(bmp, region: frame) else {
                        throw ProbeFailure("chip \(id.prefix(8)) region has no content pixels")
                    }
                    let contentOff = content.midY - frame.midY
                    // Per-part diagnostics: the label's own glyph band and
                    // the dot region, so a failure names WHICH part rides.
                    if let labelFrame = bar.probeChipLabelFrames()
                        .first(where: { $0.id == id })?.frame,
                       let glyphs = probeContentBoundingBox(bmp, region: labelFrame) {
                        let dotRegion = CGRect(x: frame.minX, y: frame.minY,
                                               width: labelFrame.minX - frame.minX,
                                               height: frame.height)
                        let dot = probeContentBoundingBox(bmp, region: dotRegion)
                        print("UIPROBE-CHIP-CENTER-PARTS id=\(id.prefix(8)) label_frame_mid=\(String(format: "%.2f", labelFrame.midY)) glyph_mid=\(String(format: "%.2f", glyphs.midY)) glyph_box=\(Int(glyphs.minY))..\(String(format: "%.1f", glyphs.maxY)) dot_mid=\(dot.map { String(format: "%.2f", $0.midY) } ?? "nil")")
                    }
                    print("UIPROBE-CHIP-CENTER id=\(id.prefix(8)) chip_mid=\(String(format: "%.2f", frame.midY)) content_mid=\(String(format: "%.2f", content.midY)) content_off=\(String(format: "%.2f", contentOff)) frame_off=\(String(format: "%.2f", frameOff))")
                    // 0.75pt: strictly below the 1.0pt ride the founder's
                    // screenshot showed (and the frame-centered label's
                    // measured regression state), above pixel/AA noise.
                    guard abs(contentOff) <= 0.75 else {
                        probeScreenshot(bar, name: "chip-centering-fail")
                        throw ProbeFailure("chip \(id.prefix(8)) content rides \(contentOff < 0 ? "low" : "high") by \(String(format: "%.2f", abs(contentOff)))pt (tolerance 0.75)")
                    }
                }
                guard measured >= 1 else {
                    throw ProbeFailure("no non-parked chip to measure — the centering gate would be vacuous")
                }
                print("UIPROBE-CHIPS centering_ok=true chips=\(chips.count) measured=\(measured)")
            }))

        // ---------------------------------------------------------------
        // Full-tab tint (founder's ask, twice): body layer color + label
        // contrast flip — kept verbatim.
        // ---------------------------------------------------------------
        probe.add(ProbeStep(
            name: "tab-tint-contrast",
            assert: { [self] in
                guard let host = keyHost(), let selected = host.selectedTab else {
                    throw ProbeFailure("no selected tab (tint leg)")
                }
                let strip = host.tabStrip!
                selected.tabColor = "#febc2e"
                let yellowDark = strip.probeLabelColor(of: selected.tabId) == NSColor.black
                let yellowBody = strip.probeBodyColor(of: selected.tabId)
                let yellowBodyOK = yellowBody == Self.nsColor(hex: "#febc2e").cgColor
                selected.tabColor = "#0a84ff"
                let blueLight = strip.probeLabelColor(of: selected.tabId) == NSColor.white
                let blueBodyOK = strip.probeBodyColor(of: selected.tabId)
                    == Self.nsColor(hex: "#0a84ff").cgColor
                selected.tabColor = nil
                print("UIPROBE-TINT yellow_dark_text=\(yellowDark) blue_light_text=\(blueLight) yellow_body=\(yellowBodyOK) blue_body=\(blueBodyOK)")
                guard yellowDark, blueLight, yellowBodyOK, blueBodyOK else {
                    throw ProbeFailure("full-tab tint (body layer color / contrast flip)")
                }
            }))

        // ---------------------------------------------------------------
        // In-strip reorder: model order, strip mirror, journal persistence —
        // kept verbatim (journal round-trip on the keep-list).
        // ---------------------------------------------------------------
        probe.addStateful(ProbeStep(
            name: "reorder-persists",
            assert: { [self] in
                guard let host = keyHost(), host.tabs.count >= 2 else {
                    throw ProbeFailure("need 2 tabs to reorder")
                }
                let strip = host.tabStrip!
                host.tabs[0].customTitle = "R-A"
                host.tabs[1].customTitle = "R-B"
                let before = strip.probeTabIds()
                host.reorderTab(from: 0, to: 1)
                host.reorderCommitted()
                let after = strip.probeTabIds()
                let reordered = after == [before[1], before[0]]
                    && host.tabs.map(\.tabId) == after
                memory?.flushSync()
                let journalTitles = memory?.store
                    .loadState(workspaceId: activeWorkspaceId)
                    .first { $0.tabs.count == host.tabs.count }?.tabs.map(\.title) ?? []
                let journaled = journalTitles.first == "R-B"
                    && journalTitles.dropFirst().first == "R-A"
                host.reorderTab(from: 1, to: 0)  // put it back
                host.reorderCommitted()
                host.tabs[0].customTitle = nil
                host.tabs[1].customTitle = nil
                print("UIPROBE-REORDER swapped=\(reordered) journal_order=\(journaled) journal_titles=\(journalTitles)")
                guard reordered, journaled else {
                    throw ProbeFailure("strip reorder did not mirror the model / persist to the journal")
                }
            }))

        // ---------------------------------------------------------------
        // FR-67 tab groups run in their OWN workspace so the default
        // workspace's tabs, selection and shells (which later legs use) are
        // left exactly as found.
        // ---------------------------------------------------------------
        var tgHome: String = StateStore.defaultWorkspaceId
        var tgReturn: String = StateStore.defaultWorkspaceId
        probe.addStateful(ProbeStep(
            name: "tab-group-isolate", timeout: 10,
            action: { [self] in
                tgReturn = activeWorkspaceId
                if let id = createWorkspace(named: "Tab Groups Probe") {
                    tgHome = id
                    switchToWorkspace(id)
                }
            },
            condition: { [self] in
                activeWorkspaceId == tgHome && keyHost()?.workspaceId == tgHome && keyHost()?.probeCrossfadeActive == false
            }))
        // ---------------------------------------------------------------
        // FR-67 tab groups: model, journal, and the close successor.
        // ---------------------------------------------------------------
        probe.addStateful(ProbeStep(
            name: "tab-group-persists",
            assert: { [self] in
                guard let host = keyHost() else { throw ProbeFailure("no key host (tab groups)") }
                try ensureTabs(3, in: host, label: "tab-group-persists")
                let members = [host.tabs[1].tabId, host.tabs[2].tabId]
                let id = "probe-group-\(UUID().uuidString.prefix(8))"
                tabGroups[id] = TabGroup(id: id, workspaceId: host.tabs[0].workspaceId,
                                         name: "Probe", color: "#ff9f0a", collapsed: true)
                host.applyGroupOrder(TabGroupOrder.adding(members, to: id, in: host.entries()))
                tabGroupsChanged(in: host)
                memory?.flushSync()
                let saved = memory?.store.loadTabGroups(workspaceId: host.tabs[0].workspaceId)
                    .first { $0.id == id }
                let journalGroups = memory?.store.loadState(workspaceId: host.tabs[0].workspaceId)
                    .flatMap(\.tabs).filter { $0.groupId == id }.count ?? 0
                let contiguous = TabGroupOrder.isContiguous(host.entries())
                // Ungroup: the group is pruned from the model and the journal.
                for tab in host.tabs where tab.tabGroupId == id { tab.tabGroupId = nil }
                tabGroupsChanged(in: host)
                memory?.flushSync()
                let pruned = tabGroups[id] == nil
                    && memory?.store.loadTabGroups().contains { $0.id == id } == false
                print("UIPROBE-TABGROUP saved=\(saved != nil) collapsed=\(saved?.collapsed == true) journal_members=\(journalGroups) contiguous=\(contiguous) pruned=\(pruned)")
                guard saved?.collapsed == true, journalGroups == 2, contiguous, pruned else {
                    throw ProbeFailure("tab group did not persist with its members, or was not pruned when emptied")
                }
            }))
        // Review focus: closing the selected tab next to a collapsed group
        // must not land on a tab folded inside it.
        probe.addStateful(ProbeStep(
            name: "tab-group-close-selected-hidden",
            assert: { [self] in
                guard let host = keyHost() else { throw ProbeFailure("no key host (tab groups)") }
                try ensureTabs(4, in: host, label: "tab-group-close-selected-hidden")
                let doomed = host.tabs[0]
                let members = [host.tabs[1].tabId, host.tabs[2].tabId]
                let id = "probe-close-\(UUID().uuidString.prefix(8))"
                tabGroups[id] = TabGroup(id: id, workspaceId: doomed.workspaceId,
                                         name: "Folded", color: "#30d158", collapsed: true)
                host.applyGroupOrder(TabGroupOrder.adding(members, to: id, in: host.entries()))
                tabGroupsChanged(in: host)
                host.select(doomed, revealing: false)
                host.close(tab: doomed, userInitiated: false)
                let selected = host.selectedTab
                let landedHidden = selected.map { members.contains($0.tabId) } ?? true
                let stillCollapsed = tabGroups[id]?.collapsed == true
                print("UIPROBE-TABGROUP-CLOSE selected_in_group=\(landedHidden) still_collapsed=\(stillCollapsed)")
                for tab in host.tabs where tab.tabGroupId == id { tab.tabGroupId = nil }
                tabGroupsChanged(in: host)
                guard !landedHidden, stillCollapsed else {
                    throw ProbeFailure("closing the selected tab landed inside a collapsed group (or expanded it)")
                }
            }))

        // Task 5 review: the restore pipeline brings back a collapsed group
        // with its NON-first member selected and still showing.
        var focusWorkspace: String?
        probe.addStateful(ProbeStep(
            name: "tab-group-restore-focus", timeout: 15,
            action: { [self] in
                guard let engine = memory, let id = createWorkspace(named: "Group Focus Probe") else { return }
                focusWorkspace = id
                let wid = "tgf-\(UUID().uuidString.prefix(8))"
                func tab(_ t: String, group: String?) -> TabSnap {
                    TabSnap(id: "\(wid)-\(t)", title: "tg-\(t)", tree: .pane("\(wid)-\(t)-p"),
                            panes: [PaneSnap(id: "\(wid)-\(t)-p", shell: nil, cwd: NSTemporaryDirectory(), cwdSource: nil)],
                            groupId: group)
                }
                let groupId = "\(wid)-g"
                // Two windows, each with a non-first saved selection: the
                // first window stays primary (it adopts the outgoing frame).
                engine.store.saveTopology(
                    [WindowSnap(id: wid, frame: "100,100,900,600", focusedTab: "\(wid)-c",
                                tabs: [tab("a", group: nil), tab("b", group: groupId), tab("c", group: groupId)],
                                workspaceId: id),
                     WindowSnap(id: "\(wid)-w2", frame: "160,160,700,500", focusedTab: "\(wid)-e",
                                tabs: [tab("d", group: nil), tab("e", group: nil)], workspaceId: id)],
                    groups: [TabGroup(id: groupId, workspaceId: id, name: "Focus", color: "#ff9f0a", collapsed: true)],
                    forWorkspaces: [id])
                engine.store.barrier()
                switchToWorkspace(id)
            },
            condition: { [self] in
                guard let id = focusWorkspace else { return false }
                return activeWorkspaceId == id && hosts.contains { $0.workspaceId == id && $0.tabs.count == 3 }
                    && hosts.contains { $0.workspaceId == id && $0.tabs.count == 2 }
            },
            assert: { [self] in
                guard let id = focusWorkspace, let host = hosts.first(where: { $0.workspaceId == id && $0.tabs.count == 3 }),
                      let second = hosts.first(where: { $0.workspaceId == id && $0.tabs.count == 2 }) else {
                    throw ProbeFailure("focus workspace lost")
                }
                let selected = host.selectedTab?.displayTitle ?? "nil"
                let secondSelected = second.selectedTab?.displayTitle ?? "nil"
                let primaryIsFirst = lastFocusedHost === host
                let group = host.tabs.compactMap(\.tabGroupId).first.flatMap { tabGroups[$0] }
                let bHidden = host.isHidden(host.tabs[1])
                let cHidden = host.isHidden(host.tabs[2])
                print("UIPROBE-TABGROUP-FOCUS selected=\(selected) second_selected=\(secondSelected) primary_is_first=\(primaryIsFirst) collapsed=\(group?.collapsed == true) b_hidden=\(bHidden) c_hidden=\(cHidden)")
                switchToWorkspace(tgHome)
                forgetWorkspace(id)
                guard selected == "tg-c", secondSelected == "tg-e", primaryIsFirst,
                      group?.collapsed == true, bHidden, !cHidden else {
                    throw ProbeFailure("restore lost the selected member of a collapsed group (selected \(selected))")
                }
            }))
        // Task 5 review: closing a whole window (traffic light) prunes its
        // groups and leaves the other window's groups and the journal's
        // other-workspace rows alone.
        probe.addStateful(ProbeStep(
            name: "tab-group-window-close-prunes", timeout: 10,
            assert: { [self] in
                guard let host = keyHost(), let engine = memory else { throw ProbeFailure("no key host") }
                try ensureTabs(3, in: host, label: "tab-group-window-close-prunes")
                let ws = host.tabs[0].workspaceId
                engine.flushSync()
                let otherRowsBefore = engine.store.loadTabGroups().filter { $0.workspaceId != ws }
                let keep = "probe-keep-\(UUID().uuidString.prefix(8))"
                let gone = "probe-gone-\(UUID().uuidString.prefix(8))"
                let moved = host.tabs.last!
                host.detach(moved)
                let fresh = makeHost(frame: nil)
                fresh.attach(moved, select: true)
                // Groups are created after the move: a detach prunes groups
                // with no live tab, which would drop a group made earlier.
                tabGroups[keep] = TabGroup(id: keep, workspaceId: ws, name: "Keep", color: "#30d158")
                tabGroups[gone] = TabGroup(id: gone, workspaceId: ws, name: "Gone", color: "#ff453a")
                host.applyGroupOrder(TabGroupOrder.adding([host.tabs[0].tabId], to: keep, in: host.entries()))
                moved.tabGroupId = gone
                tabGroupsChanged(in: fresh)
                let groupedBeforeClose = tabGroups[gone] != nil && moved.tabGroupId == gone
                let window = fresh.window
                window?.close()
                let closed = window != nil && !hosts.contains { $0 === fresh }
                engine.flushSync()
                let savedIds = Set(engine.store.loadTabGroups().map(\.id))
                let otherRowsAfter = engine.store.loadTabGroups().filter { $0.workspaceId != ws }
                let pruned = tabGroups[gone] == nil && !savedIds.contains(gone)
                let kept = tabGroups[keep] != nil && savedIds.contains(keep)
                let othersIntact = otherRowsAfter == otherRowsBefore
                print("UIPROBE-TABGROUP-WINCLOSE grouped_before=\(groupedBeforeClose) closed=\(closed) pruned=\(pruned) kept=\(kept) other_workspace_rows_intact=\(othersIntact)")
                for tab in host.tabs where tab.tabGroupId == keep { tab.tabGroupId = nil }
                tabGroupsChanged(in: host)
                guard groupedBeforeClose, closed, pruned, kept, othersIntact else {
                    throw ProbeFailure("closing a grouped window did not prune its group (or touched another group)")
                }
            }))

        // FR-67 strip: a workspace with no groups lays out exactly as before.
        probe.add(ProbeStep(
            name: "tab-group-no-groups-parity",
            assert: { [self] in
                guard let host = keyHost() else { throw ProbeFailure("no key host") }
                try ensureTabs(3, in: host, label: "tab-group-no-groups-parity")
                guard host.tabs.allSatisfy({ $0.tabGroupId == nil }) else {
                    throw ProbeFailure("parity leg needs a strip with no groups")
                }
                let strip = host.tabStrip!
                strip.layoutSubtreeIfNeeded()
                let old = TabStripLayout(available: Double(strip.probeAvailableWidth), count: host.tabs.count)
                var worst = 0.0
                for (i, tab) in host.tabs.enumerated() {
                    guard let frame = strip.probeItemFrame(of: tab.tabId) else { throw ProbeFailure("tab \(i) has no frame") }
                    worst = max(worst, abs(Double(frame.minX) - old.xOrigin(of: i)), abs(Double(frame.width) - old.tabWidth))
                }
                print("UIPROBE-TABGROUP-PARITY tabs=\(host.tabs.count) worst_delta=\(worst) labels=\(strip.probeSegments().filter { if case .label = $0 { return true } else { return false } }.count)")
                guard worst < 0.5 else { throw ProbeFailure("no-groups strip moved by \(worst)pt") }
            }))
        // Click a label to collapse/expand; hidden tabs keep their processes;
        // the pill is drawn in the group color. Quiet runs click an INACTIVE
        // window (the first-click case).
        addQuietDeactivateStep(probe, before: "tab-group-collapse-click")
        probe.addStateful(ProbeStep(
            name: "tab-group-collapse-click", timeout: 5,
            // The previous leg switched workspaces: let its crossfade
            // snapshot finish before clicking through the window.
            condition: { [self] in keyHost()?.probeCrossfadeActive == false },
            assert: { [self] in
                guard let host = keyHost() else { throw ProbeFailure("no key host") }
                try ensureTabs(4, in: host, label: "tab-group-collapse-click")
                let strip = host.tabStrip!
                let previouslySelected = host.selectedTab
                defer { if let previouslySelected { host.select(previouslySelected, revealing: false) } }
                host.select(host.tabs[0], revealing: false)
                let members = [host.tabs[1], host.tabs[2]]
                let pidsBefore = members.flatMap { $0.allPanes().map { $0.process.shellPid } }
                let id = "probe-click-\(UUID().uuidString.prefix(8))"
                tabGroups[id] = TabGroup(id: id, workspaceId: host.tabs[0].workspaceId,
                                         name: "Click", color: "#ff9f0a", collapsed: false)
                host.applyGroupOrder(TabGroupOrder.adding(members.map(\.tabId), to: id, in: host.entries()))
                tabGroupsChanged(in: host)
                strip.layoutSubtreeIfNeeded()
                // Spec 2026-12-13: the group's box encloses its pill and tabs,
                // and its border renders in the group color (layer render:
                // cacheDisplay leaves out layer paint). The 16% fill never
                // passes the orange test; only the border does.
                // Orange pixels in a 2pt column on the box's edge, inside the
                // box's own height and the bitmap.
                func edgePixels(_ box: NSRect, atX x: CGFloat) -> Int {
                    guard let rep = probeLayerBitmap(strip) else { return 0 }
                    let scale = CGFloat(rep.pixelsWide) / max(strip.bounds.width, 1)
                    let x0 = max(0, Int((max(box.minX, x - 1)) * scale))
                    let x1 = min(rep.pixelsWide - 1, Int((min(box.maxX, x + 1)) * scale))
                    // Bitmap rows run top-down; keep clear of the rounded corners.
                    let top = max(0, Int((strip.bounds.height - box.maxY + 4) * scale))
                    let bottom = min(rep.pixelsHigh - 1, Int((strip.bounds.height - box.minY - 4) * scale))
                    guard x0 <= x1, top <= bottom else { return 0 }
                    var count = 0
                    for px in x0...x1 {
                        for py in top...bottom {
                            guard let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB),
                                  c.alphaComponent > 0.5 else { continue }
                            if c.redComponent > 0.75, c.redComponent - c.blueComponent > 0.35,
                               c.greenComponent > c.blueComponent, c.redComponent > c.greenComponent { count += 1 }
                        }
                    }
                    return count
                }
                // With the border, minus the same strip without it: what the
                // border alone paints.
                func borderPixels(atX x: CGFloat) -> (on: Int, off: Int) {
                    guard let box = strip.probeGroupBoxFrame(of: id) else { return (0, 0) }
                    let on = edgePixels(box, atX: x)
                    strip.probeSetGroupBoxBorder(id, on: false)
                    defer { strip.probeSetGroupBoxBorder(id, on: true) }
                    return (on, edgePixels(box, atX: x))
                }
                let pad = CGFloat(TabStripSegments.groupPadding)
                var expandedContains = false
                var expandedBorder = (on: 0, off: 0)
                // A box made this pass gets its layer geometry when pending
                // drawing is flushed; measure after that, as the screen would.
                let geometryBefore = strip.probeGroupBoxGeometry(of: id)
                strip.displayIfNeeded()
                CATransaction.flush()
                let geometryAfter = strip.probeGroupBoxGeometry(of: id)
                let enclosure = strip.probeGroupBoxEncloses(id)
                expandedContains = enclosure.encloses && enclosure.parts == 3
                if let box = strip.probeGroupBoxFrame(of: id) { expandedBorder = borderPixels(atX: box.minX + 0.75) }
                // Founder 2026-12-16: each member tab is its own chip in the
                // box, not a segment of one bar. The box tint shows in the gap
                // between the two (unselected) members; it must not show
                // through their bodies. Orange-ness = red minus blue, averaged
                // over a row near the top of each body (clear of the title).
                func orangeness(_ rect: NSRect) -> Double? {
                    guard let rep = probeLayerBitmap(strip), rect.width > 0 else { return nil }
                    let scale = CGFloat(rep.pixelsWide) / max(strip.bounds.width, 1)
                    var sum = 0.0, n = 0
                    for py in Int(rect.minY * scale)...Int(rect.maxY * scale) {
                        for px in Int(rect.minX * scale)...Int(rect.maxX * scale) {
                            guard let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) else { continue }
                            sum += Double(c.redComponent - c.blueComponent); n += 1
                        }
                    }
                    return n == 0 ? nil : sum / Double(n)
                }
                var chipGap = "none"
                var chipsStandApart = false
                if let wa = strip.probeItemFrameInWindow(of: members[0].tabId),
                   let wb = strip.probeItemFrameInWindow(of: members[1].tabId) {
                    let a = strip.convert(wa, from: nil), b = strip.convert(wb, from: nil)
                    // Bitmap rows run top-down: a strip y becomes height - y.
                    let rowTop = strip.bounds.height - (a.maxY - 3)
                    let gap = NSRect(x: a.maxX + 1, y: rowTop, width: max(0, b.minX - a.maxX - 2), height: 1)
                    let body = NSRect(x: a.midX - 20, y: rowTop, width: 40, height: 1)
                    if let g = orangeness(gap), let t = orangeness(body) {
                        chipGap = String(format: "gap=%.3f body=%.3f", g, t)
                        chipsStandApart = g - t > 0.06
                    }
                }
                // One real click over the label text, on an inactive window.
                let windowKey = host.window?.isKeyWindow == true
                if ProbeSupport.quiet, NSApp.isActive || windowKey {
                    throw ProbeFailure("quiet label click must start inactive (app_active=\(NSApp.isActive) window_key=\(windowKey))")
                }
                let hit = strip.probeClickLabel(id)
                let hitIsLabel = hit is TabGroupLabelView
                if !hitIsLabel {
                    print("UIPROBE-TABGROUP-CLICK-HIT hit=\(hit.map { String(describing: type(of: $0)) } ?? "nil") super=\(hit?.superview.map { String(describing: type(of: $0)) } ?? "nil") label_frame=\(strip.probeGroupLabelFrame(of: id).map { "\($0)" } ?? "nil")")
                }
                strip.layoutSubtreeIfNeeded()
                let segs = strip.probeSegments()
                let hiddenGone = members.allSatisfy { m in !segs.contains(.tab(tabId: m.tabId)) }
                let text = strip.probeGroupLabelText(of: id) ?? ""
                let pidsAfter = members.flatMap { $0.allPanes().map { $0.process.shellPid } }
                var orange = 0
                var sample = "none"
                if let frame = strip.probeGroupLabelFrame(of: id), let rep = probeBitmap(strip) {
                    let scale = CGFloat(rep.pixelsWide) / max(strip.bounds.width, 1)
                    // Rows near the pill's top and bottom edges (clear of
                    // the label text); bitmap rows run top-down.
                    for fy in [frame.minY + 3, frame.maxY - 3] {
                        let y = Int((strip.bounds.height - fy) * scale)
                        for dx in stride(from: frame.minX + 6, to: frame.maxX - 6, by: 2) {
                            guard let c = rep.colorAt(x: Int(dx * scale), y: y)?.usingColorSpace(.sRGB) else { continue }
                            if sample == "none" {
                                sample = String(format: "%.2f,%.2f,%.2f", c.redComponent, c.greenComponent, c.blueComponent)
                            }
                            // Orange hue (the chrome blends the fill a little
                            // lighter: #ff9f0a renders near 0.91,0.71,0.31).
                            if c.redComponent > 0.75, c.redComponent - c.blueComponent > 0.35,
                               c.greenComponent > c.blueComponent, c.redComponent > c.greenComponent {
                                orange += 1
                            }
                        }
                    }
                }
                let collapsed = tabGroups[id]?.collapsed == true
                var collapsedWraps = false
                var collapsedBorder = (on: 0, off: 0)
                if let box = strip.probeGroupBoxFrame(of: id), let pill = strip.probeGroupLabelFrame(of: id) {
                    collapsedWraps = box.insetBy(dx: -0.5, dy: -0.5).contains(pill) && box.maxX <= pill.maxX + pad + 1
                    collapsedBorder = borderPixels(atX: box.maxX - 0.75)
                }
                print("UIPROBE-TABGROUP-BOX geometry_before=[\(geometryBefore)] geometry_after=[\(geometryAfter)] expanded_contains=\(expandedContains) expanded_border_px=\(expandedBorder.on)/off=\(expandedBorder.off) collapsed_wraps_pill=\(collapsedWraps) collapsed_border_px=\(collapsedBorder.on)/off=\(collapsedBorder.off) chips_stand_apart=\(chipsStandApart) chip_orange=[\(chipGap)]")
                strip.probeClickLabel(id)
                let expandedAgain = tabGroups[id]?.collapsed == false
                    && members.allSatisfy { m in strip.probeSegments().contains(.tab(tabId: m.tabId)) }
                print("UIPROBE-TABGROUP-CLICK window_key=\(windowKey) hit_label=\(hitIsLabel) collapsed=\(collapsed) hidden_gone=\(hiddenGone) label=\(text.debugDescription) pids_kept=\(pidsBefore == pidsAfter) orange_px=\(orange) sample=\(sample) expanded_again=\(expandedAgain)")
                for tab in host.tabs where tab.tabGroupId == id { tab.tabGroupId = nil }
                tabGroupsChanged(in: host)
                guard hitIsLabel, collapsed, hiddenGone, text.contains("▸ 2"), pidsBefore == pidsAfter, orange > 0, expandedAgain else {
                    throw ProbeFailure("label click did not collapse/expand the group cleanly")
                }
                // The box's edge must be at least 8 border pixels tall, and absent without the border.
                guard expandedContains, expandedBorder.on >= 8, expandedBorder.off == 0,
                      collapsedWraps, collapsedBorder.on >= 8, collapsedBorder.off == 0 else {
                    throw ProbeFailure("group box does not enclose its tabs or its border did not render")
                }
                guard chipsStandApart else {
                    throw ProbeFailure("grouped tabs show the box tint through their bodies (\(chipGap))")
                }
            }))
        // ⌘-number to a hidden tab expands its group; ⌃Tab skips hidden
        // tabs; the selected tab never folds away.
        probe.addStateful(ProbeStep(
            name: "tab-group-reveal-cycle-active",
            assert: { [self] in
                guard let host = keyHost() else { throw ProbeFailure("no key host") }
                try ensureTabs(4, in: host, label: "tab-group-reveal-cycle-active")
                let strip = host.tabStrip!
                let previouslySelected = host.selectedTab
                defer { if let previouslySelected { host.select(previouslySelected, revealing: false) } }
                let (t0, t1, t2, t3) = (host.tabs[0], host.tabs[1], host.tabs[2], host.tabs[3])
                let id = "probe-reveal-\(UUID().uuidString.prefix(8))"
                tabGroups[id] = TabGroup(id: id, workspaceId: t0.workspaceId, name: "Reveal", color: "#64d2ff", collapsed: true)
                host.applyGroupOrder(TabGroupOrder.adding([t1.tabId, t2.tabId], to: id, in: host.entries()))
                tabGroupsChanged(in: host)
                host.select(t0, revealing: false)
                host.selectNextTab()
                let cycledPastHidden = host.selectedTab === t3
                host.select(t0, revealing: false)
                host.selectTab(at: host.tabs.firstIndex { $0 === t2 }!)   // the ⌘-number path
                let revealed = tabGroups[id]?.collapsed == false
                setGroupCollapsed(id, true)
                let activeStays = strip.probeSegments().contains(.tab(tabId: t2.tabId))
                    && !strip.probeSegments().contains(.tab(tabId: t1.tabId))
                host.select(t0)
                let foldsWhenLeft = !strip.probeSegments().contains(.tab(tabId: t2.tabId))
                print("UIPROBE-TABGROUP-REVEAL cycled_past_hidden=\(cycledPastHidden) revealed=\(revealed) active_stays=\(activeStays) folds_when_left=\(foldsWhenLeft)")
                for tab in host.tabs where tab.tabGroupId == id { tab.tabGroupId = nil }
                tabGroupsChanged(in: host)
                guard cycledPastHidden, revealed, activeStays, foldsWhenLeft else {
                    throw ProbeFailure("reveal / ⌃Tab skip / active-tab rule broke")
                }
            }))

        // Founder 2026-12-30: Back/Forward (⌘[ / ⌘], the mouse's side
        // buttons) retrace the tabs selected, skip closed ones, and cross
        // workspaces.
        probe.addStateful(ProbeStep(
            name: "tab-history-back-forward",
            assert: { [self] in
                guard let host = keyHost() else { throw ProbeFailure("no key host") }
                try ensureTabs(4, in: host, label: "tab-history-back-forward")
                let previouslySelected = host.selectedTab
                defer { if let previouslySelected { host.select(previouslySelected, revealing: false) } }
                let (t0, t1, t2, t3) = (host.tabs[0], host.tabs[1], host.tabs[2], host.tabs[3])
                for tab in [t0, t2, t1] { host.select(tab) }
                tabHistoryBackAction(nil)
                let backOne = host.selectedTab === t2
                tabHistoryBackAction(nil)
                let backTwo = host.selectedTab === t0
                // AppKit numbers the side buttons 3 (back) and 4 (forward).
                let sideButton = CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown, mouseCursorPosition: .zero,
                                         mouseButton: CGMouseButton(rawValue: 4)!).flatMap(NSEvent.init(cgEvent:))
                let numbered = sideButton?.buttonNumber == 4
                let taken = handleTabHistoryMouse(button: 4, in: host.window)
                let forwardByMouse = host.selectedTab === t2
                let elsewhereIgnored = !handleTabHistoryMouse(button: 3, in: nil) && host.selectedTab === t2
                let middleIgnored = !handleTabHistoryMouse(button: 2, in: host.window)
                // A new selection drops the forward part; a closed tab is skipped.
                host.select(t3)
                let noForward = !navigateTabHistory(back: false) && host.selectedTab === t3
                tabHistory.forget(t2.tabId)
                tabHistoryBackAction(nil)
                let skippedClosed = host.selectedTab === t0
                print("UIPROBE-TAB-HISTORY back_one=\(backOne) back_two=\(backTwo) numbered=\(numbered) taken=\(taken) forward_mouse=\(forwardByMouse) elsewhere_ignored=\(elsewhereIgnored) middle_ignored=\(middleIgnored) no_forward=\(noForward) skipped_closed=\(skippedClosed)")
                guard backOne, backTwo, numbered, taken, forwardByMouse, elsewhereIgnored, middleIgnored, noForward, skippedClosed else {
                    throw ProbeFailure("Back/Forward did not retrace the selected tabs")
                }
            }))
        var historyWorkspace: String?
        var historyHome: (workspace: String, tab: TerminalWindowController)?
        probe.addStateful(ProbeStep(
            name: "tab-history-crosses-workspaces", timeout: 15,
            action: { [self] in
                guard let host = keyHost() else { return }
                try? ensureTabs(2, in: host, label: "tab-history-crosses-workspaces")
                guard let tab = host.selectedTab, let id = createWorkspace(named: "Tab History Probe") else { return }
                historyHome = (activeWorkspaceId, tab)
                historyWorkspace = id
                switchToWorkspace(id)
            },
            condition: { [self] in
                guard let id = historyWorkspace else { return false }
                return activeWorkspaceId == id && keyHost()?.selectedTab?.workspaceId == id
            },
            assert: { [self] in
                guard let id = historyWorkspace, let home = historyHome, let away = keyHost()?.selectedTab else {
                    throw ProbeFailure("history workspace lost")
                }
                defer {
                    if activeWorkspaceId != home.workspace { switchToWorkspace(home.workspace) }
                    forgetWorkspace(id)
                }
                tabHistoryBackAction(nil)
                let backHome = activeWorkspaceId == home.workspace && keyHost()?.selectedTab === home.tab
                tabHistoryForwardAction(nil)
                let forwardAway = activeWorkspaceId == id && keyHost()?.selectedTab === away
                // Codex review: a plain switch between two live workspaces
                // also reselects the outgoing set in its hidden holder; Back
                // must still show the workspace just left.
                switchToWorkspace(home.workspace)
                tabHistoryBackAction(nil)
                let manualBack = activeWorkspaceId == id && keyHost()?.selectedTab === away
                tabHistoryForwardAction(nil)
                let manualForward = activeWorkspaceId == home.workspace && keyHost()?.selectedTab === home.tab
                // A tab restored into a hidden holder is not a visit.
                let before = tabHistory
                let holder = makeHost(frame: nil)
                let hiddenTab = TerminalWindowController(app: self, workspaceId: id, initialCwd: NSTemporaryDirectory())
                registerController(hiddenTab)
                holder.attach(hiddenTab, select: true)
                let hiddenUnchanged = tabHistory == before && holder.window?.isVisible != true
                holder.close(tab: hiddenTab, userInitiated: false)
                // A tab clicked at once after Back switched workspace
                // (mid-crossfade) is selected: the fading snapshot never
                // takes the click.
                tabHistoryBackAction(nil)
                tabHistoryForwardAction(nil)
                var clickLanded = false
                if let homeHost = home.tab.host, let other = homeHost.tabs.first(where: { $0 !== home.tab }) {
                    homeHost.tabStrip.probeClickTab(other.tabId, modifiers: [])
                    clickLanded = homeHost.selectedTab === other
                    homeHost.select(home.tab, revealing: false)
                }
                print("UIPROBE-TAB-HISTORY-WORKSPACES back_home=\(backHome) forward_away=\(forwardAway) manual_back=\(manualBack) manual_forward=\(manualForward) hidden_unchanged=\(hiddenUnchanged) click_mid_fade=\(clickLanded)")
                guard backHome, forwardAway, manualBack, manualForward, hiddenUnchanged, clickLanded else {
                    throw ProbeFailure("Back/Forward across workspaces: back_home=\(backHome) forward_away=\(forwardAway) manual_back=\(manualBack) manual_forward=\(manualForward) hidden_unchanged=\(hiddenUnchanged) click_mid_fade=\(clickLanded)")
                }
            }))

        // ---------------------------------------------------------------
        // FR-67 Task 7: multi-select, the group menus, drags, Collapse All.
        // ---------------------------------------------------------------
        var tg7Tabs: [TerminalWindowController] = []
        var tg7Group: String?
        var tg7Selected: TerminalWindowController?
        probe.addStateful(ProbeStep(
            name: "tab-group-multiselect",
            assert: { [self] in
                guard let host = keyHost() else { throw ProbeFailure("no key host") }
                try ensureTabs(6, in: host, label: "tab-group-multiselect")
                tg7Selected = host.selectedTab
                let strip = host.tabStrip!
                let t = Array(host.tabs.prefix(6))
                tg7Tabs = t
                strip.probeClickTab(t[0].tabId, modifiers: [])
                strip.probeClickTab(t[2].tabId, modifiers: .command)
                let afterCommand = strip.probeSelection
                let activeKept = host.selectedTab === t[0]
                let ringed = strip.probeIsMarked(t[2].tabId) && !strip.probeIsMarked(t[1].tabId)
                strip.probeClickTab(t[3].tabId, modifiers: .shift)
                let afterShift = strip.probeSelection
                strip.probeClickTab(t[1].tabId, modifiers: [])
                let afterPlain = strip.probeSelection
                let plainSelected = host.selectedTab === t[1]
                print("UIPROBE-TABGROUP-SELECT command=\(afterCommand.count) active_kept=\(activeKept) ringed=\(ringed) shift=\(afterShift.count) plain_cleared=\(afterPlain.isEmpty) plain_selected=\(plainSelected)")
                guard afterCommand == [t[0].tabId, t[2].tabId], activeKept, ringed,
                      afterShift == t[0...3].map(\.tabId), afterPlain.isEmpty, plainSelected else {
                    throw ProbeFailure("⌘-click / ⇧-click / plain click selection rules broke")
                }
            }))
        // The group sheet offers the color presets; picking a color and
        // cancelling creates nothing.
        func openNewGroupSheet() {
            guard let host = keyHost(), tg7Tabs.count == 6 else { return }
            let strip = host.tabStrip!
            strip.probeClickTab(tg7Tabs[1].tabId, modifiers: [])
            strip.probeClickTab(tg7Tabs[2].tabId, modifiers: .command)
            guard let menu = strip.probeContextMenu(for: tg7Tabs[1].tabId),
                  let add = menu.items.first(where: { $0.title == "Add to Group" })?.submenu,
                  let item = add.items.first(where: { $0.title == "New Group…" }),
                  let action = item.action else { return }
            NSApp.sendAction(action, to: item.target, from: item)
        }
        probe.addStateful(ProbeStep(
            name: "tab-group-sheet-cancel", timeout: 5,
            action: { openNewGroupSheet() },
            condition: { [self] in keyHost()?.window?.attachedSheet != nil },
            assert: { [self] in
                guard let sheet = keyHost()?.window?.attachedSheet, let root = sheet.contentView,
                      let popup = probeFindPopUp(root), popup.numberOfItems > 3 else {
                    throw ProbeFailure("the group sheet has no color presets")
                }
                popup.selectItem(at: 3)
                probeSendKey(sheet, keyCode: 53, characters: "\u{1b}")
            }))
        probe.addStateful(ProbeStep(
            name: "tab-group-sheet-cancelled", timeout: 5,
            condition: { [self] in keyHost()?.window?.attachedSheet == nil },
            assert: { [self] in
                print("UIPROBE-TABGROUP-SHEET cancelled_created_nothing=\(tg7Tabs[1].tabGroupId == nil)")
                guard tg7Tabs[1].tabGroupId == nil else { throw ProbeFailure("a cancelled group sheet created a group") }
            }))
        // Right-click ▸ Add to Group ▸ New Group…: one sheet; an empty name
        // falls back to "Group N"; the chosen color sticks.
        probe.addStateful(ProbeStep(
            name: "tab-group-menu-new-group", timeout: 5,
            action: { openNewGroupSheet() },
            condition: { [self] in keyHost()?.window?.attachedSheet != nil },
            assert: { [self] in
                guard let sheet = keyHost()?.window?.attachedSheet, let root = sheet.contentView,
                      let field = probeFindField(root), let popup = probeFindPopUp(root) else {
                    throw ProbeFailure("New Group did not open a sheet")
                }
                field.stringValue = ""
                popup.selectItem(at: 3)
                guard probePressReturn(in: sheet, expectedTitle: "Create") else {
                    throw ProbeFailure("Return is not the sheet's Create")
                }
            }))
        probe.addStateful(ProbeStep(
            name: "tab-group-menu-new-group-created", timeout: 5,
            condition: { [self] in keyHost()?.window?.attachedSheet == nil && tg7Tabs[1].tabGroupId != nil },
            assert: { [self] in
                guard let host = keyHost(), let id = tg7Tabs[1].tabGroupId, let group = tabGroups[id] else {
                    throw ProbeFailure("New Group created nothing")
                }
                tg7Group = id
                let members = host.tabs.filter { $0.tabGroupId == id }.map(\.tabId)
                let contiguous = TabGroupOrder.isContiguous(host.entries())
                let label = host.tabStrip.probeGroupLabelText(of: id) ?? ""
                let pickedColor = group.color == Self.workspaceColorPresets[3].hex
                print("UIPROBE-TABGROUP-NEW name=\(group.name.debugDescription) members=\(members.count) contiguous=\(contiguous) label=\(label.debugDescription) picked_color=\(pickedColor) selection_cleared=\(host.tabStrip.probeSelection.isEmpty)")
                guard group.name.hasPrefix("Group "), members == [tg7Tabs[1].tabId, tg7Tabs[2].tabId],
                      contiguous, label == group.name, pickedColor else {
                    throw ProbeFailure("New Group did not group the selection under a default name")
                }
            }))
        // Drop an ungrouped tab onto the COLLAPSED label: it joins at the end
        // and the group stays collapsed (review focus #2).
        probe.addStateful(ProbeStep(
            name: "tab-group-drop-on-label",
            assert: { [self] in
                guard let host = keyHost(), let id = tg7Group else { throw ProbeFailure("no group from the menu leg") }
                let strip = host.tabStrip!
                host.select(tg7Tabs[0], revealing: false)
                setGroupCollapsed(id, true)
                strip.layoutSubtreeIfNeeded()
                guard let center = strip.probeLabelCenterInWindow(id) else { throw ProbeFailure("no label to drop on") }
                _ = strip.probeDragTab(tg7Tabs[3].tabId, to: center)
                let members = host.tabs.filter { $0.tabGroupId == id }.map(\.tabId)
                let stillCollapsed = tabGroups[id]?.collapsed == true
                print("UIPROBE-TABGROUP-DROP members=\(members.count) last_is_dropped=\(members.last == tg7Tabs[3].tabId) still_collapsed=\(stillCollapsed)")
                guard members.last == tg7Tabs[3].tabId, members.count == 3, stillCollapsed,
                      TabGroupOrder.isContiguous(host.entries()) else {
                    throw ProbeFailure("dropping a tab on a collapsed label did not add it to the end of that group")
                }
            }))
        // Drag a label past another (collapsed) group: the whole group moves
        // and both keep their ids (Codex note on Task 1).
        probe.addStateful(ProbeStep(
            name: "tab-group-label-drag",
            assert: { [self] in
                guard let host = keyHost(), let g = tg7Group else { throw ProbeFailure("no group") }
                let strip = host.tabStrip!
                setGroupCollapsed(g, false)
                guard let h = createGroup(named: "Probe H", from: [tg7Tabs[5]]) else { throw ProbeFailure("no second group") }
                setGroupCollapsed(h, true)
                strip.layoutSubtreeIfNeeded()
                guard let hCenter = strip.probeLabelCenterInWindow(h) else { throw ProbeFailure("no label for h") }
                strip.probeDragLabel(g, to: NSPoint(x: hCenter.x + 4, y: hCenter.y))
                let entries = host.entries()
                let firstG = entries.firstIndex { $0.groupId == g } ?? -1
                let lastH = entries.lastIndex { $0.groupId == h } ?? Int.max
                let gCount = entries.filter { $0.groupId == g }.count
                print("UIPROBE-TABGROUP-LABELDRAG g_after_h=\(firstG > lastH) g_members=\(gCount) contiguous=\(TabGroupOrder.isContiguous(entries)) h_collapsed=\(tabGroups[h]?.collapsed == true)")
                guard firstG > lastH, gCount == 3, TabGroupOrder.isContiguous(entries), tabGroups[h] != nil else {
                    throw ProbeFailure("dragging a label past a collapsed group did not move the whole group intact")
                }
            }))
        // View ▸ Collapse All / Expand All Tab Groups (the real menu items).
        probe.addStateful(ProbeStep(
            name: "tab-group-collapse-all-menu",
            assert: { [self] in
                guard let host = keyHost(), let view = NSApp.mainMenu?.items.first(where: { $0.title == "View" })?.submenu,
                      let collapse = view.items.first(where: { $0.title == "Collapse All Tab Groups" }),
                      let expand = view.items.first(where: { $0.title == "Expand All Tab Groups" }),
                      let collapseAction = collapse.action, let expandAction = expand.action else {
                    throw ProbeFailure("View menu lacks Collapse/Expand All Tab Groups")
                }
                let groups = groupsInStripOrder(host).map(\.id)
                NSApp.sendAction(collapseAction, to: collapse.target, from: collapse)
                let allCollapsed = groups.allSatisfy { tabGroups[$0]?.collapsed == true }
                NSApp.sendAction(expandAction, to: expand.target, from: expand)
                let allExpanded = groups.allSatisfy { tabGroups[$0]?.collapsed == false }
                let keys = "\(collapse.keyEquivalentModifierMask.contains(.control))\(collapse.keyEquivalentModifierMask.contains(.command))"
                print("UIPROBE-TABGROUP-ALL groups=\(groups.count) collapsed=\(allCollapsed) expanded=\(allExpanded) ctrl_cmd=\(keys)")
                guard groups.count >= 2, allCollapsed, allExpanded else {
                    throw ProbeFailure("Collapse/Expand All did not apply to every group in the window")
                }
            }))
        // Codex Task 7 review: a dragged selection keeps its order even when
        // the drag crosses another selected tab; a release over the tab's own
        // workspace chip changes nothing.
        probe.addStateful(ProbeStep(
            name: "tab-group-multi-drag-order",
            assert: { [self] in
                guard let host = keyHost() else { throw ProbeFailure("no key host") }
                let strip = host.tabStrip!
                let previouslySelected = host.selectedTab
                defer { if let previouslySelected, host.tabs.contains(where: { $0 === previouslySelected }) { host.select(previouslySelected, revealing: false) } }
                for tab in host.tabs where tab.tabGroupId != nil { tab.tabGroupId = nil }
                tabGroupsChanged(in: host)
                let (a, c, d) = (host.tabs[0], host.tabs[2], host.tabs[3])
                strip.probeClickTab(a.tabId, modifiers: [])
                strip.probeClickTab(c.tabId, modifiers: .command)
                guard let dFrame = strip.probeItemFrameInWindow(of: d.tabId) else { throw ProbeFailure("no frame for d") }
                _ = strip.probeDragTab(a.tabId, to: NSPoint(x: dFrame.maxX - 2, y: dFrame.midY))
                let ids = host.tabs.map(\.tabId)
                let ia = ids.firstIndex(of: a.tabId) ?? -1, ic = ids.firstIndex(of: c.tabId) ?? -1
                let id_ = ids.firstIndex(of: d.tabId) ?? -1
                print("UIPROBE-TABGROUP-MULTIDRAG a=\(ia) c=\(ic) d=\(id_) block_in_order=\(ic == ia + 1) after_d=\(ia > id_)")
                guard ic == ia + 1, ia > id_ else {
                    throw ProbeFailure("a dragged selection lost its order (or did not land past d)")
                }
            }))
        probe.addStateful(ProbeStep(
            name: "tab-group-own-chip-noop",
            assert: { [self] in
                guard let host = keyHost(), let bar = host.workspaceBar, !bar.isHiddenOrHasHiddenAncestor else {
                    probe.skipLine(step: "tab-group-own-chip-noop", reason: "workspace_bar=false")
                    return
                }
                let strip = host.tabStrip!
                let previouslySelected = host.selectedTab
                defer { if let previouslySelected, host.tabs.contains(where: { $0 === previouslySelected }) { host.select(previouslySelected, revealing: false) } }
                let (a, c) = (host.tabs[0], host.tabs[2])
                strip.probeClickTab(a.tabId, modifiers: [])
                strip.probeClickTab(c.tabId, modifiers: .command)
                guard let own = bar.probeChipView(a.workspaceId) else { throw ProbeFailure("no own chip") }
                let before = host.tabs.map(\.tabId)
                _ = strip.probeDragTab(a.tabId, to: own.convert(NSPoint(x: own.bounds.midX, y: own.bounds.midY), to: nil))
                let after = host.tabs.map(\.tabId)
                print("UIPROBE-TABGROUP-OWNCHIP unchanged=\(before == after) same_workspace=\(a.workspaceId == c.workspaceId)")
                guard before == after else { throw ProbeFailure("a release over the tab's own chip gathered or moved tabs") }
            }))
        // Codex Task 7 review 2: a frozen multi-drag that crosses another
        // selected tab and lands on a trailing collapsed label appends in the
        // frozen order; a drag that previews a reorder and is released over
        // its own chip restores the original order.
        probe.addStateful(ProbeStep(
            name: "tab-group-drop-frozen-order",
            assert: { [self] in
                guard let host = keyHost() else { throw ProbeFailure("no key host") }
                try ensureTabs(6, in: host, label: "tab-group-drop-frozen-order")
                let strip = host.tabStrip!
                let previouslySelected = host.selectedTab
                defer { if let previouslySelected, host.tabs.contains(where: { $0 === previouslySelected }) { host.select(previouslySelected, revealing: false) } }
                for tab in host.tabs where tab.tabGroupId != nil { tab.tabGroupId = nil }
                tabGroupsChanged(in: host)
                let (a, c) = (host.tabs[0], host.tabs[2])
                guard let g = createGroup(named: "Tail", from: [host.tabs[4], host.tabs[5]]) else { throw ProbeFailure("no group") }
                strip.probeClickTab(host.tabs[1].tabId, modifiers: [])
                setGroupCollapsed(g, true)
                strip.probeClickTab(a.tabId, modifiers: [])
                strip.probeClickTab(c.tabId, modifiers: .command)
                strip.layoutSubtreeIfNeeded()
                guard let cFrame = strip.probeItemFrameInWindow(of: c.tabId),
                      let label = strip.probeLabelCenterInWindow(g) else { throw ProbeFailure("no frames") }
                _ = strip.probeDragTab(a.tabId, to: label, via: [NSPoint(x: cFrame.maxX - 2, y: cFrame.midY)])
                let members = host.tabs.filter { $0.tabGroupId == g }.map(\.tabId)
                print("UIPROBE-TABGROUP-FROZENDROP tail=\(members.suffix(2) == [a.tabId, c.tabId]) members=\(members.count)")
                guard members.suffix(2) == [a.tabId, c.tabId], members.count == 4 else {
                    throw ProbeFailure("a frozen multi-drag onto a collapsed label did not append in the frozen order")
                }
                for tab in host.tabs where tab.tabGroupId != nil { tab.tabGroupId = nil }
                tabGroupsChanged(in: host)
            }))
        probe.addStateful(ProbeStep(
            name: "tab-group-invalid-release-restores",
            assert: { [self] in
                guard let host = keyHost(), let bar = host.workspaceBar, !bar.isHiddenOrHasHiddenAncestor else {
                    probe.skipLine(step: "tab-group-invalid-release-restores", reason: "workspace_bar=false")
                    return
                }
                let strip = host.tabStrip!
                let previouslySelected = host.selectedTab
                defer { if let previouslySelected, host.tabs.contains(where: { $0 === previouslySelected }) { host.select(previouslySelected, revealing: false) } }
                let (a, c, d) = (host.tabs[0], host.tabs[2], host.tabs[3])
                strip.probeClickTab(a.tabId, modifiers: [])
                strip.probeClickTab(c.tabId, modifiers: .command)
                guard let dFrame = strip.probeItemFrameInWindow(of: d.tabId), let own = bar.probeChipView(a.workspaceId) else {
                    throw ProbeFailure("no frames")
                }
                let before = host.entries()
                _ = strip.probeDragTab(a.tabId, to: own.convert(NSPoint(x: own.bounds.midX, y: own.bounds.midY), to: nil),
                                       via: [NSPoint(x: dFrame.maxX - 2, y: dFrame.midY)])
                let restored = host.entries() == before
                print("UIPROBE-TABGROUP-INVALIDRELEASE restored=\(restored)")
                guard restored else { throw ProbeFailure("an own-chip release kept the drag's preview reorder") }
            }))
        // The selection clears when a group holding selected tabs collapses,
        // on Esc, and on a workspace switch; Esc with no selection still
        // reaches the terminal.
        probe.addStateful(ProbeStep(
            name: "tab-group-selection-clears", timeout: 10,
            assert: { [self] in
                guard let host = keyHost(), let window = host.window else { throw ProbeFailure("no key host") }
                let strip = host.tabStrip!
                let previouslySelected = host.selectedTab
                defer { if let previouslySelected, host.tabs.contains(where: { $0 === previouslySelected }) { host.select(previouslySelected, revealing: false) } }
                let (b, d) = (host.tabs[1], host.tabs[3])
                guard let g = createGroup(named: "Clears", from: [b]) else { throw ProbeFailure("no group") }
                strip.probeClickTab(b.tabId, modifiers: [])
                strip.probeClickTab(d.tabId, modifiers: .command)
                let spanning = strip.probeSelection.count == 2
                setGroupCollapsed(g, true)
                let clearedByCollapse = strip.probeSelection.isEmpty
                setGroupCollapsed(g, false)
                strip.probeClickTab(host.tabs[0].tabId, modifiers: [])
                strip.probeClickTab(d.tabId, modifiers: .command)
                let pane = host.selectedTab?.currentPane()
                let bytesBefore = pane?.probeInputBytes ?? 0
                probeSendKey(window, keyCode: 53, characters: "\u{1b}")
                let clearedByEsc = strip.probeSelection.isEmpty
                let escSwallowed = (pane?.probeInputBytes ?? 0) == bytesBefore
                probeSendKey(window, keyCode: 53, characters: "\u{1b}")
                let escReachedTerminal = (pane?.probeInputBytes ?? 0) > bytesBefore
                pane?.send(txt: "\u{03}")   // leave the shell's line editor clean
                // A click into the terminal ends a lingering selection, so the
                // next Esc reaches the pty (final review).
                strip.probeClickTab(host.tabs[0].tabId, modifiers: [])
                strip.probeClickTab(d.tabId, modifiers: .command)
                var clickClears = false, escAfterClick = false
                if let pane = host.selectedTab?.currentPane() {
                    let at = pane.convert(NSPoint(x: pane.bounds.midX, y: pane.bounds.midY), to: nil)
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        if let ev = NSEvent.mouseEvent(with: type, location: at, modifierFlags: [],
                                                       timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: window.windowNumber, context: nil,
                                                       eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) {
                            window.sendEvent(ev)
                        }
                    }
                    clickClears = strip.probeSelection.isEmpty
                    let before = pane.probeInputBytes
                    probeSendKey(window, keyCode: 53, characters: "\u{1b}")
                    escAfterClick = pane.probeInputBytes > before
                    pane.send(txt: "\u{03}")
                }
                for tab in host.tabs where tab.tabGroupId != nil { tab.tabGroupId = nil }
                tabGroupsChanged(in: host)
                print("UIPROBE-TABGROUP-CLEARS spanning=\(spanning) collapse=\(clearedByCollapse) esc=\(clearedByEsc) esc_swallowed=\(escSwallowed) esc_reached_terminal=\(escReachedTerminal) click_clears=\(clickClears) esc_after_click=\(escAfterClick)")
                // The workspace-switch clear is tab-group-switch-clears-secondary.
                guard spanning, clearedByCollapse, clearedByEsc, escSwallowed, escReachedTerminal, clickClears, escAfterClick else {
                    throw ProbeFailure("the selection did not clear on collapse / Esc, or Esc stopped reaching the terminal")
                }
            }))

        // Close a multi-selection that includes the selected tab: one confirm
        // (when confirm_close_tab is on), every target closed (review focus #5).
        var tg7Closing: [TerminalWindowController] = []
        probe.addStateful(ProbeStep(
            name: "tab-group-menu-multi-close", timeout: 5,
            action: { [self] in
                guard let host = keyHost() else { return }
                let strip = host.tabStrip!
                for tab in host.tabs where tab.tabGroupId != nil { tab.tabGroupId = nil }
                tabGroupsChanged(in: host)
                try? ensureTabs(4, in: host, label: "tab-group-menu-multi-close")
                // Picked fresh from this window (earlier legs may re-pair
                // windows): the last tab, made active, plus its neighbour.
                let last = host.tabs[host.tabs.count - 1], neighbour = host.tabs[host.tabs.count - 2]
                tg7Closing = [neighbour, last]
                strip.probeClickTab(last.tabId, modifiers: [])
                strip.probeClickTab(neighbour.tabId, modifiers: .command)
                guard let menu = strip.probeContextMenu(for: last.tabId),
                      let close = menu.items.first(where: { $0.title == "Close 2 Tabs" }),
                      let action = close.action else { return }
                NSApp.sendAction(action, to: close.target, from: close)
            },
            condition: { [self] in
                keyHost()?.window?.attachedSheet != nil
                    || tg7Closing.allSatisfy { tab in !controllers.contains { $0 === tab } }
            },
            assert: { [self] in
                if config.confirmCloseTab, keyHost()?.window?.attachedSheet == nil {
                    throw ProbeFailure("confirm_close_tab is on but closing two tabs asked nothing")
                }
                if let sheet = keyHost()?.window?.attachedSheet {
                    let title = (sheet.contentView.flatMap { probeFindButton($0, title: "Close Tabs") }) != nil
                    print("UIPROBE-TABGROUP-CLOSE2 one_sheet=true close_tabs_button=\(title)")
                    guard title, probePressReturn(in: sheet, expectedTitle: "Close Tabs") else {
                        throw ProbeFailure("the multi-close confirm is not one 'Close Tabs' sheet")
                    }
                }
            }))
        probe.addStateful(ProbeStep(
            name: "tab-group-menu-multi-close-done", timeout: 5,
            condition: { [self] in
                keyHost()?.window?.attachedSheet == nil
                    && tg7Closing.allSatisfy { tab in !controllers.contains { $0 === tab } }
            },
            assert: { [self] in
                let host = keyHost()
                print("UIPROBE-TABGROUP-CLOSE2 closed=\(tg7Closing.count) no_second_sheet=\(host?.window?.attachedSheet == nil) selected_alive=\(host?.selectedTab != nil)")
                guard host?.selectedTab != nil else { throw ProbeFailure("no tab selected after closing the selection") }
                for tab in host?.tabs ?? [] where tab.tabGroupId != nil { tab.tabGroupId = nil }
                if let host { tabGroupsChanged(in: host) }
                if let previous = tg7Selected, let host, host.tabs.contains(where: { $0 === previous }) {
                    host.select(previous, revealing: false)
                }
            }))

        // A workspace switch clears an unpaired secondary window's selection.
        probe.addStateful(ProbeStep(
            name: "tab-group-switch-clears-secondary", timeout: 10,
            assert: { [self] in
                guard let host = keyHost(), !isDropdownMode else {
                    probe.skipLine(step: "tab-group-switch-clears-secondary", reason: "drop-down mode keeps one window")
                    return
                }
                try ensureTabs(6, in: host, label: "tab-group-switch-clears-secondary")
                let previous = host.selectedTab
                let moved = [host.tabs[4], host.tabs[5]]
                let secondary = makeHost(frame: nil)
                for tab in moved { host.detach(tab); secondary.attach(tab, select: true) }
                secondary.showWindow(nil)
                secondary.tabStrip.probeClickTab(moved[0].tabId, modifiers: [])
                secondary.tabStrip.probeClickTab(moved[1].tabId, modifiers: .command)
                let selectedBefore = secondary.tabStrip.probeSelection.count
                var cleared = false
                if let other = createWorkspace(named: "Two To One Probe") {
                    switchToWorkspace(other)
                    switchToWorkspace(tgHome)
                    // The switch may re-pair windows: read every strip that
                    // holds the moved tabs now.
                    cleared = moved.allSatisfy { $0.host?.tabStrip.probeSelection.isEmpty ?? true }
                    forgetWorkspace(other)
                }
                // Back into one window, wherever the switch left them.
                if let main = keyHost() ?? hosts.first(where: { !$0.tabs.isEmpty }) {
                    for tab in moved where tab.host !== main {
                        tab.host?.detach(tab)
                        main.attach(tab, select: false)
                    }
                    if let previous, main.tabs.contains(where: { $0 === previous }) {
                        main.select(previous, revealing: false)
                    }
                }
                print("UIPROBE-TABGROUP-SWITCH2 selected_before=\(selectedBefore) secondary_cleared=\(cleared)")
                guard selectedBefore == 2, cleared else {
                    throw ProbeFailure("an unpaired secondary window kept its selection across a workspace switch")
                }
            }))

        probe.addStateful(ProbeStep(
            name: "tab-group-teardown", timeout: 10,
            action: { [self] in
                switchToWorkspace(tgReturn)
                if tgHome != StateStore.defaultWorkspaceId { forgetWorkspace(tgHome) }
            },
            condition: { [self] in activeWorkspaceId == tgReturn && keyHost()?.probeCrossfadeActive == false }))

        // Founder ask 2026-11-30: with the drop-down off and window_hotkey on,
        // the hotkey (and Shell ▸ Toggle Drop-down Terminal) hides memterm or
        // brings it back; off, it does nothing in window mode.
        probe.add(ProbeStep(
            name: "window-hotkey-toggles",
            assert: { [self] in
                guard !config.dropdownEnabled else {
                    probe.skipLine(step: "window-hotkey-toggles", reason: "drop-down on")
                    return
                }
                let saved = config
                defer { applyConfigLive(saved) }
                dropdown.probeResetWindowHotkey()
                dropdown.toggle()
                let offDoesNothing = dropdown.probeLastWindowHotkeyAction == nil
                var on = config
                on.dropdownWindowHotkey = true
                applyConfigLive(on)
                toggleDropdown(nil)   // the menu twin of the hotkey
                let expected = WindowHotkey.action(appActive: NSApp.isActive, appHidden: NSApp.isHidden,
                                                   hasVisibleWindow: hosts.contains { $0.window?.isVisible == true })
                let acted = dropdown.probeLastWindowHotkeyAction
                print("UIPROBE-WINHOTKEY off_does_nothing=\(offDoesNothing) action=\(acted.map { "\($0)" } ?? "nil") expected=\(expected) registered=\(dropdown.probeRegisteredHotkey ?? "none")")
                guard offDoesNothing, acted == expected, dropdown.probeRegisteredHotkey == nil else {
                    throw ProbeFailure("window-mode hotkey toggle did not decide hide/show (or registered a hotkey in an automated run)")
                }
                // Codex hold 2026-11-30: show brings back the ACTIVE
                // workspace's window (no global activation needed here):
                // order it out, present, it is the one back on screen.
                // Two windows in the active workspace, the SECOND focused:
                // that one comes back.
                guard let own = hosts.first(where: { $0.workspaceId == activeWorkspaceId && !$0.tabs.isEmpty })
                else { throw ProbeFailure("no window in the active workspace") }
                try ensureTabs(3, in: own, label: "window-hotkey-toggles")
                guard let spare = own.tabs.last(where: { $0 !== own.selectedTab && $0 !== controllers.first })
                else { throw ProbeFailure("no spare tab for a second window") }
                let second = makeHost(frame: nil)
                own.detach(spare)
                second.attach(spare, select: true)
                second.showWindow(nil)
                second.focusWindow()
                defer {
                    // Back where it was; the emptied second window closes.
                    second.detach(spare)
                    own.attach(spare, select: false)
                    own.focusWindow()
                }
                own.window?.orderOut(nil)
                second.window?.orderOut(nil)
                let hostCount = hosts.count
                presentActiveWorkspaceWindow()
                let back = second.window?.isVisible == true && own.window?.isVisible != true
                let resident = !lastWindowTerminates(windowHotkey: true, hasTabs: false)
                print("UIPROBE-WINHOTKEY show_last_focused_host=\(back) no_extra_window=\(hosts.count == hostCount) resident=\(resident)")
                guard back, hosts.count == hostCount, resident else {
                    throw ProbeFailure("window-mode show did not bring back the active workspace's window (or the app would quit windowless)")
                }
            }))

        // ---------------------------------------------------------------
        // Founder bug 2026-11-30: one red-button click archived all 13 tabs
        // of a window. The window close asks first (confirm_close_tab);
        // Cancel keeps everything, Close Window closes it.
        // ---------------------------------------------------------------
        var closeHost: WindowHostController?
        var closeOrigin: WindowHostController?
        var closeTabs: [TerminalWindowController] = []
        var swappedOut: [TerminalWindowController] = []
        var closeSetupError: Error?   // the action cannot throw; assert reports it
        probe.addStateful(ProbeStep(
            name: "window-close-confirms", timeout: 5,
            action: { [self] in
                guard config.confirmCloseTab, let host = keyHost() else { return }
                do { try ensureTabs(6, in: host, label: "window-close-confirms") } catch {
                    closeSetupError = error
                    return
                }
                let moved = [host.tabs[host.tabs.count - 1], host.tabs[host.tabs.count - 2]]
                let fresh = makeHost(frame: nil)
                for tab in moved { host.detach(tab); fresh.attach(tab, select: true) }
                fresh.showWindow(nil)
                closeHost = fresh
                closeOrigin = host
                closeTabs = moved
                fresh.window?.performClose(nil)
            },
            condition: { [self] in
                !config.confirmCloseTab || closeSetupError != nil || closeHost?.window?.attachedSheet != nil
            },
            assert: { [self] in
                if let closeSetupError { throw closeSetupError }
                guard config.confirmCloseTab else {
                    probe.skipLine(step: "window-close-confirms", reason: "confirm_close_tab=false")
                    return
                }
                guard let sheet = closeHost?.window?.attachedSheet else { throw ProbeFailure("no confirm sheet") }
                func texts(_ view: NSView) -> [String] {
                    ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts)
                }
                let named = (sheet.contentView.map(texts) ?? []).contains { $0.contains("its 2 tabs") }
                print("UIPROBE-WINCLOSE sheet=true names_tabs=\(named)")
                guard named else { throw ProbeFailure("the window-close confirm does not say how many tabs close") }
                probeSendKey(sheet, keyCode: 53, characters: "\u{1b}")   // Cancel
            }))
        probe.addStateful(ProbeStep(
            name: "window-close-cancel-keeps", timeout: 5,
            condition: { [self] in !config.confirmCloseTab || closeHost?.window?.attachedSheet == nil },
            assert: { [self] in
                guard config.confirmCloseTab, let host = closeHost else { return }
                let kept = host.window?.isVisible == true && closeTabs.allSatisfy { tab in controllers.contains { $0 === tab } }
                print("UIPROBE-WINCLOSE cancel_kept=\(kept)")
                guard kept else { throw ProbeFailure("cancelling the window-close confirm still closed tabs") }
                host.window?.performClose(nil)
            }))
        // Codex hold 2026-11-30: the sheet approves the tabs it named. Swap
        // the window's tabs for a different pair (same count) under the
        // sheet, confirm: nothing closes, both pairs survive.
        probe.addStateful(ProbeStep(
            name: "window-close-swap-voids", timeout: 5,
            condition: { [self] in !config.confirmCloseTab || closeHost?.window?.attachedSheet != nil },
            assert: { [self] in
                guard config.confirmCloseTab, let host = closeHost, let origin = closeOrigin,
                      let sheet = host.window?.attachedSheet else { return }
                // Never the origin's selected tab or controllers.first: later
                // legs rely on both staying put.
                let keepSelected = origin.selectedTab
                let incoming = Array(origin.tabs.filter { tab in
                    !closeTabs.contains { $0 === tab } && tab !== keepSelected && tab !== controllers.first
                }.suffix(2))
                guard incoming.count == 2 else { throw ProbeFailure("origin host has no spare pair to swap in") }
                // In first, so the probe host never empties (an emptied host closes).
                for tab in incoming { origin.detach(tab); host.attach(tab, select: true) }
                for tab in closeTabs { host.detach(tab); origin.attach(tab, select: false) }
                if let keepSelected, origin.selectedTab !== keepSelected { origin.select(keepSelected) }
                swappedOut = closeTabs
                closeTabs = incoming
                // "Don't ask me again" on a voided approval must not stick.
                func buttons(_ view: NSView) -> [NSButton] {
                    ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons)
                }
                guard let suppress = (sheet.contentView.map(buttons) ?? []).first(where: { $0.title == "Don't ask me again" })
                else { throw ProbeFailure("the window-close sheet has no Don't ask me again box") }
                suppress.state = .on
                guard probePressReturn(in: sheet, expectedTitle: "Close Window") else {
                    throw ProbeFailure("Return is not the sheet's Close Window")
                }
            }))
        probe.addStateful(ProbeStep(
            name: "window-close-swap-kept", timeout: 5,
            // closeHost is the fixture marker (set only when confirm_close_tab
            // was on at setup): a preference flipped since then must FAIL
            // here, not skip.
            condition: { [self] in
                closeHost == nil || closeHost?.probeVoidedCloseApproval == true
                    || !hosts.contains { $0 === closeHost }
            },
            assert: { [self] in
                guard let host = closeHost else { return }
                let alive = { (set: [TerminalWindowController]) in set.allSatisfy { tab in self.controllers.contains { $0 === tab } } }
                let kept = hosts.contains { $0 === host } && host.window?.isVisible == true
                print("UIPROBE-WINCLOSE swap_voided=\(host.probeVoidedCloseApproval) window_kept=\(kept) swapped_in_alive=\(alive(closeTabs)) swapped_out_alive=\(alive(swappedOut)) still_asks=\(config.confirmCloseTab)")
                guard host.probeVoidedCloseApproval, kept, alive(closeTabs), alive(swappedOut) else {
                    throw ProbeFailure("a confirm for one tab set closed a different set swapped in under the sheet")
                }
                guard config.confirmCloseTab else {
                    throw ProbeFailure("Don't ask me again on a voided close turned confirmations off")
                }
                host.window?.performClose(nil)   // asks afresh for the pair it holds now
            }))
        probe.addStateful(ProbeStep(
            name: "window-close-confirmed", timeout: 5,
            condition: { [self] in !config.confirmCloseTab || closeHost?.window?.attachedSheet != nil },
            assert: { [self] in
                guard config.confirmCloseTab, let sheet = closeHost?.window?.attachedSheet else { return }
                guard probePressReturn(in: sheet, expectedTitle: "Close Window") else {
                    throw ProbeFailure("Return is not the sheet's Close Window")
                }
            }))
        probe.addStateful(ProbeStep(
            name: "window-close-closed", timeout: 5,
            condition: { [self] in
                !config.confirmCloseTab || (!hosts.contains { $0 === closeHost }
                    && closeTabs.allSatisfy { tab in !controllers.contains { $0 === tab } })
            },
            assert: { [self] in
                if config.confirmCloseTab { print("UIPROBE-WINCLOSE confirmed_closed=true") }
                closeHost = nil
                closeOrigin = nil
                closeTabs = []
                swappedOut = []
            }))

        // ---------------------------------------------------------------
        // Per-tab activity: output on an unselected tab → active → decays to
        // unseen → clears on select. Condition-driven now (the old fixed
        // 0.6 s / 1.8 s gaps raced the decay clock under load).
        // ---------------------------------------------------------------
        probe.addStateful(ProbeStep(
            name: "tab-activity-marks", timeout: 10,
            action: { [self] in
                controllers.first?.allPanes().first?.send(txt: "echo probe-activity\r")
            },
            condition: { [self] in
                controllers.first?.activityStateForProbe() == .active
            },
            assert: { [self] in
                print("UIPROBE-ACT after_output=\(controllers.first.map { $0.activityStateForProbe() } ?? .idle)")
            }))
        probe.addStateful(ProbeStep(
            name: "tab-activity-decays", timeout: 10,
            condition: { [self] in
                controllers.first?.activityStateForProbe() == .unseen
            },
            assert: { [self] in
                print("UIPROBE-ACT after_decay=\(controllers.first.map { $0.activityStateForProbe() } ?? .idle)")
            }))

        // Keyboard contract: after host.select (the strip click path) the
        // first responder is a pane OF THE SELECTED TAB.
        probe.addStateful(ProbeStep(
            name: "focus-after-tab-select", timeout: 5,
            action: { [self] in
                if let first = controllers.first { first.host?.select(first) }
            },
            condition: { [self] in
                guard let host = keyHost(), let tab = host.selectedTab else { return false }
                let fr = host.window?.firstResponder as? PaneView
                return fr != nil && tab.allPanes().contains { $0 === fr }
            },
            assert: { [self] in
                let state = controllers.first.map { $0.activityStateForProbe() } ?? .idle
                print("UIPROBE-ACT after_select=\(state)")
                print("UIPROBE-FOCUS after_tab_select=true")
                guard state == .idle else {
                    throw ProbeFailure("selecting the tab must clear its activity mark")
                }
            },
            onFailure: {
                print("UIPROBE-FOCUS after_tab_select=false")
            }))

        // ---------------------------------------------------------------
        // Workspace activity + the FR-59 swap invariants (identity sets over
        // hosts, same visible window object, focus contract) — verbatim.
        // This leg also exercises the switch-fade path (fades are ON in
        // probe runs, unlike smoke — TESTING.md §2.6).
        // ---------------------------------------------------------------
        let defaultId = StateStore.defaultWorkspaceId
        var preSwitchHostIds = Set<ObjectIdentifier>()
        var preSwitchVisibleWindow: NSWindow?
        // Founder report 2026-12-16 ("memterm is lagging"): output only
        // moves activity marks; it never re-reads and reconfigures the bar.
        var fullBarUpdatesAtOutput = 0
        func fullBarUpdates() -> Int { hosts.reduce(0) { $0 + ($1.workspaceBar?.probeFullUpdates ?? 0) } }
        probe.addStateful(ProbeStep(
            name: "workspace-switch-hidden-output", timeout: 8,
            action: { [self] in
                guard let probeWs = probeWorkspaceId else {
                    probeFail("no Probe workspace")
                }
                print("UIPROBE-FADE enabled=\(switchFadeEnabled)")
                switchToWorkspace(probeWs)
            },
            condition: { [self] in
                activeWorkspaceId != defaultId
                    && controllers.contains {
                        $0.workspaceId == defaultId && $0.window?.isVisible != true
                    }
            },
            assert: { [self] in
                guard let hidden = controllers.first(where: { $0.workspaceId == defaultId })
                else { throw ProbeFailure("default workspace not hidden") }
                fullBarUpdatesAtOutput = fullBarUpdates()
                hidden.allPanes().first?.send(txt: "echo ws-activity\r")
            }))
        probe.addStateful(ProbeStep(
            name: "workspace-activity-marks", timeout: 10,
            condition: { [self] in workspaceActivityState(of: defaultId) != .idle },
            assert: { [self] in
                print("UIPROBE-WSACT after_output=\(workspaceActivityState(of: defaultId))")
            },
            onFailure: { [self] in
                print("UIPROBE-WSACT after_output=\(workspaceActivityState(of: defaultId))")
            }))
        probe.addStateful(ProbeStep(
            name: "workspace-activity-decays", timeout: 10,
            condition: { [self] in
                let chip = hosts
                    .first { $0.workspaceId == activeWorkspaceId }?
                    .workspaceBar?.chipActivityForProbe(workspaceId: defaultId)
                return workspaceActivityState(of: defaultId) == .unseen && chip == .unseen
            },
            assert: { [self] in
                print("UIPROBE-WSACT after_decay=unseen chip_state=unseen full_bar_updates=\(fullBarUpdates() - fullBarUpdatesAtOutput)")
                guard fullBarUpdates() == fullBarUpdatesAtOutput else {
                    throw ProbeFailure("output and decay reconfigured the whole workspace bar \(fullBarUpdates() - fullBarUpdatesAtOutput) time(s); only the marks should move")
                }
                // FR-59 swap invariants: record host + visible-window identity
                // so the switch-back can prove no window was created or
                // destroyed and the user keeps looking at the SAME window.
                preSwitchHostIds = Set(hosts.map(ObjectIdentifier.init))
                preSwitchVisibleWindow = hosts
                    .first { $0.window?.isVisible == true }?.window
            },
            onFailure: { [self] in
                let chip = hosts
                    .first { $0.workspaceId == activeWorkspaceId }?
                    .workspaceBar?.chipActivityForProbe(workspaceId: defaultId)
                print("UIPROBE-WSACT after_decay=\(workspaceActivityState(of: defaultId)) chip_state=\(chip.map(String.init(describing:)) ?? "nil")")
            }))
        probe.addStateful(ProbeStep(
            name: "workspace-swap-identity", timeout: 8,
            action: { [self] in switchToWorkspace(defaultId) },
            condition: { [self] in
                guard activeWorkspaceId == defaultId,
                      hosts.contains(where: { $0.window?.isVisible == true }),
                      let host = keyHost(),
                      let fr = host.window?.firstResponder as? PaneView,
                      host.selectedTab?.allPanes().contains(where: { $0 === fr }) == true
                else { return false }
                return true
            },
            assert: { [self] in
                let state = workspaceActivityState(of: defaultId)
                print("UIPROBE-WSACT after_switch=\(state)")
                guard state == .idle else {
                    throw ProbeFailure("switching back must clear the mark")
                }
                // Swap-in-place: the same host set, and the same window
                // object is the visible one.
                let sameHosts = Set(hosts.map(ObjectIdentifier.init)) == preSwitchHostIds
                let visibleNow = hosts.first { $0.window?.isVisible == true }?.window
                let sameWindow = visibleNow != nil && visibleNow === preSwitchVisibleWindow
                print("UIPROBE-SWAP same_hosts=\(sameHosts) same_visible_window=\(sameWindow) focus_in_pane=true")
                guard sameHosts, sameWindow else {
                    throw ProbeFailure("FR-59 swap must reuse the same hosts/window")
                }
            }))

        // Settings 2.0: the sectioned window must construct and load — and
        // (council #5) size PER SECTION at a fixed 560pt width: the Memory
        // path middle-truncates instead of stretching the window, and
        // switching sections resizes instead of staying stretched.
        probe.add(ProbeStep(
            name: "settings-window-builds",
            assert: { [self] in
                let settings = SettingsWindowController(app: self)
                print("UIPROBE-SETTINGS built=\(settings.window != nil)")
                guard settings.window != nil else {
                    throw ProbeFailure("settings window did not build")
                }
                var heights: [String: CGFloat] = [:]
                for section in ["General", "Appearance", "Terminal", "Memory"] {
                    settings.probeSelectSection(section)
                    let size = settings.probeContentSize
                    heights[section] = size.height
                    guard abs(size.width - 560) <= 0.5 else {
                        throw ProbeFailure("\(section) section stretched the window to \(size.width)pt wide")
                    }
                }
                let distinct = Set(heights.values.map { Int($0.rounded()) })
                print("UIPROBE-SETTINGS heights=\(heights.mapValues { Int($0) }) per_section=\(distinct.count > 1) path_truncates=\(settings.probeDiskUsageTruncatesMiddle) opacity_readout=\(settings.probeOpacityReadout)")
                guard distinct.count > 1 else {
                    throw ProbeFailure("window height identical across sections — not sizing per section")
                }
                guard settings.probeDiskUsageTruncatesMiddle else {
                    throw ProbeFailure("state-dir path does not middle-truncate")
                }
                guard settings.probeOpacityReadout.range(
                    of: #"^([0-9]+%|Opaque)$"#, options: .regularExpression) != nil else {
                    throw ProbeFailure("transparency readout reads \"\(settings.probeOpacityReadout)\"")
                }
                if ProbeSupport.visible, let win = settings.window {
                    // Council #5 evidence: the Memory section as composited
                    // (the loop above leaves Memory selected).
                    win.center()
                    win.orderFront(nil)
                    win.contentView?.layoutSubtreeIfNeeded()
                    win.displayIfNeeded()
                    probeCompositedShot(win, name: "council5-settings-memory")
                    win.orderOut(nil)
                }
            }))

        // ---------------------------------------------------------------
        // Inline workspace rename: editor takes focus INSIDE the strip;
        // commit hands the keyboard back to the pane (FocusIntent's
        // contract; the old fixed 0.4 s deadline raced the async handoff).
        // ---------------------------------------------------------------
        var renameHost: WindowHostController?
        probe.add(ProbeStep(
            name: "rename-commit-focus", timeout: 8,
            action: { [self] in
                guard config.workspaceBar else { return }
                guard let host = keyHost() else { probeFail("no host (rename leg)") }
                renameHost = host
                host.beginWorkspaceRename(activeWorkspaceId)
                let editorFocused = host.window?.firstResponder is NSTextView
                print("UIPROBE-RENAME editor_focused=\(editorFocused)")
                if !editorFocused { probeFail("rename editor did not take focus") }
                host.window?.makeFirstResponder(nil)  // commit via end-editing
            },
            condition: { [self] in
                !config.workspaceBar || (renameHost?.window?.firstResponder is PaneView)
            },
            assert: { [self] in
                guard config.workspaceBar else {
                    probe.skipLine(step: "rename-commit-focus", reason: "workspace_bar=false")
                    return
                }
                print("UIPROBE-RENAME focus_back_to_pane=true")
            },
            onFailure: {
                print("UIPROBE-RENAME focus_back_to_pane=false")
                print("UIPROBE-RENAME-DEBUG fr=\(String(describing: renameHost?.window?.firstResponder)) isWindow=\(renameHost?.window?.firstResponder === renameHost?.window) selected=\(String(describing: renameHost?.selectedTab?.displayTitle))")
            }))

        // Esc-cancel: the rename contract's other half — store keeps the old
        // name, keyboard returns to the pane, via the REAL field-editor
        // doCommand(cancelOperation:) path (keep-list: gesture fidelity).
        probe.add(ProbeStep(
            name: "rename-esc-cancel", timeout: 8,
            action: { [self] in
                guard config.workspaceBar else { return }
                guard let host = keyHost(), let window = host.window else {
                    probeFail("no host (esc leg)")
                }
                renameHost = host
                host.beginWorkspaceRename(activeWorkspaceId)
                guard let editor = window.firstResponder as? NSTextView else {
                    probeFail("esc leg: editor did not take focus")
                }
                editor.insertText("Garbage-Name",
                                  replacementRange: NSRange(location: 0,
                                                            length: (editor.string as NSString).length))
                editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            },
            condition: { [self] in
                !config.workspaceBar || (renameHost?.window?.firstResponder is PaneView)
            },
            assert: { [self] in
                guard config.workspaceBar else {
                    probe.skipLine(step: "rename-esc-cancel", reason: "workspace_bar=false")
                    return
                }
                let names = memory?.store.listWorkspaces().map { $0.name } ?? []
                let cancelled = !names.contains("Garbage-Name")
                print("UIPROBE-ESC cancelled=\(cancelled) focus_back_to_pane=true names=\(names)")
                guard cancelled else { throw ProbeFailure("Esc did not cancel the rename cleanly") }
            },
            onFailure: {
                print("UIPROBE-ESC focus_back_to_pane=false fr=\(String(describing: renameHost?.window?.firstResponder))")
            }))

        // ---------------------------------------------------------------
        // Chip click gate (founder polish 2026-09-01): rename is DOUBLE-CLICK
        // ONLY. Driven through the chip's REAL mouseDown with synthesized
        // events (gesture fidelity — the rename legs above enter via
        // beginWorkspaceRename and cannot see the click routing): a single
        // click on the ACTIVE chip must be a no-op (no editor, no switch), a
        // double click must open the inline editor.
        // ---------------------------------------------------------------
        var chipClickSingleOpened = true   // pessimistic until measured
        var chipClickDoubleOpened = false
        probe.add(ProbeStep(
            name: "chip-click-rename-gate", timeout: 8,
            action: { [self] in
                guard config.workspaceBar else { return }
                guard let host = keyHost(), let bar = host.workspaceBar,
                      let chip = bar.probeChipView(activeWorkspaceId) else {
                    probeFail("chip-click leg: no active workspace chip")
                }
                renameHost = host
                let center = NSPoint(x: chip.bounds.midX, y: chip.bounds.midY)
                guard let single = probeMouseEvent(.leftMouseDown, in: chip,
                                                   at: center, clickCount: 1),
                      let double = probeMouseEvent(.leftMouseDown, in: chip,
                                                   at: center, clickCount: 2) else {
                    probeFail("chip-click leg: could not synthesize events")
                }
                let wsBefore = activeWorkspaceId
                chip.mouseDown(with: single)
                chipClickSingleOpened = chip.probeIsEditing
                if chipClickSingleOpened {
                    probeFail("single click on the active chip opened the rename editor")
                }
                if activeWorkspaceId != wsBefore {
                    probeFail("single click on the active chip switched workspaces")
                }
                chip.mouseDown(with: double)
                chipClickDoubleOpened = chip.probeIsEditing
                guard chipClickDoubleOpened,
                      let editor = host.window?.firstResponder as? NSTextView else {
                    probeFail("double click on the active chip did not open the inline editor (editing=\(chipClickDoubleOpened))")
                }
                // Cancel through the real field-editor path; the condition
                // rides the focus handoff back to the pane.
                editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            },
            condition: { [self] in
                !config.workspaceBar || (renameHost?.window?.firstResponder is PaneView)
            },
            assert: { [self] in
                guard config.workspaceBar else {
                    probe.skipLine(step: "chip-click-rename-gate", reason: "workspace_bar=false")
                    return
                }
                print("UIPROBE-CHIPCLICK single_opened_editor=\(chipClickSingleOpened) double_opened_editor=\(chipClickDoubleOpened) focus_back_to_pane=true")
            },
            onFailure: {
                print("UIPROBE-CHIPCLICK single_opened_editor=\(chipClickSingleOpened) double_opened_editor=\(chipClickDoubleOpened) fr=\(String(describing: renameHost?.window?.firstResponder))")
            }))

        // ---------------------------------------------------------------
        // Founder 2026-10-02: a parked workspace leaves the bar entirely and
        // lives under Parked in the workspace menu.
        //
        // This leg replaces "parked-chip-click-ignored", which drove a real
        // mouseDown on a parked chip to prove a click did not unpark it
        // (founder 2026-09-21). That defect is now unreachable rather than
        // guarded: there is no parked chip to click. The assertion below is
        // the stronger one, so the older leg would be redundant even if a
        // parked chip still existed to drive.
        // ---------------------------------------------------------------
        final class ParkedAbsentProbe {
            var workspaceId: String?
            var openChipCount = 0
            var hasChipView = true
            var inChipFrames = true
            var listedUnderParked = false
            var isParkedInStore = false
        }
        let parkedAbsent = ParkedAbsentProbe()
        probe.add(ProbeStep(
            name: "parked-workspace-leaves-the-bar", timeout: 8,
            action: { [self] in
                guard config.workspaceBar else { return }
                guard let store = memory?.store else {
                    probeFail("parked-absent leg: no store")
                }
                let before = activeWorkspaceId
                guard let id = createWorkspace(named: "ParkAbsent Probe") else {
                    probeFail("parked-absent leg: could not create a workspace")
                }
                parkedAbsent.workspaceId = id
                if activeWorkspaceId != before { switchToWorkspace(before) }
                parkWorkspace(id)
                parkedAbsent.isParkedInStore = store.listWorkspaces()
                    .first(where: { $0.id == id })?.isParked == true

                guard let host = keyHost(), let bar = host.workspaceBar else {
                    probeFail("parked-absent leg: no workspace bar")
                }
                // Both views the bar exposes must agree the chip is gone: the
                // view itself, and the frame list the drag code resolves
                // drops against. A chip missing from one but not the other
                // would mean a drop could still target a parked workspace.
                parkedAbsent.hasChipView = bar.probeChipView(id) != nil
                let frames = bar.probeChipFrames()
                parkedAbsent.inChipFrames = frames.contains { $0.id == id }
                parkedAbsent.openChipCount = frames.count

                // And it must be reachable from the menu, or parking it would
                // simply lose it. Built through the real menu builder.
                let menu = makeWorkspacePopUpMenu()
                if let parkedItem = menu.items.first(where: { $0.title == "Parked" }),
                   let submenu = parkedItem.submenu {
                    parkedAbsent.listedUnderParked = submenu.items.contains {
                        ($0.representedObject as? String) == id
                    }
                }
            },
            assert: { [self] in
                defer { if let id = parkedAbsent.workspaceId { forgetWorkspace(id) } }
                guard config.workspaceBar else {
                    probe.skipLine(step: "parked-workspace-leaves-the-bar", reason: "workspace_bar=false")
                    return
                }
                print("UIPROBE-PARKED-ABSENT parked_in_store=\(parkedAbsent.isParkedInStore) chip_view=\(parkedAbsent.hasChipView) in_chip_frames=\(parkedAbsent.inChipFrames) open_chips=\(parkedAbsent.openChipCount) listed_under_parked=\(parkedAbsent.listedUnderParked)")
                guard parkedAbsent.isParkedInStore else {
                    throw ProbeFailure("the workspace did not park, so this leg proved nothing")
                }
                guard !parkedAbsent.hasChipView, !parkedAbsent.inChipFrames else {
                    throw ProbeFailure("a parked workspace still has a chip: view=\(parkedAbsent.hasChipView) frames=\(parkedAbsent.inChipFrames)")
                }
                // Non-vacuous: the bar still shows the open workspaces, so
                // this is not passing because the bar is empty.
                guard parkedAbsent.openChipCount > 0 else {
                    throw ProbeFailure("the bar lost every chip, not just the parked one")
                }
                guard parkedAbsent.listedUnderParked else {
                    throw ProbeFailure("parking a workspace removed it from the bar without listing it under Parked")
                }
            },
            onFailure: { [self] in
                if let id = parkedAbsent.workspaceId { forgetWorkspace(id) }
                print("UIPROBE-PARKED-ABSENT parked_in_store=\(parkedAbsent.isParkedInStore) chip_view=\(parkedAbsent.hasChipView) in_chip_frames=\(parkedAbsent.inChipFrames) open_chips=\(parkedAbsent.openChipCount) listed_under_parked=\(parkedAbsent.listedUnderParked)")
            }))

        // ---------------------------------------------------------------
        // Founder ask 2026-10-12: unparking must put every tab back in the
        // directory it was in, so a coding agent (claude, codex) resumes
        // against the right tree. Park closes the windows and kills the
        // processes; unpark runs journal → resurrect. Asserted on KERNEL
        // truth (the restored shells' real cwds), not the model's own
        // lastKnownCwd — and the codex tab must come back offering ITS
        // session, resolved from a fixture tree via the MEMTERM_CODEX_DIR
        // seam (the founder's real ~/.codex is never read). The "codex"
        // process is a symlink to /bin/sleep: argv[0] ends in /codex, which
        // is all detection looks at.
        // ---------------------------------------------------------------
        final class ParkCwdProbe {
            var workspaceId: String?
            var returnTo: String?
            var dirs: [String] = []          // realpath'd: kernel cwds are
            var codexDir = ""                // /private/var/…, never /var/…
            let codexId = "019e1f2a-3b4c-7d5e-8f60-718293a4b5c6"
            var restoredCwds: [String] = []
            var codexOffer: String?
            var otherOffers: [String] = []
        }
        let parkCwd = ParkCwdProbe()

        func realPath(_ url: URL) -> String {
            guard let resolved = realpath(url.path, nil) else { return url.path }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        func panes(ofWorkspace id: String?) -> [PaneView] {
            controllers.filter { $0.workspaceId == id }.flatMap { $0.allPanes() }
        }
        func kernelCwd(_ pane: PaneView) -> String? {
            guard let process = pane.process, process.running else { return nil }
            return ProcessInspector.cwd(of: process.shellPid)
        }
        func cleanUpParkCwd() {
            if let back = parkCwd.returnTo, activeWorkspaceId != back { switchToWorkspace(back) }
            if let id = parkCwd.workspaceId { forgetWorkspace(id) }
            parkCwd.workspaceId = nil
            unsetenv("MEMTERM_CODEX_DIR")
        }

        probe.addStateful(ProbeStep(
            name: "park-unpark-setup", timeout: 15,
            action: { [self] in
                let fm = FileManager.default
                let base = MemoryEngine.baseDir
                    .appendingPathComponent("park-cwd-probe-\(UUID().uuidString.prefix(8))")
                let alpha = base.appendingPathComponent("alpha dir")   // a space, on purpose
                let beta = base.appendingPathComponent("beta")
                let bin = base.appendingPathComponent("bin")
                do {
                    for dir in [alpha, beta, bin] {
                        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                    }
                    try fm.createSymbolicLink(atPath: bin.appendingPathComponent("codex").path,
                                              withDestinationPath: "/bin/sleep")
                } catch {
                    probeFail("park-unpark leg: fixture dirs: \(error)")
                }
                parkCwd.dirs = [realPath(alpha), realPath(beta)]
                parkCwd.codexDir = parkCwd.dirs[1]

                // Fixture Codex tree: one rollout whose session_meta names
                // the beta dir — the shape codex-cli writes.
                let codexRoot = base.appendingPathComponent("codex")
                let day = codexRoot.appendingPathComponent("sessions/2026/10/12")
                do {
                    try fm.createDirectory(at: day, withIntermediateDirectories: true)
                    let meta = "{\"type\":\"session_meta\",\"payload\":{\"cwd\":\"\(parkCwd.codexDir)\",\"id\":\"\(parkCwd.codexId)\"}}\n"
                    try meta.write(to: day.appendingPathComponent(
                        "rollout-2026-10-12T10-00-00-\(parkCwd.codexId).jsonl"),
                        atomically: true, encoding: .utf8)
                } catch {
                    probeFail("park-unpark leg: codex fixture: \(error)")
                }
                setenv("MEMTERM_CODEX_DIR", codexRoot.path, 1)

                parkCwd.returnTo = activeWorkspaceId
                guard let id = createWorkspace(named: "ParkCwd Probe") else {
                    probeFail("park-unpark leg: could not create a workspace")
                }
                parkCwd.workspaceId = id
                // Two plain tabs in the (inactive) workspace, the way the
                // kit's openTab places them: a hidden holder host.
                let holder = makeHost(frame: nil)
                for dir in parkCwd.dirs {
                    let tab = TerminalWindowController(app: self, workspaceId: id,
                                                       initialCwd: dir)
                    registerController(tab)
                    holder.attach(tab, select: true)
                }
                materializedWorkspaceIds.insert(id)
                memory?.scheduleTopologySave()
                // Single-quoted: the probe's own paths never contain a quote.
                let codexBin = bin.appendingPathComponent("codex").path
                panes(ofWorkspace: id).last?.send(txt: "'\(codexBin)' 600\r")
            },
            condition: {
                // Both shells really in their dirs, and the codex stand-in in
                // the foreground of the beta tab — park's capture needs both.
                let live = panes(ofWorkspace: parkCwd.workspaceId)
                guard live.count == 2,
                      Set(live.compactMap(kernelCwd)) == Set(parkCwd.dirs),
                      let beta = live.first(where: { kernelCwd($0) == parkCwd.codexDir }),
                      let process = beta.process,
                      let fg = ProcessInspector.foregroundPgid(masterFd: process.childfd),
                      let argv = ProcessInspector.argv(of: fg)
                else { return false }
                return argv.first?.hasSuffix("/codex") == true
            },
            assert: {},
            onFailure: {
                let live = panes(ofWorkspace: parkCwd.workspaceId)
                print("UIPROBE-PARK-CWD setup panes=\(live.count) kernel_cwds=\(live.map { kernelCwd($0) ?? "nil" }) want=\(parkCwd.dirs)")
                for (i, pane) in live.enumerated() {
                    let p = pane.process
                    let pid = p?.shellPid ?? -1
                    let screen = String(decoding: pane.visibleScreenBytes(live: true).bytes, as: UTF8.self)
                        .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }.suffix(6).joined(separator: " | ")
                    print("UIPROBE-PARK-PANE \(i) process=\(p != nil) running=\(p?.running ?? false) pid=\(pid) alive=\(pid > 0 && kill(pid, 0) == 0) cwd=\(pid > 0 ? ProcessInspector.cwd(of: pid) ?? "nil" : "-") screen=\(screen.debugDescription)")
                }
                cleanUpParkCwd()
            }))

        probe.addStateful(ProbeStep(
            name: "park-unpark-restores-cwds", timeout: 20,
            action: { [self] in
                guard let id = parkCwd.workspaceId else {
                    probeFail("park-unpark leg: setup left no workspace")
                }
                parkWorkspace(id)
                guard memory?.store.listWorkspaces().first(where: { $0.id == id })?.isParked == true,
                      panes(ofWorkspace: id).isEmpty else {
                    probeFail("park-unpark leg: the workspace did not park (panes still live: \(panes(ofWorkspace: id).count))")
                }
                switchToWorkspace(id)  // switching to a parked workspace reopens it
            },
            condition: {
                let restored = panes(ofWorkspace: parkCwd.workspaceId)
                return restored.count == 2 && restored.allSatisfy { kernelCwd($0) != nil }
            },
            assert: {
                defer { cleanUpParkCwd() }
                let restored = panes(ofWorkspace: parkCwd.workspaceId)
                parkCwd.restoredCwds = restored.compactMap(kernelCwd)
                parkCwd.codexOffer = restored
                    .first { kernelCwd($0) == parkCwd.codexDir }?.pendingResumeCommand
                parkCwd.otherOffers = restored
                    .filter { kernelCwd($0) != parkCwd.codexDir }
                    .compactMap(\.pendingResumeCommand)
                print("UIPROBE-PARK-CWD restored_cwds=\(parkCwd.restoredCwds.sorted()) codex_offer=\(parkCwd.codexOffer ?? "nil") other_offers=\(parkCwd.otherOffers)")
                guard Set(parkCwd.restoredCwds) == Set(parkCwd.dirs) else {
                    throw ProbeFailure("unpark restored shells in \(parkCwd.restoredCwds.sorted()), not the parked dirs \(parkCwd.dirs.sorted())")
                }
                guard parkCwd.codexOffer == "codex resume \(parkCwd.codexId)" else {
                    throw ProbeFailure("the codex tab offered \(parkCwd.codexOffer ?? "nothing"), not codex resume \(parkCwd.codexId)")
                }
                // Non-vacuous the other way: the plain-shell tab offers nothing.
                guard parkCwd.otherOffers.isEmpty else {
                    throw ProbeFailure("a plain-shell tab came back with an offer: \(parkCwd.otherOffers)")
                }
            },
            onFailure: {
                print("UIPROBE-PARK-CWD restored_cwds=\(panes(ofWorkspace: parkCwd.workspaceId).map { kernelCwd($0) ?? "nil" }) want=\(parkCwd.dirs) codex_offer=\(String(describing: parkCwd.codexOffer))")
                cleanUpParkCwd()
            }))

        // ---------------------------------------------------------------
        // Founder bug 2026-10-24: "if you try to make the window slimmer but
        // have lots of workspaces it won't allow it". The chip row held its
        // full width and so set the window's minimum. Now it compacts
        // (WorkspaceBarCompaction, L1-tested; this leg proves the real bar
        // and window follow it). Narrow a real window with eight workspaces
        // open: it must actually get that narrow, the visible row must fit
        // in front of the gear, something must have compacted, and the
        // active chip must still be on the bar. Widened again, every chip
        // must be back to its full name.
        // ---------------------------------------------------------------
        final class CompactionProbe {
            var created: [String] = []
            var savedFrame: NSRect?
            var report = ""
        }
        let compaction = CompactionProbe()
        probe.add(ProbeStep(
            name: "narrow-window-compacts-workspace-bar", timeout: 8,
            action: { [self] in
                guard config.workspaceBar else { return }
                let before = activeWorkspaceId
                for n in 1...7 {
                    guard let id = createWorkspace(named: "Compact\(n)") else {
                        probeFail("compaction leg: could not create a workspace")
                    }
                    compaction.created.append(id)
                }
                if activeWorkspaceId != before { switchToWorkspace(before) }
            },
            assert: { [self] in
                defer {
                    for id in compaction.created { forgetWorkspace(id) }
                    if let frame = compaction.savedFrame { keyHost()?.window?.setFrame(frame, display: false) }
                }
                guard config.workspaceBar else {
                    probe.skipLine(step: "narrow-window-compacts-workspace-bar", reason: "workspace_bar=false")
                    return
                }
                guard let host = keyHost(), let window = host.window, let bar = host.workspaceBar else {
                    throw ProbeFailure("no key window with a workspace bar")
                }
                compaction.savedFrame = window.frame

                func settle(width: CGFloat) {
                    var frame = window.frame
                    frame.size.width = width
                    window.setFrame(frame, display: true)
                    window.layoutIfNeeded()
                    window.contentView?.layoutSubtreeIfNeeded()
                }

                let narrow: CGFloat = 380
                settle(width: narrow)
                let barWidth = bar.bounds.width
                let rowMaxX = bar.probeRowMaxX()
                // The defect itself: the window refused to get narrower.
                guard window.frame.width <= narrow + 1 else {
                    throw ProbeFailure("the window stayed \(window.frame.width) wide when set to \(narrow): the workspace bar is holding it open")
                }
                guard let plan = bar.probeCompactionPlan() else {
                    throw ProbeFailure("the bar made no compaction plan")
                }
                let compacted = plan.modes.values.filter { $0 != .full }.count
                let activeChip = bar.probeChipView(activeWorkspaceId)
                compaction.report = "narrow window_w=\(window.frame.width) bar_w=\(barWidth) row_max_x=\(rowMaxX) title=\(plan.showTitle) compacted=\(compacted) active_cap=\(plan.activeMaxWidth.map { String($0) } ?? "none") overflow=\(plan.overflow.count)"
                print("UIPROBE-BAR-COMPACT \(compaction.report)")
                guard rowMaxX <= barWidth - 44 + 1 else {
                    throw ProbeFailure("the chip row runs to \(rowMaxX), under the gear (bar \(barWidth) wide)")
                }
                // Non-vacuous: eight workspaces cannot fit at full width here.
                guard compacted > 0 || !plan.overflow.isEmpty else {
                    throw ProbeFailure("nothing compacted at \(narrow) wide, so this leg proved nothing")
                }
                guard let activeChip, !activeChip.isHidden,
                      !plan.overflow.contains(activeWorkspaceId) else {
                    throw ProbeFailure("the active workspace's chip left the bar")
                }

                settle(width: 2400)
                guard let wide = bar.probeCompactionPlan() else {
                    throw ProbeFailure("no plan after widening")
                }
                print("UIPROBE-BAR-COMPACT wide window_w=\(window.frame.width) title=\(wide.showTitle) compacted=\(wide.modes.values.filter { $0 != .full }.count) overflow=\(wide.overflow.count)")
                guard wide.showTitle, wide.overflow.isEmpty, wide.activeMaxWidth == nil,
                      wide.modes.values.allSatisfy({ $0 == .full }) else {
                    throw ProbeFailure("widening did not bring every chip back to full: \(wide)")
                }
            },
            onFailure: { [self] in
                for id in compaction.created { forgetWorkspace(id) }
                if let frame = compaction.savedFrame { keyHost()?.window?.setFrame(frame, display: false) }
                print("UIPROBE-BAR-COMPACT \(compaction.report)")
            }))

        // ---------------------------------------------------------------
        // Random workspace colors (founder polish 2026-09-01): every NEW
        // workspace draws a preset no existing workspace is using — repeats
        // are legal only once all six presets are taken. Exercises the REAL
        // createWorkspace draw (the pure candidate math is L1-tested in
        // WorkspaceColorPickTests); world restored via the FR-50/57 forget
        // path afterwards.
        // ---------------------------------------------------------------
        probe.add(ProbeStep(
            name: "workspace-random-colors",
            assert: { [self] in
                guard let store = memory?.store else {
                    throw ProbeFailure("no store (random-colors leg)")
                }
                let presets = Set(Self.workspaceColorPresets.map(\.hex))
                var created: [String] = []
                var drawn: [String] = []
                defer { for id in created { forgetWorkspace(id) } }
                for i in 1...3 {
                    let usedBefore = store.listWorkspaces().map(\.color)
                    let unused = presets.subtracting(usedBefore)
                    guard let id = createWorkspace(named: "ColorProbe-\(i)") else {
                        throw ProbeFailure("createWorkspace failed (random-colors leg)")
                    }
                    created.append(id)
                    guard let color = store.listWorkspaces()
                        .first(where: { $0.id == id })?.color else {
                        throw ProbeFailure("created workspace has no color row")
                    }
                    drawn.append(color)
                    guard presets.contains(color) else {
                        throw ProbeFailure("workspace color \(color) is not one of the 6 presets")
                    }
                    if !unused.isEmpty, !unused.contains(color) {
                        throw ProbeFailure("workspace color \(color) repeats a used preset while \(unused.count) presets were still free (used=\(usedBefore))")
                    }
                }
                print("UIPROBE-WSCOLORS drawn=\(drawn) all_presets=true no_repeat_while_free=true")
            }))

        // ---------------------------------------------------------------
        // Fullscreen. Quiet mode asserts the chrome across a frame
        // transition instead of driving a real Spaces animation (§2.5);
        // MEMTERM_PROBE_VISIBLE=1 keeps the real round-trip.
        // ---------------------------------------------------------------
        if ProbeSupport.visible {
            var fsEntered = false
            var fsEnterObserver: NSObjectProtocol?
            probe.add(ProbeStep(
                name: "fullscreen-enter", timeout: 10,
                action: { [self] in
                    guard let window = keyHost()?.window else { return }
                    // Track the END of the enter transition: the exit leg
                    // must not toggle mid-transition (AppKit drops it —
                    // visible-run flake on the founder's 7680-wide display).
                    fsEntered = false
                    fsEnterObserver = NotificationCenter.default.addObserver(
                        forName: NSWindow.didEnterFullScreenNotification, object: window,
                        queue: .main) { _ in fsEntered = true }
                    window.toggleFullScreen(nil)
                },
                condition: { [self] in
                    keyHost()?.window?.styleMask.contains(.fullScreen) == true
                },
                assert: { [self] in
                    let height = keyHost()?.window?.frame.height ?? 0
                    print("UIPROBE-FS entered=true frame_h=\(Int(height))")
                },
                onFailure: { print("UIPROBE-FS entered=false") }))
            probe.add(ProbeStep(
                name: "fullscreen-exit", timeout: 15,
                action: { [self] in
                    // Leave only once the enter transition has COMPLETED
                    // (didEnterFullScreen), plus a beat; poll for it rather
                    // than toggling on a clock.
                    func leaveWhenEntered(attempt: Int = 0) {
                        if fsEntered || attempt >= 40 {
                            if let observer = fsEnterObserver {
                                NotificationCenter.default.removeObserver(observer)
                                fsEnterObserver = nil
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                self.keyHost()?.window?.toggleFullScreen(nil)
                            }
                        } else {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                leaveWhenEntered(attempt: attempt + 1)
                            }
                        }
                    }
                    leaveWhenEntered()
                },
                condition: { [self] in
                    keyHost()?.window?.styleMask.contains(.fullScreen) == false
                },
                assert: { [self] in
                    guard let host = keyHost(), let window = host.window else {
                        throw ProbeFailure("no window (fullscreen exit)")
                    }
                    window.contentView?.layoutSubtreeIfNeeded()
                    let barFrame = host.workspaceBarFrameInWindow() ?? .zero
                    let stripFrame = host.tabStripFrameInWindow() ?? .zero
                    let barOK = !config.workspaceBar
                        || (host.workspaceBar?.window === window
                            && barFrame.minY >= stripFrame.maxY - 1)
                    print("UIPROBE-FS exited=true bar_restored=\(barOK)")
                    guard barOK else {
                        throw ProbeFailure("fullscreen round-trip wedged the chrome")
                    }
                },
                onFailure: { print("UIPROBE-FS exited=false bar_restored=false") }))
        } else {
            probe.add(ProbeStep(
                name: "fullscreen-frame-transition-quiet",
                assert: { [self] in
                    guard let host = keyHost(), let window = host.window else {
                        throw ProbeFailure("no window (fullscreen leg)")
                    }
                    let saved = window.frame
                    let big = NSRect(x: saved.origin.x, y: saved.origin.y - 300,
                                     width: 1680, height: 1000)
                    window.setFrame(big, display: true)
                    window.contentView?.layoutSubtreeIfNeeded()
                    func chromeIntact() -> Bool {
                        let barFrame = host.workspaceBarFrameInWindow() ?? .zero
                        let stripFrame = host.tabStripFrameInWindow() ?? .zero
                        guard stripFrame.width >= window.frame.width - 1 else { return false }
                        return !config.workspaceBar
                            || (barFrame.minY >= stripFrame.maxY - 1 && barFrame.height >= 20)
                    }
                    let bigOK = chromeIntact()
                    window.setFrame(saved, display: true)
                    window.contentView?.layoutSubtreeIfNeeded()
                    let restoredOK = chromeIntact() && window.frame == saved
                    print("UIPROBE-FS quiet_transition big_ok=\(bigOK) restored_ok=\(restoredOK)")
                    guard bigOK, restoredOK else {
                        throw ProbeFailure("frame transition wedged the chrome (quiet fullscreen stand-in)")
                    }
                }))
        }

        addChromeCoherenceSteps(probe)
        addCouncilStage2Steps(probe)
        addWorkspaceSheetSteps(probe)
        addClosePaneSteps(probe, mode: mode)
        addPtyReleaseSteps(probe)
        addScrollUXSteps(probe)
        addSerialSteps(probe)
        addWorkspaceCloseSteps(probe, probeWorkspaceId: { probeWorkspaceId })
        addTabGestureSteps(probe)
        addClaudeBrowserSteps(probe)
        addAgentStatusSteps(probe)
        // Task 12: real local relay + a headless Swift device client end to
        // end. Fresh-mode only — it dials a loopback relay of its own and
        // tears remote back off when it's done, which a restored/observe
        // world's shared manifest has no business repeating. Further
        // gated on MEMTERM_PROBE_REMOTE=1 inside addRemoteSteps itself so
        // the leg's own real weight (a spawned relay, a live pairing, an
        // echo round trip) runs once per verify.sh pass, not once per
        // fresh-mode config variant.
        if mode == "fresh" { addRemoteSteps(probe) }
        // Hidden-window GPU surfaces (founder 2026-09-21). Fresh-mode only:
        // it builds three workspaces of its own, measures the process
        // footprint around a real hide, and forgets them again — a restored
        // world's shared manifest has no business repeating that, and a
        // footprint measurement wants the quietest world available.
        if mode == "fresh" { addHiddenWindowMemorySteps(probe) }
        // Workspace sidebar (spec 2026-10-02 §3/§7).
        addWorkspaceSidebarSteps(probe)
        // Quake-style drop-down legs: before the archive legs (which wipe
        // the probe state dir last by design).
        addDropdownSteps(probe)
        // LAST gesture legs by design: forget-everything-empties-archive
        // wipes the probe state dir's memory (isolated by MEMTERM_STATE_DIR;
        // both refuse-real-state-dir belts hold), so nothing may run after it
        // that depends on captured state.
        addArchiveSteps(probe)
        addDropdownAfterCloseAllSteps(probe)

        // Composited pixel pass (visible runs only): the window-server truth
        // cacheDisplay cannot see (§2.3's documented caveat).
        if ProbeSupport.visible {
            probe.add(ProbeStep(
                name: "composited-pixel-pass",
                assert: { [self] in
                    guard let window = keyHost()?.window else {
                        throw ProbeFailure("no window for composited pass")
                    }
                    guard let cg = probeWindowImage(window) else {
                        probe.skipLine(step: "composited-pixel-pass",
                                       reason: "no screen-capture permission for CGWindowListCreateImage")
                        return
                    }
                    let bmp = NSBitmapImageRep(cgImage: cg)
                    try assertRendered(bmp, region: CGRect(origin: .zero, size: bmp.size),
                                       what: "composited window")
                    if config.workspaceBar {
                        // The chrome band (top of the window) must contain
                        // visibly contrasting pixels ON SCREEN — chips over
                        // translucency included (bug 2's composited half).
                        let band = CGRect(x: 8, y: bmp.size.height - 30,
                                          width: bmp.size.width - 16, height: 28)
                        try assertChipVisible(chipFrame: band, in: bmp,
                                              what: "composited chrome band")
                    }
                    print("UIPROBE-COMPOSITED rendered_ok=true")
                }))
        }
    }

    // MARK: - Close-pane (BUG 3 regression when mode == restored)

    // -----------------------------------------------------------------
    // Council #2 + #3 (2026-09-02 polish sprint): chrome-vs-theme coherence
    // and the terminal-content inset, both gated on presented reality.
    // -----------------------------------------------------------------
    private func addChromeCoherenceSteps(_ probe: ProbeRunner) {
        // Chrome follows the theme: the window appearance is keyed from the
        // theme ground (ChromeContrast.prefersLightChrome — L2-tested), the
        // RENDERED strip ground lives in the same light/dark world as the
        // theme background, and the selected tab's label text is legible on
        // it. verify.sh runs this across the config matrix (light / dark /
        // founder-like), which is what makes "two apps stacked" a red gate.
        probe.add(ProbeStep(
            name: "chrome-theme-coherence",
            assert: { [self] in
                guard let host = keyHost(), let window = host.window,
                      let strip = host.tabStrip else {
                    throw ProbeFailure("no host/strip (chrome-coherence leg)")
                }
                let themeBg = config.themeBackgroundColor ?? .black
                let expectLight = ChromeContrast.prefersLightChrome(
                    themeBackground: config.themeBackground)
                let appearance = window.effectiveAppearance
                    .bestMatch(from: [.aqua, .darkAqua])
                guard (appearance == .aqua) == expectLight else {
                    throw ProbeFailure("window appearance \(String(describing: appearance)) disagrees with theme ground (light=\(expectLight))")
                }
                strip.layoutSubtreeIfNeeded()
                guard let bmp = probeBitmap(strip) else {
                    throw ProbeFailure("tab strip produced no bitmap")
                }
                // Rendered ground: an empty strip region (clear of tabs, the
                // + button, and the gear that docks at the far right when the
                // workspace bar is hidden).
                let ground = NSRect(x: strip.bounds.maxX - 90, y: 6,
                                    width: 50, height: strip.bounds.height - 10)
                guard let groundColor = probeDominantColor(bmp, region: ground) else {
                    throw ProbeFailure("no strip ground samples")
                }
                let groundLum = probeLuminance(groundColor)
                let themeLum = probeLuminance(themeBg)
                let sameWorld = (groundLum > 0.5) == (themeLum > 0.5)
                // Label text half: the selected tab's label region renders
                // visibly against that ground.
                guard let selectedId = host.selectedTab?.tabId,
                      let labelFrame = strip.probeLabelFrame(of: selectedId) else {
                    throw ProbeFailure("no selected tab label frame")
                }
                try assertChipVisible(chipFrame: labelFrame, in: bmp,
                                      what: "selected tab label")
                print("UIPROBE-CHROME theme_lum=\(String(format: "%.2f", themeLum)) ground_lum=\(String(format: "%.2f", groundLum)) appearance=\(expectLight ? "aqua" : "darkAqua") same_world=\(sameWorld)")
                guard sameWorld else {
                    throw ProbeFailure("chrome ground (lum \(groundLum)) and theme ground (lum \(themeLum)) live in different worlds — the 'two apps stacked' bug")
                }
                if let shot = probeScreenshot(strip, name: "chrome-theme-\(expectLight ? "light" : "dark")") {
                    print("UIPROBE-CHROME screenshot=\(shot)")
                }
                probeCompositedShot(window,
                                    name: "council2-chrome-\(expectLight ? "light" : "dark")")
            }))

        // Council #3: the tab's pane tree sits inset from the window edges —
        // live and ghost content get breathing room; splits divide the inset
        // region so dividers stay correct. Stateful: the restored world must
        // present the same margins (its tree is built by buildNode).
        probe.addStateful(ProbeStep(
            name: "content-inset",
            assert: { [self] in
                guard let host = keyHost(), let tab = host.selectedTab,
                      let root = tab.paneRoot.subviews.first else {
                    throw ProbeFailure("no pane tree (content-inset leg)")
                }
                host.window?.contentView?.layoutSubtreeIfNeeded()
                let expected = tab.paneRoot.bounds.insetBy(
                    dx: SplitLayout.contentInset, dy: SplitLayout.contentInset)
                let f = root.frame
                let offBy = max(abs(f.minX - expected.minX), abs(f.minY - expected.minY),
                                abs(f.maxX - expected.maxX), abs(f.maxY - expected.maxY))
                print("UIPROBE-INSET root=\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width))x\(Int(f.height)) container=\(Int(tab.paneRoot.bounds.width))x\(Int(tab.paneRoot.bounds.height)) off_by=\(String(format: "%.1f", offBy))")
                guard offBy <= 1.5 else {
                    throw ProbeFailure("pane tree not inset \(Int(SplitLayout.contentInset))pt from the container (off by \(offBy))")
                }
                probeCompositedShot(host.window, name: "council3-content-inset")
            }))

        // Founder bug 2026-09-09 ("this weird bar or border around the whole
        // text area"): under window_opacity < 1 the pane painted the theme
        // ground AGAIN over the window's, so the council-#3 margin (one
        // layer) read lighter than the pane body (two). Two truths:
        //   * model (every run): exactly ONE layer carries the alpha — the
        //     window ground at window_opacity, the pane ground at 0.
        //   * composited pixels (visible runs, screen-capture permitted):
        //     a margin sample and an adjacent blank pane-interior sample
        //     match on screen. (cacheDisplay bitmaps omit layer grounds —
        //     calibrated: they read 0/0/0 a0 with AND without the bug.)
        // Opaque configs skip (the seam only exists under translucency).
        probe.add(ProbeStep(
            name: "translucent-ground-seam",
            assert: { [self] in
                guard !config.isWindowOpaque else {
                    probe.skipLine(step: "translucent-ground-seam",
                                   reason: "window_opacity=1")
                    return
                }
                guard let host = keyHost(), let window = host.window,
                      let tab = host.selectedTab, let pane = tab.allPanes().first else {
                    throw ProbeFailure("no pane (seam leg)")
                }
                window.contentView?.layoutSubtreeIfNeeded()
                // The engine paints its ground from nativeBackgroundColor (its
                // layer color is a stale init-time copy — calibrated: it read
                // 0 with AND without the bug), so gate on the property itself.
                let paneAlpha = pane.nativeBackgroundColor.alphaComponent
                let windowAlpha = window.backgroundColor.alphaComponent
                // Founder 2026-09-09 ("why does the black background stand
                // out so much"): explicit cell backgrounds follow the window
                // opacity (iTerm2-style) — the fork's translucentCellBackgrounds
                // must be on, and a red-background cell must map to the
                // window's alpha, not a solid block.
                // (The per-cell alpha itself is pinned by the fork's own
                // BackgroundOpacityTests; the mapping is internal to SwiftTerm.)
                let cellsFollow = pane.translucentCellBackgrounds
                let modelOk = paneAlpha <= 0.01
                    && abs(windowAlpha - config.effectiveOpacity) <= 0.01
                    && cellsFollow
                print("UIPROBE-SEAM-MODEL opacity=\(config.windowOpacity) pane_alpha=\(String(format: "%.2f", paneAlpha)) window_alpha=\(String(format: "%.2f", windowAlpha)) cells_follow_opacity=\(cellsFollow) ok=\(modelOk)")
                guard modelOk else {
                    throw ProbeFailure("translucent ground model broken: pane alpha \(String(format: "%.2f", paneAlpha)), window alpha \(String(format: "%.2f", windowAlpha)), explicit cell backgrounds follow opacity: \(cellsFollow)")
                }
                guard ProbeSupport.visible else { return }
                guard let bmp = probeCompositedBitmap(window, name: "translucent-seam") else {
                    print("UIPROBE-SEAM-PIXELS skipped=no-composited-capture")
                    return
                }
                let root = tab.paneRoot
                let paneInRoot = pane.convert(pane.bounds, to: root)
                // Adjacent samples near the container's bottom-left (the
                // prompt lives top-left; blur makes the desktop behind two
                // neighbouring bands near-identical): the left margin band,
                // and the pane interior just inside it.
                let yBand = root.bounds.minY + 24
                let margin = root.convert(CGRect(x: 1, y: yBand,
                                                 width: SplitLayout.contentInset - 2,
                                                 height: 14), to: nil)
                let interior = root.convert(CGRect(x: paneInRoot.minX + 3, y: yBand,
                                                   width: 24, height: 14), to: nil)
                func mean(_ region: CGRect) -> (r: CGFloat, g: CGFloat, b: CGFloat, n: Int) {
                    let sx = CGFloat(bmp.pixelsWide) / max(window.frame.width, 1)
                    let sy = CGFloat(bmp.pixelsHigh) / max(window.frame.height, 1)
                    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
                    var n = 0
                    for i in 0..<8 {
                        for j in 0..<4 {
                            let vx = region.minX + region.width * (CGFloat(i) + 0.5) / 8
                            let vy = region.minY + region.height * (CGFloat(j) + 0.5) / 4
                            let px = Int(vx * sx), py = Int((window.frame.height - vy) * sy)
                            guard px >= 0, py >= 0, px < bmp.pixelsWide, py < bmp.pixelsHigh,
                                  let c = bmp.colorAt(x: px, y: py)?.usingColorSpace(.sRGB)
                            else { continue }
                            r += c.redComponent; g += c.greenComponent; b += c.blueComponent
                            n += 1
                        }
                    }
                    let d = CGFloat(max(n, 1))
                    return (r / d, g / d, b / d, n)
                }
                let m = mean(margin), q = mean(interior)
                guard m.n > 0, q.n > 0 else {
                    throw ProbeFailure("seam samples outside the composited image")
                }
                let delta = max(abs(m.r - q.r), abs(m.g - q.g), abs(m.b - q.b))
                let match = delta <= 0.06
                print("UIPROBE-SEAM-PIXELS opacity=\(config.windowOpacity) margin=\(String(format: "%.2f/%.2f/%.2f", m.r, m.g, m.b)) interior=\(String(format: "%.2f/%.2f/%.2f", q.r, q.g, q.b)) delta=\(String(format: "%.3f", delta)) match=\(match)")
                guard match else {
                    probeCompositedShot(window, name: "translucent-seam-fail")
                    throw ProbeFailure("translucent ground seam on screen: margin vs pane interior differ by \(String(format: "%.3f", delta))")
                }
            }))

        // Founder bug 2026-09-09 (ghost "Theexitcodecamefromthelastls"): a
        // renderer that skips space runs with cursor-forward leaves
        // never-written cells; the LIVE capture surface must serialize them
        // as spaces, never NUL. Display-only feed into the pane — nothing
        // reaches the pty.
        // ---------------------------------------------------------------
        // Founder memory spike 2026-09-21: the 5 s scrollback flush must
        // rebuild text ONLY for panes that received bytes since the last
        // capture — idle panes, hidden workspaces included, cost nothing.
        // (The old code rebuilt and hashed every pane on every tick.)
        // ---------------------------------------------------------------
        final class DirtyGateProbe {
            var settleCalls = 0
            var built = -1
            var totalPanes = 0
            var cleanAfter = false
            weak var pane: PaneView?
        }
        let dirtyGate = DirtyGateProbe()
        probe.add(ProbeStep(
            name: "scrollback-dirty-gate", timeout: 10,
            action: { [self] in
                guard let engine = memory, let pane = controllers.first?.allPanes().first else {
                    probeFail("dirty-gate leg: no memory engine or pane")
                }
                dirtyGate.pane = pane
                // Settle: flush until an idle world rebuilds nothing, and step
                // past any upcoming safety pass so the measured tick is plain.
                // Under the old code this loop could never settle (bounded).
                var calls = 0
                repeat {
                    engine.saveScrollback(force: false)
                    calls += 1
                } while (engine.probeScrollbackBuilt != 0 || engine.probeTicksUntilSafetyPass < 3)
                        && calls < 24
                dirtyGate.settleCalls = calls
                guard engine.probeScrollbackBuilt == 0 else {
                    probeFail("dirty-gate leg: flush never settled (built=\(engine.probeScrollbackBuilt) after \(calls) calls)")
                }
                pane.send(txt: "echo dirty-gate-probe\r")
            },
            condition: { dirtyGate.pane?.scrollbackDirty == true },
            assert: { [self] in
                guard let engine = memory else { throw ProbeFailure("dirty-gate leg: no memory engine") }
                dirtyGate.totalPanes = controllers.reduce(0) { $0 + $1.allPanes().count }
                engine.saveScrollback(force: false)
                dirtyGate.built = engine.probeScrollbackBuilt
                dirtyGate.cleanAfter = dirtyGate.pane?.scrollbackDirty == false
                guard dirtyGate.built == 1, dirtyGate.cleanAfter else {
                    throw ProbeFailure("scrollback dirty gate: one pane's output rebuilt \(dirtyGate.built) of \(dirtyGate.totalPanes) panes (clean_after=\(dirtyGate.cleanAfter))")
                }
                print("UIPROBE-SCROLLBACK-GATE settle_calls=\(dirtyGate.settleCalls) rebuilt=1 of=\(dirtyGate.totalPanes) clean_after=true")
            },
            onFailure: {
                print("UIPROBE-SCROLLBACK-GATE settle_calls=\(dirtyGate.settleCalls) rebuilt=\(dirtyGate.built) of=\(dirtyGate.totalPanes) clean_after=\(dirtyGate.cleanAfter)")
            }))

        probe.add(ProbeStep(
            name: "capture-skipped-cells",
            assert: { [self] in
                guard let host = keyHost(), let tab = host.selectedTab,
                      let pane = tab.allPanes().first else {
                    throw ProbeFailure("no pane (capture-cells leg)")
                }
                pane.feed(text: "\r\nprobe-gap\u{1b}[3Ccells\u{1b}[2Cend\r\n")
                let text = pane.scrollbackText(maxLines: 200)
                let hasNul = text.contains("\0")
                let hasGap = text.contains("probe-gap   cells  end")
                print("UIPROBE-CAPTURE-CELLS gap_ok=\(hasGap) nul=\(hasNul)")
                guard hasGap, !hasNul else {
                    throw ProbeFailure("capture lost skipped cells: gap_ok=\(hasGap) nul=\(hasNul)")
                }
            }))

        // Founder ask 2026-10-29: right-click a path or URL to copy it, on a
        // line shaped like the founder's "File: /private/tmp/…/x.zone". The
        // detector is L1-tested (TerminalLinkDetectTests); this leg proves the
        // real grid read, the point-to-cell math against SwiftTerm's real
        // layout, and the real menu. The path is made longer than the pane is
        // wide so the click lands on its WRAPPED second row. Copies go to a
        // private pasteboard, never the user's clipboard.
        probe.add(ProbeStep(
            name: "right-click-copies-path-and-url",
            assert: { [self] in
                guard let host = keyHost(), let window = host.window,
                      let pane = host.selectedTab?.currentPane() else {
                    throw ProbeFailure("no pane (link leg)")
                }
                let terminal = pane.getTerminal()
                // A real file, so Reveal in Finder is offered.
                var dir = MemoryEngine.baseDir.appendingPathComponent("linkprobe").path
                while dir.count < terminal.cols + 10 {
                    dir += "/" + String(repeating: "d", count: 60)
                }
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                let path = dir + "/synthetos.com.zone"
                FileManager.default.createFile(atPath: path, contents: Data())
                let url = "https://example.com/probe?x=1"

                let pasteboard = NSPasteboard(name: NSPasteboard.Name("memterm.probe.links.\(getpid())"))
                let savedPasteboard = TerminalWindowController.linkPasteboard
                TerminalWindowController.linkPasteboard = pasteboard
                defer {
                    TerminalWindowController.linkPasteboard = savedPasteboard
                    pasteboard.releaseGlobally()
                }

                pane.feed(text: "\r\nFile: \(path)\r\nsee \(url) ok\r\n")

                // Find where the lines landed on screen.
                func rowText(_ row: Int) -> String {
                    terminal.getLine(row: row)?.translateToString(trimRight: true) ?? ""
                }
                guard let fileRow = (0..<terminal.rows).last(where: { rowText($0).hasPrefix("File: /") }),
                      let urlRow = (0..<terminal.rows).last(where: { rowText($0).hasPrefix("see https://") })
                else {
                    throw ProbeFailure("fed lines not found on screen")
                }
                guard terminal.getLine(row: fileRow + 1)?.isWrapped == true else {
                    throw ProbeFailure("the path did not wrap (cols=\(terminal.cols) len=\(path.count)), so the wrapped-row case went untested")
                }

                // Right-click at a cell's center through the real menu path.
                // The click points below come from cellSize() too, so first
                // pin cellSize() to SwiftTerm's own grid: its rows/cols are
                // frame / cell size, floored (the width minus a scroller).
                let cell = pane.cellSize()
                let fitRows = Int(pane.frame.height / cell.height)
                let colsFit = CGFloat(terminal.cols) * cell.width <= pane.frame.width
                    && CGFloat(terminal.cols + 3) * cell.width > pane.frame.width
                guard fitRows == terminal.rows, colsFit else {
                    throw ProbeFailure("cellSize() \(cell) disagrees with SwiftTerm's grid: frame=\(pane.frame.size) gives rows=\(fitRows) vs \(terminal.rows), cols=\(terminal.cols)")
                }
                func menuAt(col: Int, row: Int) -> NSMenu? {
                    let local = NSPoint(x: (CGFloat(col) + 0.5) * cell.width,
                                        y: pane.frame.height - (CGFloat(row) + 0.5) * cell.height)
                    let windowPoint = pane.convert(local, to: nil)
                    guard let event = NSEvent.mouseEvent(
                        with: .rightMouseDown, location: windowPoint, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil,
                        eventNumber: 0, clickCount: 1, pressure: 1) else { return nil }
                    return pane.menu(for: event)
                }
                func perform(_ title: String, in menu: NSMenu?) -> String? {
                    guard let menu, let index = menu.items.firstIndex(where: { $0.title == title })
                    else { return nil }
                    pasteboard.clearContents()
                    menu.performActionForItem(at: index)
                    return pasteboard.string(forType: .string)
                }

                let onWrapped = menuAt(col: 3, row: fileRow + 1)
                let titles = onWrapped?.items.map(\.title) ?? []
                let copiedPath = perform("Copy Path", in: onWrapped)
                let reveal = titles.contains("Reveal in Finder")
                let onLabel = menuAt(col: 1, row: fileRow)?.items.map(\.title) ?? []
                let urlMenu = menuAt(col: 10, row: urlRow)
                let copiedURL = perform("Copy URL", in: urlMenu)
                let openOffered = urlMenu?.items.contains { $0.title == "Open URL" } == true
                let generalUntouched = NSPasteboard.general.string(forType: .string) != path

                print("UIPROBE-LINKS path_copied=\(copiedPath == path) reveal=\(reveal) label_has_copy=\(onLabel.contains("Copy Path")) url_copied=\(copiedURL == url) open_offered=\(openOffered) clipboard_untouched=\(generalUntouched)")
                guard copiedPath == path else {
                    throw ProbeFailure("Copy Path on the wrapped row copied \(copiedPath ?? "nothing"); menu=\(titles)")
                }
                guard reveal else { throw ProbeFailure("no Reveal in Finder for an existing file; menu=\(titles)") }
                guard !onLabel.contains("Copy Path") else {
                    throw ProbeFailure("right-clicking the \"File:\" label offered Copy Path")
                }
                guard copiedURL == url, openOffered else {
                    throw ProbeFailure("URL items wrong: copied=\(copiedURL ?? "nothing") open=\(openOffered)")
                }
                guard generalUntouched else { throw ProbeFailure("the probe wrote to the user's clipboard") }
            }))
    }

    // -----------------------------------------------------------------
    // Council stage 2 (2026-09-02): the seven detail items, gated where
    // each one's truth lives — layout math mirrored by the strip (#4),
    // menu structure + validation (#6), the find bar's counter and calm
    // affordances (#7), the theme-derived divider on rendered pixels
    // (#8), and the chips-below-pills visual hierarchy (#10).
    // -----------------------------------------------------------------
    // swiftlint:disable:next function_body_length
    private func addCouncilStage2Steps(_ probe: ProbeRunner) {

        // #4: tabs use the strip width — the strip's presented widths obey
        // TabStripLayout (200pt cap), and a long host:path title truncates
        // in the MIDDLE, keeping the leaf visible.
        probe.addStateful(ProbeStep(
            name: "tab-width-and-truncation",
            assert: { [self] in
                guard let host = keyHost(), let strip = host.tabStrip,
                      let selected = host.selectedTab else {
                    throw ProbeFailure("no strip (tab-width leg)")
                }
                strip.layoutSubtreeIfNeeded()
                let ids = strip.probeVisibleTabIds()
                guard let firstId = ids.first,
                      let frame = strip.probeItemFrame(of: firstId) else {
                    throw ProbeFailure("no strip items (tab-width leg)")
                }
                guard frame.width <= CGFloat(TabStripLayout.maxTabWidth) + 0.5 else {
                    throw ProbeFailure("tab width \(frame.width) exceeds the \(TabStripLayout.maxTabWidth)pt cap")
                }
                // With few tabs in a ~980pt window the tabs grow to the cap
                // (they use the room, up to it).
                if ids.count <= 2, strip.bounds.width >= 800 {
                    guard abs(frame.width - CGFloat(TabStripLayout.maxTabWidth)) <= 0.5 else {
                        throw ProbeFailure("tab width \(frame.width) is not the \(TabStripLayout.maxTabWidth)pt cap with room to grow")
                    }
                }
                let longTitle = "user@buildhost:/very/deep/project/tree/memterm/Sources/memterm"
                selected.customTitle = longTitle
                let lineBreak = strip.probeLabelLineBreak(of: selected.tabId)
                strip.layoutSubtreeIfNeeded()
                strip.displayIfNeeded()
                probeCompositedShot(host.window, name: "council4-tab-truncation")
                selected.customTitle = nil
                print("UIPROBE-TABWIDTH width=\(Int(frame.width)) cap=\(Int(TabStripLayout.maxTabWidth)) tabs=\(ids.count) middle_truncates=\(lineBreak == .byTruncatingMiddle)")
                guard lineBreak == .byTruncatingMiddle else {
                    throw ProbeFailure("long titles do not middle-truncate")
                }
            }))

        // #6: menu hygiene — structure (Services, Help, Actual Size, Enter
        // Full Screen, Use Selection for Find) and honest validation (⌘1–9
        // against the tab count, Close Pane/Tab dynamic title).
        probe.add(ProbeStep(
            name: "menu-hygiene",
            assert: { [self] in
                guard let main = NSApp.mainMenu else { throw ProbeFailure("no main menu") }
                func item(_ menuTitle: String, _ itemTitle: String) -> NSMenuItem? {
                    main.items.first { $0.title == menuTitle }?.submenu?.items
                        .first { $0.title == itemTitle }
                }
                guard NSApp.servicesMenu != nil,
                      item("memterm", "Services")?.submenu === NSApp.servicesMenu else {
                    throw ProbeFailure("Services submenu missing/unregistered")
                }
                guard let help = NSApp.helpMenu,
                      help.items.contains(where: { $0.title == "memterm README" }),
                      help.items.contains(where: { $0.title == "About memterm" }) else {
                    throw ProbeFailure("Help menu (About + README) missing")
                }
                guard let actual = item("View", "Actual Size"),
                      actual.keyEquivalent == "0",
                      actual.action == #selector(resetFontSize(_:)) else {
                    throw ProbeFailure("View ▸ Actual Size (⌘0) missing")
                }
                let viewItems = main.items.first { $0.title == "View" }?.submenu?.items ?? []
                let fsItems = viewItems.filter {
                    $0.action == #selector(NSWindow.toggleFullScreen(_:))
                }
                // AppKit adopts the item: it hides our ⌃⌘F declaration and
                // manages the platform-current shortcut pair itself
                // (live-verified: visible Globe-F + hidden variants). One
                // VISIBLE item is the no-duplicate-affordances contract.
                let visibleFS = fsItems.filter { !$0.isHidden }
                guard !fsItems.isEmpty, visibleFS.count == 1 else {
                    throw ProbeFailure("View ▸ Enter Full Screen: \(visibleFS.count) visible of \(fsItems.count) item(s) — want exactly one visible")
                }
                guard let find = item("Edit", "Find")?.submenu?.items
                        .first(where: { $0.title == "Use Selection for Find" }),
                      find.keyEquivalent == "e" else {
                    throw ProbeFailure("Edit ▸ Find ▸ Use Selection for Find (⌘E) missing")
                }
                // Validation half — driven through the REAL validateMenuItem.
                let tabCount = keyHost()?.tabs.count ?? 0
                func tabItem(_ tag: Int) -> NSMenuItem {
                    let it = NSMenuItem(title: "Tab \(tag)",
                                        action: #selector(selectTab(_:)), keyEquivalent: "")
                    it.tag = tag
                    return it
                }
                let inRange = tabCount < 1 || validateMenuItem(tabItem(1))
                // The first ⌘n beyond the tab count must validate OFF
                // (only meaningful while a Tab-n item exists for it, n ≤ 8).
                let outValid = tabCount + 1 <= 8
                    ? validateMenuItem(tabItem(tabCount + 1)) : false
                let lastTab = validateMenuItem(tabItem(9))
                let closeItem = NSMenuItem(title: "Close Tab",
                                           action: #selector(closePane(_:)), keyEquivalent: "")
                _ = validateMenuItem(closeItem)
                let expectedClose = (keyController()?.allPanes().count ?? 1) > 1
                    ? "Close Pane" : "Close Tab"
                print("UIPROBE-MENU tabs=\(tabCount) in_range=\(inRange) beyond_count_valid=\(outValid) last_tab=\(lastTab) close_title=\(closeItem.title) expected=\(expectedClose)")
                guard inRange, !outValid, lastTab == (tabCount > 1),
                      closeItem.title == expectedClose else {
                    throw ProbeFailure("menu validation dishonest (tabs=\(tabCount) in=\(inRange) beyond=\(outValid) last=\(lastTab) close=\(closeItem.title))")
                }
            }))

        // #7: the find bar counts honestly ("N of M"), closes calmly
        // (borderless ✕), and the regex toggle says what it is (".*").
        var findPane: PaneView?
        probe.addStateful(ProbeStep(
            name: "find-bar-count", timeout: 10,
            action: { [self] in
                guard let pane = keyController()?.currentPane() else {
                    probeFail("no pane (find-bar leg)")
                }
                findPane = pane
                pane.feed(text: "needle one needle two needle\r\n")
                pane.openFindBar()
                pane.findBar?.searchText = "needle"
                pane.findBarSearchChanged("needle")
            },
            condition: {
                // Re-run until the fed bytes are through the terminal parser.
                guard let pane = findPane, let bar = pane.findBar else { return false }
                if bar.probeMatchText.contains(" of ") { return true }
                pane.findBarSearchChanged("needle")
                return false
            },
            assert: { [self] in
                guard let pane = findPane, let bar = pane.findBar else {
                    throw ProbeFailure("find bar vanished")
                }
                let label = bar.probeMatchText
                let shape = label.range(of: #"^[0-9]+ of [0-9]+\+?$"#,
                                        options: .regularExpression) != nil
                print("UIPROBE-FIND label=\"\(label)\" shape_ok=\(shape) regex_glyph=\"\(bar.probeRegexTitle)\" close_borderless=\(bar.probeCloseIsBorderless)")
                guard shape else {
                    throw ProbeFailure("match counter reads \"\(label)\", not \"N of M\"")
                }
                guard bar.probeRegexTitle == ".*",
                      bar.probeRegexTooltip == "Regular Expression" else {
                    throw ProbeFailure("regex toggle glyph/tooltip wrong (\(bar.probeRegexTitle) / \(bar.probeRegexTooltip))")
                }
                guard bar.probeCloseIsBorderless else {
                    throw ProbeFailure("find-bar close is still a bezeled button")
                }
                pane.closeFindBar()
                guard keyHost()?.window?.firstResponder === pane else {
                    throw ProbeFailure("closing the find bar did not return focus to the pane")
                }
            }))

        // #8: the split divider is VISIBLE on this config's theme ground —
        // model half (the derived color clears the L2 floor) and rendered
        // half (the divider's pixels contrast against the pane ground).
        // verify.sh runs this across the matrix — the dark variant is the
        // world the founder bug lived in.
        var dividerPane: PaneView?
        probe.addStateful(ProbeStep(
            name: "divider-theme-contrast", timeout: 12,
            action: { [self] in
                guard let controller = keyController() else {
                    probeFail("no controller (divider leg)")
                }
                let before = controller.allPanes()
                controller.splitCurrentPane(vertical: true)
                dividerPane = controller.allPanes().first { pane in
                    !before.contains { $0 === pane }
                }
            },
            condition: { dividerPane?.process?.running == true },
            assert: { [self] in
                guard let controller = keyController(),
                      let split = controller.allSplitViews().first,
                      split.arrangedSubviews.count == 2 else {
                    throw ProbeFailure("no split (divider leg)")
                }
                let themeBg = config.themeBackgroundColor ?? .black
                let modelRatio = contrastRatio(split.themeDividerColor, themeBg)
                split.window?.contentView?.layoutSubtreeIfNeeded()
                guard let bmp = probeBitmap(split) else {
                    throw ProbeFailure("split produced no bitmap")
                }
                let a = split.arrangedSubviews[0].frame
                let b = split.arrangedSubviews[1].frame
                let dividerRect = CGRect(x: a.maxX, y: split.bounds.midY - 40,
                                         width: max(1, b.minX - a.maxX), height: 80)
                guard let rendered = probeDominantColor(bmp, region: dividerRect) else {
                    throw ProbeFailure("no divider samples at \(dividerRect)")
                }
                let renderedRatio = contrastRatio(rendered, themeBg)
                print("UIPROBE-DIVIDER model_ratio=\(String(format: "%.2f", modelRatio)) rendered_ratio=\(String(format: "%.2f", renderedRatio)) floor=\(ChromeContrast.minimumDividerContrast)")
                guard modelRatio >= ChromeContrast.minimumDividerContrast - 0.01 else {
                    throw ProbeFailure("divider color contrast \(modelRatio) below the L2 floor")
                }
                // Rendered floor is looser (AA + sampling), same idea as the
                // chip gate's 1.6-vs-3.0 split.
                guard renderedRatio >= 1.3 else {
                    probeScreenshot(split, name: "divider-contrast-fail")
                    throw ProbeFailure("rendered divider contrast \(renderedRatio) — invisible on this theme")
                }
                // Restore the world for the legs after us.
                if let pane = dividerPane { controller.close(pane: pane) }
                // The unwrap must hand the survivor back to frame layout
                // (the replace() translates fix this leg caught).
                guard controller.allPanes().allSatisfy({
                    $0.superview is NSSplitView
                        || $0.translatesAutoresizingMaskIntoConstraints
                }) else {
                    throw ProbeFailure("unwrapped pane left constraint-driven — the 378x0 collapse class")
                }
            }))

        // Founder 2026-09-19: "renaming the workspace when it's editable,
        // clicking on it goes to non-editable". Evidence leg: start a rename,
        // then (a) force a chip-row refresh, (b) click INTO the field — the
        // editor must survive both; Esc then cancels.
        probe.add(ProbeStep(
            name: "chip-rename-survives-refresh-and-click",
            assert: { [self] in
                guard config.workspaceBar else {
                    probe.skipLine(step: "chip-rename-survives-refresh-and-click", reason: "workspace_bar=false")
                    return
                }
                guard let host = keyHost(), let bar = host.workspaceBar, let window = host.window,
                      let chip = bar.probeChipView(activeWorkspaceId) else {
                    throw ProbeFailure("no active chip (rename-survives leg)")
                }
                chip.beginRename()
                let started = chip.probeIsEditing
                refreshWorkspaceChips()
                let afterRefresh = chip.probeIsEditing && chip.window === window
                // A click INTO the field must route to the field editor (a
                // synthesized mouseDown would enter NSTextView's tracking
                // loop and hang a probe, so assert the routing that a real
                // click takes: hitTest at the field's center).
                var afterClick = false
                if afterRefresh, let field = chip.probeEditorField, let content = window.contentView {
                    let center = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: content)
                    let hit = content.hitTest(center)
                    afterClick = hit != nil && (hit === field || hit?.isDescendant(of: field) == true
                                                || (hit as? NSTextView)?.delegate === field)
                        && chip.probeIsEditing
                }
                print("UIPROBE-RENAME-SURVIVES started=\(started) after_refresh=\(afterRefresh) after_click=\(afterClick)")
                // Leave the world clean: cancel the edit.
                if chip.probeIsEditing, let editor = window.firstResponder as? NSTextView {
                    editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
                }
                guard started, afterRefresh, afterClick else {
                    throw ProbeFailure("inline rename died: started=\(started) survives_refresh=\(afterRefresh) survives_click=\(afterClick)")
                }
            }))

        // #10: chips sit one visual level below the tab pills (smaller type,
        // smaller pill), and the gear/+ trailing cluster is aligned.
        probe.add(ProbeStep(
            name: "chip-pill-hierarchy",
            assert: { [self] in
                guard let host = keyHost(), let strip = host.tabStrip,
                      let selectedId = host.selectedTab?.tabId else {
                    throw ProbeFailure("no strip (hierarchy leg)")
                }
                guard config.workspaceBar else {
                    probe.skipLine(step: "chip-pill-hierarchy",
                                   reason: "workspace_bar=false")
                    return
                }
                guard let bar = host.workspaceBar,
                      let chip = bar.probeChipView(activeWorkspaceId),
                      let tabFont = strip.probeLabelFontSize(of: selectedId),
                      let tabFrame = strip.probeItemFrame(of: selectedId) else {
                    throw ProbeFailure("no chip/tab to compare")
                }
                let chipFont = chip.probeLabelFontSize
                let smaller = chipFont < tabFont && chip.frame.height < tabFrame.height
                var aligned = true
                var gearMid = CGFloat(-1), plusMid = CGFloat(-1)
                if let gear = host.gearFrameInWindow(),
                   let plus = strip.probePlusFrameInWindow() {
                    gearMid = gear.midX
                    plusMid = plus.midX
                    aligned = abs(gearMid - plusMid) <= 0.5
                }
                print("UIPROBE-HIERARCHY chip_font=\(chipFont) tab_font=\(tabFont) chip_h=\(chip.frame.height) tab_h=\(tabFrame.height) gear_mid=\(gearMid) plus_mid=\(plusMid) aligned=\(aligned)")
                guard smaller else {
                    throw ProbeFailure("chips do not read below the tab pills (chip \(chipFont)pt/\(chip.frame.height)pt vs tab \(tabFont)pt/\(tabFrame.height)pt)")
                }
                guard aligned else {
                    throw ProbeFailure("gear/+ cluster misaligned: gear midX \(gearMid) vs plus midX \(plusMid)")
                }
            }))

        // Founder bug (2026-09-09): "the settings in appearance sets the size
        // of the text but the tabs/workspace does not really abide by this
        // setting". Flip Appearance › Size LIVE (the Settings path,
        // applyConfigLive) and assert the RENDERED chrome follows
        // ChromeMetrics: pill + chip fonts, both row heights — and the
        // council-#10 hierarchy survives the scale. Restores the config after.
        probe.add(ProbeStep(
            name: "chrome-scales-with-size",
            assert: { [self] in
                guard let host = keyHost(), let strip = host.tabStrip,
                      let selectedId = host.selectedTab?.tabId else {
                    throw ProbeFailure("no strip (chrome-scale leg)")
                }
                let original = config
                let bigSize = original.fontSize + 7   // 13 → 20: pill 11 → 17
                var big = original
                big.fontSize = bigSize
                let expected = ChromeMetrics.derived(fromTerminalFontSize: bigSize)
                let before = strip.probeLabelFontSize(of: selectedId) ?? -1
                defer {
                    applyConfigLive(original)
                    host.window?.contentView?.layoutSubtreeIfNeeded()
                }
                applyConfigLive(big)
                host.window?.contentView?.layoutSubtreeIfNeeded()
                guard let tabFont = strip.probeLabelFontSize(of: selectedId),
                      let tabFrame = strip.probeItemFrame(of: selectedId) else {
                    throw ProbeFailure("no tab to measure after resize")
                }
                let stripH = strip.frame.height
                var chipFont = CGFloat(-1), chipH = CGFloat(-1), barH = CGFloat(-1)
                if config.workspaceBar, let bar = host.workspaceBar,
                   let chip = bar.probeChipView(activeWorkspaceId) {
                    chipFont = chip.probeLabelFontSize
                    chipH = chip.frame.height
                    barH = bar.frame.height
                }
                print("UIPROBE-CHROME-SCALE size=\(bigSize) tab_font=\(before)->\(tabFont) strip_h=\(stripH) chip_font=\(chipFont) chip_h=\(chipH) bar_h=\(barH) expected_pill=\(expected.pillFontSize) expected_strip=\(expected.tabStripHeight)")
                guard tabFont == CGFloat(expected.pillFontSize), tabFont > before else {
                    throw ProbeFailure("tab pill font \(tabFont)pt did not follow Appearance › Size (expected \(expected.pillFontSize)pt, was \(before)pt)")
                }
                guard abs(stripH - CGFloat(expected.tabStripHeight)) <= 0.5 else {
                    throw ProbeFailure("tab strip height \(stripH) did not follow size (expected \(expected.tabStripHeight))")
                }
                if config.workspaceBar {
                    guard chipFont == CGFloat(expected.chipFontSize) else {
                        throw ProbeFailure("chip font \(chipFont)pt did not follow size (expected \(expected.chipFontSize)pt)")
                    }
                    guard abs(barH - CGFloat(expected.workspaceBarHeight)) <= 0.5 else {
                        throw ProbeFailure("workspace bar height \(barH) did not follow size (expected \(expected.workspaceBarHeight))")
                    }
                    guard chipFont < tabFont, chipH < tabFrame.height else {
                        throw ProbeFailure("council #10 hierarchy broke at size \(bigSize): chip \(chipFont)pt/\(chipH) vs tab \(tabFont)pt/\(tabFrame.height)")
                    }
                }
            }))
    }

    // -----------------------------------------------------------------
    // Council #1: the workspace dialogs are window SHEETS with a live,
    // focused, select-all'd name field — Esc cancels, Enter commits —
    // and the destructive choice is styled and titled honestly.
    // -----------------------------------------------------------------
    private func addWorkspaceSheetSteps(_ probe: ProbeRunner) {
        var wsCountBefore = 0
        var activeBefore = ""
        var createdId: String?
        var deleteScratchId: String?

        // New Workspace opens as a sheet on the key window; the name field
        // is focused with its text selected THE MOMENT the sheet opens (the
        // founder's pet-peeve: runModal's dead unfocused field).
        probe.addStateful(ProbeStep(
            name: "workspace-sheet-field-focus",
            action: { [self] in
                wsCountBefore = memory?.store.listWorkspaces().count ?? 0
                activeBefore = activeWorkspaceId
                newWorkspaceAction(nil)
            },
            condition: { [self] in keyHost()?.window?.attachedSheet != nil },
            assert: { [self] in
                guard let sheet = keyHost()?.window?.attachedSheet,
                      let sheetRoot = sheet.contentView,
                      let field = probeFindField(sheetRoot) else {
                    throw ProbeFailure("New Workspace did not open as a sheet with a field")
                }
                guard probeFindButton(sheetRoot, title: "Create") != nil else {
                    throw ProbeFailure("commit button is not the verb 'Create'")
                }
                let editor = sheet.firstResponder as? NSTextView
                let focused = editor != nil && editor === field.currentEditor()
                let selectedAll = editor?.selectedRange == NSRange(
                    location: 0, length: (field.stringValue as NSString).length)
                print("UIPROBE-WSSHEET opened=true focused=\(focused) selected_all=\(selectedAll) initial=\(field.stringValue)")
                guard focused else {
                    throw ProbeFailure("name field not focused on open (firstResponder=\(String(describing: sheet.firstResponder)))")
                }
                guard selectedAll else {
                    throw ProbeFailure("name field text not select-all'd on open")
                }
            }))

        // Esc cancels: one real key event through the sheet's own dispatch.
        probe.addStateful(ProbeStep(
            name: "workspace-sheet-esc-cancels",
            action: { [self] in
                guard let sheet = keyHost()?.window?.attachedSheet else { return }
                probeSendKey(sheet, keyCode: 53, characters: "\u{1b}")
            },
            condition: { [self] in keyHost()?.window?.attachedSheet == nil },
            assert: { [self] in
                let count = memory?.store.listWorkspaces().count ?? -1
                print("UIPROBE-WSSHEET esc_cancelled=true workspaces=\(count) before=\(wsCountBefore)")
                guard count == wsCountBefore else {
                    throw ProbeFailure("Esc-cancelled sheet still changed the workspace list")
                }
            }))

        // Enter commits: reopen, type a name, press Return — the workspace
        // exists and is switched to (the New Workspace contract).
        probe.addStateful(ProbeStep(
            name: "workspace-sheet-enter-commits",
            action: { [self] in newWorkspaceAction(nil) },
            condition: { [self] in keyHost()?.window?.attachedSheet != nil },
            assert: { [self] in
                guard let sheet = keyHost()?.window?.attachedSheet,
                      let sheetRoot = sheet.contentView,
                      let field = probeFindField(sheetRoot) else {
                    throw ProbeFailure("reopened New Workspace sheet lacks its field")
                }
                field.stringValue = "Probe-Sheet-WS"
                guard probePressReturn(in: sheet, expectedTitle: "Create") else {
                    throw ProbeFailure("Enter is not mapped to the sheet's Create button")
                }
            }))
        probe.addStateful(ProbeStep(
            name: "workspace-sheet-committed",
            condition: { [self] in
                guard keyHost()?.window?.attachedSheet == nil,
                      let store = memory?.store else { return false }
                return store.listWorkspaces().contains { $0.name == "Probe-Sheet-WS" }
            },
            assert: { [self] in
                guard let store = memory?.store,
                      let created = store.listWorkspaces().first(where: { $0.name == "Probe-Sheet-WS" }) else {
                    throw ProbeFailure("Enter did not create the workspace")
                }
                createdId = created.id
                let switched = activeWorkspaceId == created.id
                print("UIPROBE-WSSHEET enter_committed=true switched=\(switched)")
                guard switched else {
                    throw ProbeFailure("New Workspace commit did not switch to the new workspace")
                }
                // World restored: back to the pre-leg workspace, fixture
                // forgotten through the FR-50/57 path.
                switchToWorkspace(activeBefore)
                if let createdId { forgetWorkspace(createdId) }
            },
            onFailure: { [self] in
                print("UIPROBE-WSSHEET enter_committed=false names=\(memory?.store.listWorkspaces().map(\.name) ?? [])")
            }))

        // Delete Workspace: a sheet whose title asks the actual question
        // (park vs forget), with destructive styling on Forget; Esc leaves
        // the workspace untouched.
        probe.addStateful(ProbeStep(
            name: "workspace-delete-sheet",
            action: { [self] in
                deleteScratchId = createWorkspace(named: "DeleteProbe")
                if let deleteScratchId { confirmDeleteWorkspace(deleteScratchId) }
            },
            condition: { [self] in keyHost()?.window?.attachedSheet != nil },
            assert: { [self] in
                guard let sheet = keyHost()?.window?.attachedSheet,
                      let sheetRoot = sheet.contentView else {
                    throw ProbeFailure("Delete Workspace did not open as a sheet")
                }
                guard let forget = probeFindButton(sheetRoot, title: "Forget"),
                      probeFindButton(sheetRoot, title: "Park") != nil,
                      probeFindButton(sheetRoot, title: "Cancel") != nil else {
                    throw ProbeFailure("delete sheet lacks Park/Forget/Cancel")
                }
                let honest = probeFindTextInViews(sheetRoot, containing: "Park or forget")
                print("UIPROBE-WSDELETE sheet=true destructive_forget=\(forget.hasDestructiveAction) honest_title=\(honest)")
                guard forget.hasDestructiveAction else {
                    throw ProbeFailure("Forget lacks destructive styling")
                }
                guard honest else {
                    throw ProbeFailure("delete sheet title does not name the park-vs-forget choice")
                }
                probeSendKey(sheet, keyCode: 53, characters: "\u{1b}")
            }))
        probe.addStateful(ProbeStep(
            name: "workspace-delete-esc-keeps",
            condition: { [self] in keyHost()?.window?.attachedSheet == nil },
            assert: { [self] in
                guard let store = memory?.store, let scratch = deleteScratchId else {
                    throw ProbeFailure("delete-sheet leg lost its fixture")
                }
                let kept = store.listWorkspaces().contains { $0.id == scratch }
                print("UIPROBE-WSDELETE esc_kept=\(kept)")
                guard kept else {
                    throw ProbeFailure("Esc on the delete sheet still removed the workspace")
                }
                forgetWorkspace(scratch)  // world restored
            }))
    }

    private func addClosePaneSteps(_ probe: ProbeRunner, mode: String) {
        var closeProbePane: PaneView?
        var closeProbeController: TerminalWindowController?
        var closeProbePaneCountBefore = 0
        probe.addStateful(ProbeStep(
            name: "close-pane-split",
            assert: { [self] in
                // In a restored run, target the RESTORED multi-pane tab —
                // the exact world the founder's close-pane blanking hit.
                let target: TerminalWindowController?
                if mode == "restored" {
                    target = controllers.first { $0.allPanes().count > 1 }
                        ?? keyController()
                    if let target, let host = target.host {
                        host.focusWindow()
                        host.select(target)
                    }
                } else {
                    target = keyController()
                }
                guard let controller = target else {
                    throw ProbeFailure("no controller (close-pane leg)")
                }
                closeProbeController = controller
                let before = controller.allPanes()
                closeProbePaneCountBefore = before.count
                print("UIPROBE-CLOSEPANE-TREE before-split:\n\(controller.probeTreeDump())")
                controller.splitCurrentPane(vertical: false)
                let after = controller.allPanes()
                closeProbePane = after.first { pane in !before.contains { $0 === pane } }
                guard after.count == before.count + 1, closeProbePane != nil else {
                    throw ProbeFailure("split for close-pane leg (before=\(before.count) after=\(after.count))")
                }
            }))
        probe.addStateful(ProbeStep(
            name: "close-pane", timeout: 8,
            // The new pane's shell needs a beat to spawn; the condition (not
            // a clock) waits for it so close() tears down a REAL process.
            condition: { closeProbePane?.process?.running == true },
            assert: { [self] in
                guard let controller = closeProbeController, let pane = closeProbePane else {
                    throw ProbeFailure("close-pane setup lost")
                }
                let windowBefore = controller.window
                controller.close(pane: pane)
                let panes = controller.allPanes()
                let minDim = panes.map { min($0.frame.width, $0.frame.height) }.min() ?? 0
                let windowAlive = controller.window != nil && controller.window === windowBefore
                    && controllers.contains { $0 === controller }
                let shellAlive = panes.first?.process.running ?? false
                print("UIPROBE-CLOSEPANE window_alive=\(windowAlive) panes=\(panes.count) expected_panes=\(closeProbePaneCountBefore) min_pane_dim=\(Int(minDim)) shell_alive=\(shellAlive)")
                print("UIPROBE-CLOSEPANE-TREE after-close:\n\(controller.probeTreeDump())")
                guard windowAlive, panes.count == closeProbePaneCountBefore,
                      minDim >= 50, shellAlive else {
                    throw ProbeFailure("close-pane blanked the tab")
                }
            }))
    }

    // MARK: - Closed panes release their shells and ptys

    /// Codex review 2026-12-27 (findings §1): every closed pane left its zsh
    /// running and its pty master open (or, once the shell exited, a zombie).
    /// Twenty split/close cycles of a plain shell pane, then one whose shell
    /// is running a foreground job, through the real close(pane:) path; then
    /// the app's own pty masters, live children and zombies must come back
    /// to where they were, and the job's process group must be gone.
    private func addPtyReleaseSteps(_ probe: ProbeRunner) {
        let plainCycles = 20
        var baseline: ProcessCensus?
        var controller: TerminalWindowController?
        var open: PaneView?
        var openedAt: TimeInterval = 0
        var closed = 0
        var jobGroup: pid_t?
        var jobSentAt: TimeInterval = 0
        var settleStart: TimeInterval = 0
        func jobGroupGone() -> Bool {
            guard let jobGroup else { return false }
            return kill(-jobGroup, 0) == -1 && errno == ESRCH  // signal 0 sends nothing
        }
        func released(_ now: ProcessCensus, _ base: ProcessCensus) -> Bool {
            now.ptyMasters <= base.ptyMasters && now.liveChildren <= base.liveChildren
                && now.zombieChildren <= base.zombieChildren
        }
        probe.addStateful(ProbeStep(
            name: "pty-release-cycles", timeout: 120,
            action: { [self] in
                controller = keyController()
                baseline = ProcessCensus.take()
                print("UIPROBE-PTYRELEASE baseline \(baseline!) zombie_pids=\(ProcessCensus.zombieChildPids())")
            },
            condition: {
                guard let controller else { return true }  // assert reports it
                let now = ProcessInfo.processInfo.systemUptime
                guard let pane = open else {
                    if closed > plainCycles { return true }
                    let before = controller.allPanes()
                    controller.splitCurrentPane(vertical: closed % 2 == 0)
                    open = controller.allPanes().first { p in !before.contains { $0 === p } }
                    openedAt = now
                    return open == nil  // a failed split ends the loop; assert reports it
                }
                // A real shell at its prompt, not one still starting up.
                guard let process = pane.process, process.running, now - openedAt > 0.3,
                      !pane.liveScreenText().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return false
                }
                if closed == plainCycles {
                    // The last pane runs a foreground job when it is closed.
                    if jobGroup == nil {
                        // Resent if a starting shell dropped the typeahead.
                        if now - jobSentAt > 3 { pane.send(txt: "sleep 300\r"); jobSentAt = now }
                        guard let fg = ProcessInspector.foregroundPgid(masterFd: process.childfd),
                              fg != process.shellPid else { return false }
                        jobGroup = fg
                    }
                }
                controller.close(pane: pane)
                open = nil
                closed += 1
                return false
            },
            assert: {
                guard controller != nil else { throw ProbeFailure("no key controller for the pty-release leg") }
                guard closed == plainCycles + 1, jobGroup != nil else {
                    throw ProbeFailure("pty-release cycles stopped at \(closed)/\(plainCycles + 1) (job group \(jobGroup.map(String.init) ?? "nil"))")
                }
                settleStart = ProcessInfo.processInfo.systemUptime
            },
            onFailure: {
                let process = open?.process
                let fg = process.flatMap { ProcessInspector.foregroundPgid(masterFd: $0.childfd) }
                let tail = open?.liveScreenText().split(separator: "\n").suffix(4).joined(separator: " | ") ?? ""
                print("UIPROBE-PTYRELEASE stalled closed=\(closed) open=\(open != nil) running=\(process?.running ?? false) shell=\(process?.shellPid ?? 0) fg=\(fg.map(String.init) ?? "nil") job_group=\(jobGroup.map(String.init) ?? "nil") screen=\(tail)")
            }))
        probe.addStateful(ProbeStep(
            name: "pty-release-back-to-baseline", timeout: 20,
            // Shells get a hangup, a kill after the reaper's grace if they
            // ignore it, then are reaped: give that time, then judge.
            condition: {
                guard let baseline else { return true }
                if released(ProcessCensus.take(), baseline) && jobGroupGone()
                    && ChildReaper.shared.ownedPids.isEmpty { return true }
                return ProcessInfo.processInfo.systemUptime - settleStart > 12
            },
            assert: {
                guard let baseline else { throw ProbeFailure("pty-release baseline missing") }
                let after = ProcessCensus.take()
                let jobGone = jobGroupGone()
                let owned = ChildReaper.shared.ownedPids
                print("UIPROBE-PTYRELEASE closed=\(closed) baseline \(baseline) after \(after) job_group_gone=\(jobGone) reaper_owned=\(owned) zombie_pids=\(ProcessCensus.zombieChildPids())")
                guard released(after, baseline), jobGone, owned.isEmpty else {
                    throw ProbeFailure("closed panes kept their shells or ptys: baseline \(baseline), after \(closed) closes \(after), job group gone \(jobGone), still owned \(owned)")
                }
            }))

        // Codex review 2026-12-27 (blocking): who reaps a shell must not depend
        // on SwiftTerm's `running`. (A) The terminal hits end-of-file while the
        // shell still runs (running is false, the exit handler not yet run),
        // then the pane closes: that exact pid must not be left a zombie.
        // (B) The shell exits by itself and the pane closes from SwiftTerm's
        // exit handler: the pid is already reaped, so nothing may hand it off
        // or signal it.
        var eofPid: pid_t = 0
        var exitPid: pid_t = 0
        var handoffsBefore = 0
        var stage = 0
        var stageAt: TimeInterval = 0
        var sentAt: TimeInterval = 0
        func gone(_ pid: pid_t) -> Bool { pid > 1 && kill(pid, 0) == -1 && errno == ESRCH }
        probe.addStateful(ProbeStep(
            name: "pty-release-exit-orderings", timeout: 40,
            condition: { [self] in
                guard let controller = keyController() else { return true }
                let now = ProcessInfo.processInfo.systemUptime
                switch stage {
                case 0, 3:  // open a fresh pane
                    let before = controller.allPanes()
                    controller.splitCurrentPane(vertical: true)
                    open = controller.allPanes().first { p in !before.contains { $0 === p } }
                    stageAt = now; sentAt = 0; stage += 1
                    return open == nil
                case 1:  // (A) wait for a prompt, then drop every tty fd but keep running
                    guard let pane = open, let process = pane.process else { return true }
                    if process.running {
                        guard now - stageAt > 0.3,
                              !pane.liveScreenText().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
                        if now - sentAt > 3 {
                            pane.send(txt: "exec /bin/sh -c 'exec </dev/null >/dev/null 2>&1; sleep 4'\r")
                            sentAt = now
                        }
                        return false
                    }
                    eofPid = process.shellPid
                    controller.close(pane: pane)
                    open = nil; stageAt = now; stage = 2
                    return false
                case 2:  // (A) judged later; move on to (B)
                    stage = 3
                    return false
                case 4:  // (B) wait for a prompt, then let the shell exit by itself
                    guard let pane = open, let process = pane.process else { return true }
                    if exitPid == 0 {
                        guard process.running, now - stageAt > 0.3,
                              !pane.liveScreenText().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
                        exitPid = process.shellPid
                        handoffsBefore = PaneView.probeShellHandoffs
                        pane.send(txt: "exit\r")
                        stageAt = now
                        return false
                    }
                    if controller.allPanes().contains(where: { $0 === pane }) { return false }
                    open = nil; stageAt = now; stage = 5
                    return false
                default:  // both pids gone (the eof one after its sleep and the reaper)
                    return (gone(eofPid) && gone(exitPid)) || now - stageAt > 12
                }
            },
            assert: {
                let handoffs = PaneView.probeShellHandoffs - handoffsBefore
                let zombies = ProcessCensus.zombieChildPids()
                print("UIPROBE-PTYORDER eof_pid=\(eofPid) eof_gone=\(gone(eofPid)) exit_pid=\(exitPid) exit_gone=\(gone(exitPid)) exit_handoffs=\(handoffs) zombie_pids=\(zombies)")
                guard stage == 5 || stage > 5 else { throw ProbeFailure("exit-ordering leg stopped at stage \(stage)") }
                guard gone(eofPid), gone(exitPid), handoffs == 0 else {
                    throw ProbeFailure("a closed pane's shell was left behind or signalled after it was reaped (eof gone \(gone(eofPid)), exit gone \(gone(exitPid)), handoffs after a natural exit \(handoffs), zombies \(zombies))")
                }
            }))
    }

    // MARK: - SCROLL UX legs (selection survives scroll + overlay scrollbar)

    /// Buffer-absolute row (a Position row) whose full trimmed text equals
    /// `exact` — the scroll-invariant walk PaneView.scrollbackText uses.
    /// Exact match keeps the shell's ECHOED command line (prompt + command)
    /// from shadowing the command's OUTPUT line.
    private func probeAbsoluteRow(of exact: String, in pane: PaneView) -> Int? {
        let terminal = pane.getTerminal()
        var row = terminal.buffer.totalLinesTrimmed
        while let line = terminal.getScrollInvariantLine(row: row) {
            if line.translateToString(trimRight: true) == exact {
                return row - terminal.buffer.totalLinesTrimmed
            }
            row += 1
        }
        return nil
    }

    /// PROBE-ONLY frame repair for the geometry-asserting scroll-UX legs.
    /// Quiet-mode quirk, verified pre-existing at HEAD f253ed3 with a frame
    /// tracer: after tab-select gestures, a layout-engine pass in the
    /// never-displayed offscreen window can re-apply STALE zero-size derived
    /// constraints to a presented pane
    /// (NSViewActuallyUpdateFrameFromLayoutEngine ← [NSView layout]); a real
    /// on-screen display pass refreshes them, which quiet runs never get.
    /// Re-adopting the superview bounds is exactly what that display pass
    /// would settle on. Model-level legs never need this.
    private func probeRepairPaneFrame(_ pane: PaneView) {
        if pane.bounds.width < 50 || pane.bounds.height < 50,
           let sv = pane.superview, sv.bounds.width >= 50, sv.bounds.height >= 50 {
            pane.frame = sv.bounds
        }
        pane.scrollerOverlay?.updateFrameToBand()
    }

    /// A real mouse event aimed at a point in `view`'s own coordinates, for
    /// driving the overlay scroller's actual event handlers.
    private func probeMouseEvent(_ type: NSEvent.EventType, in view: NSView,
                                 at point: NSPoint, clickCount: Int = 1) -> NSEvent? {
        NSEvent.mouseEvent(with: type,
                           location: view.convert(point, to: nil),
                           modifierFlags: [],
                           timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: view.window?.windowNumber ?? 0,
                           context: nil, eventNumber: 0, clickCount: clickCount,
                           pressure: 1)
    }

    /// Founder asks (SCROLL UX stage): 1) a selection is anchored to buffer
    /// CONTENT — it scrolls with the text, survives streaming output, and a
    /// mid-drag extension stays glued to where the drag started (headless
    /// twin: SelectionScrollAnchoringTests); 2) every pane carries an
    /// auto-hiding overlay scrollbar — appears on scroll activity, knob
    /// proportional and draggable, track clicks page, fades ~1s idle, and
    /// eats no terminal events while hidden. Stateless behaviors — fresh
    /// mode is sufficient (they run in restored too via the shared list,
    /// which is free extra coverage).
    // swiftlint:disable:next function_body_length
    private func addScrollUXSteps(_ probe: ProbeRunner) {
        var pane: PaneView?
        var savedCopyOnSelect = true
        var selectionTextBefore: String?

        probe.add(ProbeStep(
            name: "selection-scroll-setup", timeout: 12,
            action: { [self] in
                // A tab whose pane PRESENTS with real bounds, selected via
                // the real gesture path. (Quiet-mode quirk, PROBE-ONLY — see
                // probeRepairPaneFrame: a tab re-selected by the earlier
                // gesture legs can carry zero-frame layout-engine constants
                // that a display pass would refresh but an offscreen run
                // never does — so these legs pick a healthy tab instead of
                // fighting the engine.)
                guard let host = hosts.first(where: { $0.window?.isVisible == true })
                        ?? keyHost(),
                      let controller = host.tabs.first(where: { c in
                          c.allPanes().contains {
                              !($0 is SerialPaneView) && $0.bounds.width >= 50
                                  && $0.bounds.height >= 50
                          }
                      }),
                      let target = controller.allPanes()
                          .first(where: { !($0 is SerialPaneView) }) else {
                    probeFail("scroll-ux: no presented shell pane")
                }
                host.select(controller)
                pane = target
                // Keep the runner's clipboard out of it: copy-on-select would
                // clobber the pasteboard on every selection this leg makes.
                savedCopyOnSelect = target.copyOnSelect
                target.copyOnSelect = false
                // Start from a clean line: gate logs showed stray characters
                // already on this prompt ("to r", "sme") that garbled the
                // command. ^C goes through the tty's interrupt, which resets
                // zle whatever state it is in.
                target.send(txt: "\u{03}")
                target.send(txt: "printf 'SELMARKA-one\\n'; seq 1 5\r")
            },
            // NOTE: no geometry conditions or frame repairs in the SELECTION
            // legs — they certify model/selection truth, which holds on a
            // zero-framed quiet-mode pane, and a frame repair goes through
            // resizeSubviews, which clears the selection by design.
            condition: { [self] in
                guard let pane else { return false }
                return probeAbsoluteRow(of: "SELMARKA-one", in: pane) != nil
                    && probeAbsoluteRow(of: "5", in: pane) != nil
            },
            onFailure: { [self] in
                for (i, h) in hosts.enumerated() {
                    print("UIPROBE-SCROLLUX host[\(i)] ws=\(h.workspaceId ?? "nil") visible=\(h.window?.isVisible == true) selected=\(h.selectedTab?.tabId.prefix(8) ?? "nil") tabs=\(h.tabs.map { "\($0.tabId.prefix(8)):\($0.allPanes().map { p in "\(Int(p.bounds.width))x\(Int(p.bounds.height))" })" })")
                }
                if let pane {
                    var chain: [String] = []
                    var v: NSView? = pane
                    while let view = v {
                        chain.append("\(type(of: view)):\(Int(view.frame.width))x\(Int(view.frame.height))")
                        v = view.superview
                    }
                    print("UIPROBE-SCROLLUX pane_chain=\(chain.joined(separator: " < "))")
                    let tail = pane.scrollbackText(maxLines: 12)
                        .split(separator: "\n", omittingEmptySubsequences: false).suffix(12)
                    print("UIPROBE-SCROLLUX pane_tail=\(tail.map { String($0) })")
                }
            }))

        // The founder bug itself: with a selection standing, STREAMING output
        // must neither clear it nor move it off its content. (SwiftTerm
        // 1.20.0 cleared it in feedPrepare/linefeed whenever
        // allowMouseReporting was true — the config default — even with no
        // app tracking the mouse; PaneView now derives that flag.)
        probe.add(ProbeStep(
            name: "selection-survives-stream", timeout: 15,
            action: { [self] in
                guard let pane, let row = probeAbsoluteRow(of: "SELMARKA-one", in: pane)
                else { probeFail("selection leg: marker row not found") }
                // The drag path's own service calls (mouseDown/mouseDragged
                // route through exactly these — verified in
                // MacTerminalView.swift).
                let selection = pane.selection!
                selection.setSoftStart(bufferPosition: Position(col: 0, row: row))
                selection.startSelection()
                selection.dragExtend(bufferPosition: Position(col: 12, row: row))
                selectionTextBefore = pane.getSelection()
                guard selectionTextBefore?.contains("SELMARKA-one") == true else {
                    probeFail("selection leg: seeded selection reads \(selectionTextBefore ?? "nil")")
                }
                pane.send(txt: "seq 1 200; echo selstream-done\r")
            },
            condition: { [self] in
                guard let pane else { return false }
                return probeAbsoluteRow(of: "selstream-done", in: pane) != nil
            },
            assert: {
                guard let pane else { throw ProbeFailure("pane lost") }
                let text = pane.getSelection()
                print("UIPROBE-SELECTION active=\(pane.selectionActive) text=\(text?.debugDescription ?? "nil") can_scroll=\(pane.canScroll)")
                guard pane.selectionActive else {
                    throw ProbeFailure("streaming output cleared the selection (the founder bug)")
                }
                guard text == selectionTextBefore else {
                    throw ProbeFailure("selection drifted off its content: \(text?.debugDescription ?? "nil") != \(selectionTextBefore?.debugDescription ?? "nil")")
                }
                guard pane.canScroll else {
                    throw ProbeFailure("stream did not scroll the buffer — leg proved nothing")
                }
            },
            onFailure: {
                print("UIPROBE-SELECTION tail=\(pane?.scrollbackText(maxLines: 60).suffix(300) ?? "")")
            }))

        // Mid-drag: with the button conceptually down, output streams, the
        // anchor stays glued to its content, and the continuing drag extends
        // over the content now under the pointer.
        probe.add(ProbeStep(
            name: "selection-mid-drag-glued", timeout: 15,
            action: { [self] in
                guard let pane, let row = probeAbsoluteRow(of: "selstream-done", in: pane)
                else { probeFail("mid-drag leg: anchor row not found") }
                let selection = pane.selection!
                selection.setSoftStart(bufferPosition: Position(col: 0, row: row))
                selection.startSelection()
                selection.dragExtend(bufferPosition: Position(col: 14, row: row))
                selectionTextBefore = pane.getSelection()
                pane.send(txt: "seq 1 60; echo middrag-done\r")
            },
            condition: { [self] in
                guard let pane else { return false }
                return probeAbsoluteRow(of: "middrag-done", in: pane) != nil
            },
            assert: { [self] in
                guard let pane else { throw ProbeFailure("pane lost") }
                guard pane.selectionActive, pane.getSelection() == selectionTextBefore else {
                    throw ProbeFailure("in-flight drag lost its content anchor (got \(pane.getSelection()?.debugDescription ?? "nil"))")
                }
                guard let target = probeAbsoluteRow(of: "middrag-done", in: pane) else {
                    throw ProbeFailure("mid-drag leg: target row vanished")
                }
                // The drag continues to the CURRENT position of later
                // content — what mouseDragged passes for the pointer now.
                pane.selection.dragExtend(bufferPosition: Position(col: 12, row: target))
                let extended = pane.getSelection() ?? ""
                print("UIPROBE-SELECTION mid_drag_glued=true extended_len=\(extended.count)")
                guard extended.contains("selstream-done"), extended.contains("middrag-done") else {
                    throw ProbeFailure("drag extension not glued to content (got \(extended.debugDescription.prefix(120)))")
                }
                pane.selectNone()
                pane.copyOnSelect = savedCopyOnSelect
            }))

        // The derived-flag contract both ways: an app enabling mouse tracking
        // gets its events (allowMouseReporting flips on), and turning it off
        // restores feed-time selection preservation. The `sleep` keeps a
        // program in the foreground while this is checked: the shell's next
        // prompt turns mouse reporting off (stale-mouse-mode-reset-at-prompt).
        // The same output chunk carries the prompt reset, then an enable,
        // then a foreign OSC 133;A: the later enable must win (byte order),
        // and a 133;A printed by a program must not reset anything (only
        // memterm's own precmd does).
        probe.add(ProbeStep(
            name: "mouse-reporting-flag-syncs", timeout: 10,
            action: {
                pane?.send(txt: "printf '\(PromptModeReset.zshPrintfFormat)\\e[?1000h\\e]133;A\\a'; echo mr-on; sleep 2\r")
            },
            condition: { [self] in
                guard let pane else { return false }
                return probeAbsoluteRow(of: "mr-on", in: pane) != nil
            },
            assert: {
                guard let pane else { throw ProbeFailure("pane lost") }
                let mode = pane.getTerminal().mouseMode
                print("UIPROBE-MOUSEREPORT mode_active=\(mode != .off) allow=\(pane.allowMouseReporting)")
                guard mode != .off else { throw ProbeFailure("\\e[?1000h did not enable mouse mode") }
                guard pane.allowMouseReporting else {
                    throw ProbeFailure("allowMouseReporting not restored for a mouse-tracking app")
                }
            }))
        // A program that turns on any-event SGR mouse and focus reporting,
        // then exits without turning them off (an SSH session dropping
        // mid-tmux). Once the prompt is back, a mouse move must not be typed
        // into the shell as `35;210;1M`: the prompt resets those modes.
        probe.add(ProbeStep(
            name: "stale-mouse-mode-reset-at-prompt", timeout: 15,
            action: { pane?.send(txt: "printf '\\e[?1003h\\e[?1006h\\e[?1004h\\e[>1u\\e[>11u'; echo stale-on\r") },
            condition: { [self] in
                guard let pane else { return false }
                return probeAbsoluteRow(of: "stale-on", in: pane) != nil && pane.getTerminal().mouseMode == .off
            },
            assert: {
                guard let pane else { throw ProbeFailure("pane lost") }
                let t = pane.getTerminal()
                // Focus reporting is internal to SwiftTerm: observe it. A
                // focus change sends ESC[I to the shell only while 1004 is on.
                let before = pane.probeInputBytes
                t.setTerminalFocus(true)
                let focusBytes = pane.probeInputBytes - before
                let keyFlags = t.keyboardEnhancementFlags.rawValue
                print("UIPROBE-STALE-MOUSE mode_off=\(t.mouseMode == .off) focus_bytes=\(focusBytes) allow=\(pane.allowMouseReporting) key_flags=\(keyFlags)")
                guard focusBytes == 0 else { throw ProbeFailure("focus reporting left on after the prompt returned (\(focusBytes) bytes)") }
                // Founder bug 2026-11-30 (second report): a dead program's
                // kitty keyboard protocol made Ctrl+C arrive as ESC[99;5u.
                guard keyFlags == 0 else { throw ProbeFailure("kitty keyboard protocol left on after the prompt returned (flags \(keyFlags))") }
                guard !pane.allowMouseReporting else {
                    throw ProbeFailure("allowMouseReporting still on after the prompt reset mouse mode")
                }
            },
            onFailure: {
                guard let pane else { return }
                print("UIPROBE-STALE-MOUSE mode=\(pane.getTerminal().mouseMode) host_tabs=\(pane.window.map { _ in "y" } ?? "nowindow") screen=\(String(decoding: pane.visibleScreenBytes().bytes, as: UTF8.self).replacingOccurrences(of: "\u{1b}", with: "^[").suffix(600))")
            }))
        // Mouse reports queued while a program hung (SSH stalled on a
        // sleeping host) reach zle once it exits: they are discarded at the
        // prompt, never typed (no `35;10;5M`, no "command not found").
        // Idle prompt first: bytes that arrive while the line editor is not
        // reading yet are echoed raw by the tty (`^[[<35;…M`, the founder's
        // first line), which is not what this leg measures.
        var qmReadySince: Date?
        probe.add(ProbeStep(
            name: "queued-mouse-prompt-idle", timeout: 10,
            action: { qmReadySince = nil; pane?.send(txt: "echo qmr-$((1+1))\r") },
            condition: { [self] in
                guard let pane, probeAbsoluteRow(of: "qmr-2", in: pane) != nil else { return false }
                let since = qmReadySince ?? Date()
                qmReadySince = since
                return Date().timeIntervalSince(since) > 0.3
            }))
        probe.add(ProbeStep(
            name: "queued-mouse-reports-dropped-at-prompt", timeout: 10,
            action: { pane?.send(txt: "\u{1b}[<35;10;5M\u{1b}[<35;11;5M\u{1b}[<0;12;5mecho qm-$((40+2))\r") },
            // Ends on the echo, or as soon as a report shows up typed (then
            // the echo is glued to it and never runs on its own).
            condition: { [self] in
                guard let pane else { return false }
                return probeAbsoluteRow(of: "qm-42", in: pane) != nil || probeQueuedMouseLeaked(pane)
            },
            assert: { [self] in
                guard let pane else { throw ProbeFailure("pane lost") }
                let screen = String(decoding: pane.visibleScreenBytes().bytes, as: UTF8.self)
                let leaked = probeQueuedMouseLeaked(pane)
                print("UIPROBE-QUEUED-MOUSE dropped=\(!leaked)")
                guard !leaked else {
                    let lines = screen.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    throw ProbeFailure("queued mouse reports were typed at the prompt: title=\(pane.window?.title ?? "") last=\(lines.suffix(4).joined(separator: " | ").replacingOccurrences(of: "\u{1b}", with: "^["))")
                }
            }))
        probe.add(ProbeStep(
            name: "mouse-reporting-flag-clears", timeout: 10,
            action: { pane?.send(txt: "printf '\\e[?1000h\\e[?1000l'; echo mr-off\r") },
            condition: { [self] in
                guard let pane else { return false }
                return probeAbsoluteRow(of: "mr-off", in: pane) != nil
            },
            assert: {
                guard let pane else { throw ProbeFailure("pane lost") }
                guard pane.getTerminal().mouseMode == .off else {
                    throw ProbeFailure("\\e[?1000l did not disable mouse mode")
                }
                guard !pane.allowMouseReporting else {
                    throw ProbeFailure("allowMouseReporting stuck on — feed-time clears would return")
                }
            }))

        // ---- Overlay scrollbar ----
        probe.add(ProbeStep(
            name: "overlay-scroller-appears", timeout: 15,
            action: {
                pane?.send(txt: "seq 1 250\r")
            },
            condition: { [self] in
                guard let pane else { return false }
                probeRepairPaneFrame(pane)
                return pane.canScroll && pane.bounds.height >= 100
                    && probeAbsoluteRow(of: "250", in: pane) != nil
            },
            assert: {
                guard let pane, let overlay = pane.scrollerOverlay else {
                    throw ProbeFailure("no overlay scroller installed on the pane")
                }
                // Scroll to mid-history: activity must present the bar with a
                // plausible, proportional knob.
                pane.scroll(toPosition: 0.5)
                guard overlay.probeVisible else {
                    throw ProbeFailure("overlay scroller did not appear on scroll activity")
                }
                guard let knob = overlay.probeKnobFrame() else {
                    throw ProbeFailure("overlay scroller has no knob while scrollable")
                }
                let track = overlay.bounds.height
                print("UIPROBE-SCROLLER visible=true knob_y=\(Int(knob.minY)) knob_h=\(Int(knob.height)) track_h=\(Int(track)) position=\(String(format: "%.2f", pane.scrollPosition)) thumb=\(String(format: "%.3f", pane.scrollThumbsize))")
                guard knob.height >= OverlayScrollerLayout.minKnobLength,
                      knob.height < track / 2 else {
                    throw ProbeFailure("knob geometry implausible: h=\(knob.height) of track=\(track)")
                }
                guard abs(pane.scrollPosition - 0.5) < 0.1 else {
                    throw ProbeFailure("scroll(toPosition: 0.5) landed at \(pane.scrollPosition)")
                }
                // Rendered-bitmap truth (§2.3): VISIBLE pass only, the same
                // split the composited chrome truths use. In quiet offscreen
                // runs cacheDisplay's internal layout pass re-zeroes the band
                // (the stale-engine quirk above) faster than any repair, so
                // the pixel half of this leg belongs to the run where real
                // display passes keep frames honest. Knob and track are white
                // at different ALPHAS, so the capture is composited over a
                // known dark ground first; an undrawn overlay stays uniform
                // and fails.
                // Rendered-bitmap truth (§2.3): render the band's own
                // drawing (the exact draw() body, parameterized) into an
                // offscreen context of KNOWN geometry and assert real pixels
                // over a dark ground. Deliberately not a cacheDisplay or
                // window capture: cacheDisplay's internal layout pass
                // re-zeroes the band via the stale-engine quirk documented on
                // probeRepairPaneFrame, and CGWindowListCreateImage needs an
                // on-screen composited window — neither exists in quiet runs.
                let renderSize = NSSize(width: OverlayScrollerLayout.bandWidth,
                                        height: 400)
                let composed = NSImage(size: renderSize)
                composed.lockFocus()
                // Ground OPPOSITE the theme's knob color (light themes draw a
                // black-alpha knob — the light-theme matrix leg caught a
                // black-on-black uniform sample here).
                (overlay.probeDarkGround ? NSColor.black : NSColor.white).setFill()
                NSRect(origin: .zero, size: renderSize).fill()
                overlay.renderBand(in: NSRect(origin: .zero, size: renderSize),
                                   metrics: OverlayScrollerMetrics(
                                       trackLength: renderSize.height,
                                       proportion: pane.scrollThumbsize,
                                       position: CGFloat(pane.scrollPosition)))
                composed.unlockFocus()
                guard let tiff = composed.tiffRepresentation,
                      let bmp = NSBitmapImageRep(data: tiff) else {
                    throw ProbeFailure("overlay band render unavailable")
                }
                // Middle third — the knob sits there at position 0.5.
                let middle = CGRect(x: 0, y: renderSize.height / 3,
                                    width: renderSize.width,
                                    height: renderSize.height / 3)
                try assertRendered(bmp, region: middle, what: "overlay scroller knob")
                print("UIPROBE-SCROLLER band_rendered_ok=true")
            },
            onFailure: {
                if let pane, let overlay = pane.scrollerOverlay {
                    print("UIPROBE-SCROLLER hidden=\(overlay.isHidden) alpha=\(overlay.alphaValue) frame=\(overlay.frame) pane_bounds=\(pane.bounds) can_scroll=\(pane.canScroll)")
                }
            }))

        probe.add(ProbeStep(
            name: "overlay-scroller-drag", timeout: 8,
            assert: { [self] in
                if let pane { probeRepairPaneFrame(pane) }
                guard let pane, let overlay = pane.scrollerOverlay,
                      let knob = overlay.probeKnobFrame() else {
                    throw ProbeFailure("drag leg: no knob")
                }
                let grab = NSPoint(x: knob.midX, y: knob.midY)
                guard let down = probeMouseEvent(.leftMouseDown, in: overlay, at: grab) else {
                    throw ProbeFailure("drag leg: could not synthesize events")
                }
                overlay.mouseDown(with: down)
                guard overlay.probeVisible else {
                    throw ProbeFailure("bar not pinned visible during a knob drag")
                }
                // To the very top of the track → oldest scrollback.
                let top = NSPoint(x: knob.midX, y: knob.height / 2)
                overlay.mouseDragged(with: probeMouseEvent(.leftMouseDragged, in: overlay, at: top)!)
                let atTop = pane.scrollPosition
                // And to the very bottom → live edge.
                let bottom = NSPoint(x: knob.midX, y: overlay.bounds.height - knob.height / 2)
                overlay.mouseDragged(with: probeMouseEvent(.leftMouseDragged, in: overlay, at: bottom)!)
                let atBottom = pane.scrollPosition
                overlay.mouseUp(with: probeMouseEvent(.leftMouseUp, in: overlay, at: bottom)!)
                print("UIPROBE-SCROLLER drag_top_position=\(String(format: "%.3f", atTop)) drag_bottom_position=\(String(format: "%.3f", atBottom))")
                guard atTop < 0.01 else {
                    throw ProbeFailure("knob drag to top landed at \(atTop), want 0")
                }
                guard atBottom > 0.99 else {
                    throw ProbeFailure("knob drag to bottom landed at \(atBottom), want 1")
                }
            }))

        // With the bar VISIBLE (pinned by the drag above), the band eats only
        // its own 12pt strip: a click point in the band resolves to the
        // overlay, a point outside it resolves through to the pane — the
        // terminal's mouse path (selection drags, mouse reporting) is never
        // intercepted outside the band.
        probe.add(ProbeStep(
            name: "overlay-scroller-click-transparency", timeout: 8,
            assert: { [self] in
                if let pane { probeRepairPaneFrame(pane) }
                guard let pane, let overlay = pane.scrollerOverlay else {
                    throw ProbeFailure("transparency leg: overlay lost")
                }
                // Fresh activity keeps the leg honest even if the ~1s idle
                // fade elapsed between steps.
                if !overlay.probeVisible { pane.scrollUp(lines: 1) }
                guard overlay.probeVisible else {
                    throw ProbeFailure("transparency leg: band would not present on activity")
                }
                // NSView.hitTest takes superview coordinates.
                func paneHit(atPaneX x: CGFloat, y: CGFloat) -> NSView? {
                    pane.hitTest(pane.convert(NSPoint(x: x, y: y),
                                              to: pane.superview))
                }
                let inBand = paneHit(atPaneX: pane.bounds.width
                                        - OverlayScrollerLayout.bandWidth / 2,
                                     y: pane.bounds.midY)
                let outsideBand = paneHit(atPaneX: pane.bounds.midX,
                                          y: pane.bounds.midY)
                let bandHitOK = inBand === overlay
                    || inBand?.isDescendant(of: overlay) == true
                let outsideRoutesToPane = outsideBand != nil
                    && outsideBand?.isDescendant(of: overlay) != true
                print("UIPROBE-SCROLLER visible_band_hit=\(bandHitOK) outside_band_hits_pane=\(outsideRoutesToPane) outside_view=\(outsideBand.map { String(describing: type(of: $0)) } ?? "nil")")
                guard bandHitOK else {
                    throw ProbeFailure("visible band did not claim clicks in its own strip")
                }
                guard outsideRoutesToPane else {
                    throw ProbeFailure("visible scroller intercepts clicks outside its band (hit=\(String(describing: outsideBand)))")
                }
            }))

        probe.add(ProbeStep(
            name: "overlay-scroller-track-page", timeout: 8,
            assert: { [self] in
                if let pane { probeRepairPaneFrame(pane) }
                guard let pane, let overlay = pane.scrollerOverlay,
                      let knob = overlay.probeKnobFrame() else {
                    throw ProbeFailure("page leg: no knob")
                }
                // Knob sits at the bottom (previous leg): click ABOVE it.
                let before = pane.getTerminal().buffer.yDisp
                let above = NSPoint(x: knob.midX, y: max(knob.minY - 10, 1))
                overlay.mouseDown(with: probeMouseEvent(.leftMouseDown, in: overlay, at: above)!)
                overlay.mouseUp(with: probeMouseEvent(.leftMouseUp, in: overlay, at: above)!)
                let after = pane.getTerminal().buffer.yDisp
                let rows = pane.getTerminal().rows
                print("UIPROBE-SCROLLER page_up_ydisp \(before)->\(after) rows=\(rows)")
                guard after == max(before - rows, 0), after < before else {
                    throw ProbeFailure("track click above the knob did not page up (\(before)->\(after))")
                }
            }))

        probe.add(ProbeStep(
            name: "overlay-scroller-fades", timeout: 10,
            action: {
                // Back to the live bottom for the legs that follow; that is
                // itself scroll activity — the fade condition then waits out
                // the ~1s idle delay.
                pane?.scroll(toPosition: 1.0)
            },
            condition: {
                // Wait for the VIEW to fade, not just the visibility model:
                // the model expires a beat before the scheduled fade work
                // runs, and a poll landing in that window met the old
                // condition while hitTest (keyed on isHidden/alpha) still
                // returned the band — a phase-of-poll flake, caught live
                // 2026-09-02 when new legs shifted the poll cadence.
                guard let overlay = pane?.scrollerOverlay else { return false }
                return !overlay.probeVisible
                    && (overlay.isHidden || overlay.alphaValue <= 0.1)
            },
            assert: {
                guard let pane, let overlay = pane.scrollerOverlay else {
                    throw ProbeFailure("fade leg: overlay lost")
                }
                // Hidden bar must not eat terminal mouse events: hit-testing
                // its band resolves to nothing.
                let bandPoint = NSPoint(x: overlay.frame.midX, y: overlay.frame.midY)
                guard overlay.hitTest(bandPoint) == nil else {
                    throw ProbeFailure("hidden scroller still intercepts mouse events in its band")
                }
                print("UIPROBE-SCROLLER faded=true hit_test_transparent=true")
            },
            onFailure: {
                if let overlay = pane?.scrollerOverlay {
                    print("UIPROBE-SCROLLER hidden=\(overlay.isHidden) alpha=\(overlay.alphaValue)")
                }
            }))

        // Per-pane in a split: each pane owns its own band — scrolling one
        // pane presents ITS band only, the sibling's stays hidden. The split
        // is torn down through the real close(pane:) path afterwards.
        var splitPane: PaneView?
        var splitController: TerminalWindowController?
        var splitPaneCountBefore = 0
        probe.add(ProbeStep(
            name: "overlay-scroller-per-pane-split", timeout: 20,
            action: { [self] in
                guard let pane,
                      let controller = controllers.first(where: { c in
                          c.allPanes().contains { $0 === pane }
                      }) else {
                    probeFail("per-pane leg: scroll-ux pane lost its controller")
                }
                splitController = controller
                if let host = controller.host {
                    host.focusWindow()
                    host.select(controller)
                }
                let before = controller.allPanes()
                splitPaneCountBefore = before.count
                controller.splitCurrentPane(vertical: false)
                splitPane = controller.allPanes()
                    .first { p in !before.contains { $0 === p } }
                guard let fresh = splitPane else {
                    probeFail("per-pane leg: split created no new pane")
                }
                fresh.send(txt: "seq 1 250\r")
            },
            condition: { [self] in
                guard let fresh = splitPane else { return false }
                probeRepairPaneFrame(fresh)
                return fresh.process?.running == true && fresh.canScroll
                    && probeAbsoluteRow(of: "250", in: fresh) != nil
            },
            assert: { [self] in
                guard let pane, let fresh = splitPane,
                      let controller = splitController else {
                    throw ProbeFailure("per-pane leg: setup lost")
                }
                probeRepairPaneFrame(fresh)
                guard let freshOverlay = fresh.scrollerOverlay,
                      let mainOverlay = pane.scrollerOverlay else {
                    throw ProbeFailure("a split pane is missing its overlay scroller")
                }
                guard freshOverlay !== mainOverlay,
                      freshOverlay.superview === fresh,
                      mainOverlay.superview === pane else {
                    throw ProbeFailure("split panes share/misparent overlay scrollers")
                }
                fresh.scroll(toPosition: 0.5)
                let freshVisible = freshOverlay.probeVisible
                let siblingStayedHidden = !mainOverlay.probeVisible
                print("UIPROBE-SCROLLER split_distinct_bands=true fresh_band_visible=\(freshVisible) sibling_band_hidden=\(siblingStayedHidden)")
                guard freshVisible else {
                    throw ProbeFailure("scrolling a split pane did not present its own band")
                }
                guard siblingStayedHidden else {
                    throw ProbeFailure("scrolling one split pane presented the sibling's band too")
                }
                controller.close(pane: fresh)
                guard controller.allPanes().count == splitPaneCountBefore else {
                    throw ProbeFailure("per-pane leg teardown left \(controller.allPanes().count) panes (want \(splitPaneCountBefore))")
                }
            },
            onFailure: {
                print("UIPROBE-SCROLLER split_pane=\(String(describing: splitPane?.bounds)) can_scroll=\(splitPane?.canScroll == true) overlay=\(String(describing: splitPane?.scrollerOverlay?.frame))")
            }))
    }

    // MARK: - Serial legs (pty pair — real /dev/cu.* NEVER touched; keep-list)

    private func addSerialSteps(_ probe: ProbeRunner) {
        var serialMasterFD: Int32 = -1
        var serialPane: SerialPaneView?
        var serialSlavePath = ""
        var serialController: TerminalWindowController?
        // Serial submenu item titles via the REAL context-menu construction
        // (the Disconnect/Connect toggle title must flip with state).
        func serialSubmenuTitles() -> [String] {
            guard let pane = serialPane, let controller = serialController,
                  let submenu = controller.contextMenu(for: pane).items
                      .first(where: { $0.title == "Serial" })?.submenu else { return [] }
            return submenu.items.map(\.title)
        }
        probe.add(ProbeStep(
            name: "serial-open-rx", timeout: 10,
            action: { [self] in
                let master = posix_openpt(O_RDWR | O_NOCTTY)
                guard master >= 0, grantpt(master) == 0, unlockpt(master) == 0,
                      let slaveC = ptsname(master),
                      case let slavePath = String(cString: slaveC), !slavePath.isEmpty else {
                    probeFail("serial leg: pty pair")
                }
                serialMasterFD = master
                serialSlavePath = slavePath
                // Raw master: no kernel echo/translation between the ends.
                var t = termios()
                tcgetattr(master, &t)
                cfmakeraw(&t)
                tcsetattr(master, TCSANOW, &t)
                _ = fcntl(master, F_SETFL, O_NONBLOCK)
                let setup = SerialPaneView.Setup(
                    path: slavePath, identity: "path:\(slavePath)", label: "probe-pty",
                    settings: SerialSettings(), txLineEnding: .crlf, localEcho: false)
                let controller = openSerialTab(setup: setup)
                serialController = controller
                guard let pane = controller.allPanes().first as? SerialPaneView else {
                    probeFail("serial leg: no serial pane")
                }
                serialPane = pane
                print("UIPROBE-SERIAL connected=\(pane.isConnected) title=\(pane.paneTitle)")
                if !pane.isConnected || !pane.paneTitle.contains("@ 115200") {
                    probeFail("serial pane did not connect (title=\(pane.paneTitle))")
                }
                let rx = Array("hello-serial\r\n".utf8)
                _ = rx.withUnsafeBytes { write(master, $0.baseAddress, $0.count) }
            },
            condition: {
                serialPane?.scrollbackText(maxLines: 200).contains("hello-serial") == true
            },
            assert: {
                print("UIPROBE-SERIAL rx_rendered=true")
                serialPane?.send(txt: "ping\r")  // keystroke path → send override → fd
            },
            onFailure: {
                let text = serialPane?.scrollbackText(maxLines: 200) ?? ""
                print("UIPROBE-SERIAL rx_rendered=false tail=\(text.suffix(300))")
            }))
        // SCROLL UX: serial panes carry the same overlay scroll band, with
        // its track stopped above the footer strip. Loopback RX fills the
        // scrollback; a programmatic scroll must present the bar.
        var serialBurst: [UInt8] = []
        probe.add(ProbeStep(
            name: "serial-scroller-band", timeout: 12,
            action: {
                var burst = ""
                for i in 1...150 { burst += "srl-\(i)\r\n" }
                serialBurst = Array(burst.utf8)
            },
            condition: { [self] in
                // The master fd is NONBLOCKING and the pty buffer is small:
                // the ~1.3KB burst goes out in short writes retried across
                // polls as the pane's reader drains the slave side.
                if !serialBurst.isEmpty {
                    let n = serialBurst.withUnsafeBytes {
                        write(serialMasterFD, $0.baseAddress, $0.count)
                    }
                    if n > 0 { serialBurst.removeFirst(n) }
                }
                guard let pane = serialPane else { return false }
                probeRepairPaneFrame(pane)
                return serialBurst.isEmpty && pane.canScroll
                    && pane.scrollbackText(maxLines: 300).contains("srl-150")
            },
            assert: { [self] in
                guard let pane = serialPane, let overlay = pane.scrollerOverlay else {
                    throw ProbeFailure("serial pane has no overlay scroller")
                }
                probeRepairPaneFrame(pane)
                let expectedHeight = pane.bounds.height - SerialFooterView.barHeight
                guard abs(overlay.frame.height - expectedHeight) <= 1 else {
                    throw ProbeFailure("scroll band overlaps the serial footer (band_h=\(overlay.frame.height) pane_h=\(pane.bounds.height))")
                }
                pane.scrollUp(lines: 5)
                guard overlay.probeVisible, let knob = overlay.probeKnobFrame() else {
                    throw ProbeFailure("serial overlay scroller did not appear on scroll")
                }
                print("UIPROBE-SCROLLER serial_band=true band_h=\(Int(overlay.frame.height)) knob_h=\(Int(knob.height))")
                // Back to the live edge so later serial legs read fresh RX.
                pane.scroll(toPosition: 1.0)
            },
            onFailure: {
                if let pane = serialPane {
                    print("UIPROBE-SCROLLER serial can_scroll=\(pane.canScroll) overlay=\(String(describing: pane.scrollerOverlay?.frame))")
                }
            }))
        // CRLF TX transform: the pane's Enter (CR) must arrive as CRLF; the
        // nonblocking master read accumulates across condition polls.
        var serialTxReceived = ""
        probe.add(ProbeStep(
            name: "serial-tx-crlf", timeout: 10,
            condition: {
                var buf = [UInt8](repeating: 0, count: 512)
                let n = read(serialMasterFD, &buf, buf.count)
                if n > 0 { serialTxReceived += String(decoding: buf[0..<n], as: UTF8.self) }
                return serialTxReceived.contains("ping\r\n")
            },
            assert: {
                guard let pane = serialPane else { throw ProbeFailure("serial pane lost") }
                print("UIPROBE-SERIAL tx_bytes=\(serialTxReceived.utf8.count) crlf_transform=true")
                // Local echo honored, both ways.
                let echoOffOK = !pane.scrollbackText(maxLines: 200).contains("ping")
                print("UIPROBE-SERIAL echo_off_honored=\(echoOffOK)")
                guard echoOffOK else { throw ProbeFailure("local-echo-off keystrokes rendered") }
                pane.updateLocalEcho(true)
                pane.send(txt: "echo-on-test")
                pane.setHexMode(true)
                let bytes: [UInt8] = [0xde, 0xad, 0xbe, 0xef, 0xde, 0xad, 0xbe, 0xef,
                                      0xde, 0xad, 0xbe, 0xef, 0xde, 0xad, 0xbe, 0xef]
                _ = bytes.withUnsafeBytes { write(serialMasterFD, $0.baseAddress, $0.count) }
            },
            onFailure: {
                print("UIPROBE-SERIAL tx_bytes=\(serialTxReceived.utf8.count) crlf_transform=false got=\(serialTxReceived.debugDescription)")
            }))
        // Footer bar (founder ask): strip pinned to the serial pane's bottom;
        // TX/RX lifetime counters advanced by the loopback bytes above and
        // painted through the ≤4 Hz throttle (the condition rides the
        // trailing flush, not a clock).
        probe.add(ProbeStep(
            name: "serial-footer-counters", timeout: 10,
            condition: {
                guard let pane = serialPane, let footer = pane.footerView else { return false }
                return pane.footerModel.rxBytes > 0 && pane.footerModel.txBytes > 0
                    && footer.probeRxText != "RX 0 B" && footer.probeTxText != "TX 0 B"
            },
            assert: {
                guard let pane = serialPane, let footer = pane.footerView else {
                    throw ProbeFailure("serial pane lost (footer leg)")
                }
                // Pinned to the bottom edge, full width, 22 pt (find-bar family).
                pane.layoutSubtreeIfNeeded()
                let frame = footer.frame
                guard footer.superview === pane,
                      frame.height == SerialFooterView.barHeight,
                      frame.minY <= 1, frame.width >= pane.bounds.width - 1 else {
                    throw ProbeFailure("footer not pinned to the pane bottom (frame=\(frame) pane=\(pane.bounds))")
                }
                // Painted truth: the labels carry the model's formatted totals.
                let model = pane.footerModel
                guard footer.probeTxText == "TX \(SerialFooterModel.formatBytes(model.txBytes))",
                      footer.probeRxText == "RX \(SerialFooterModel.formatBytes(model.rxBytes))" else {
                    throw ProbeFailure("footer counters disagree with the model (\(footer.probeTxText) / \(footer.probeRxText) vs tx=\(model.txBytes) rx=\(model.rxBytes))")
                }
                guard footer.currentLinkState == .connected else {
                    throw ProbeFailure("footer state dot not connected-green while connected")
                }
                // HEX badge rides the hex lens (toggled on in serial-tx-crlf).
                guard footer.probeHexBadgeVisible == pane.hexMode else {
                    throw ProbeFailure("HEX badge=\(footer.probeHexBadgeVisible) disagrees with hex lens=\(pane.hexMode)")
                }
                // Rendered-bitmap truth for the strip itself (§2.3 discipline).
                if let bmp = probeBitmap(pane) {
                    try assertRendered(bmp, region: footer.convert(footer.bounds, to: pane),
                                       what: "serial footer strip")
                }
                print("UIPROBE-SERIAL footer_present=true tx=\(footer.probeTxText) rx=\(footer.probeRxText) hex_badge=\(footer.probeHexBadgeVisible)")
            },
            onFailure: {
                print("UIPROBE-SERIAL footer_present=\(serialPane?.footerView != nil) model_tx=\(serialPane?.footerModel.txBytes ?? -1) model_rx=\(serialPane?.footerModel.rxBytes ?? -1) tx_label=\(serialPane?.footerView?.probeTxText ?? "-") rx_label=\(serialPane?.footerView?.probeRxText ?? "-")")
            }))
        // Baud change from the footer control applies termios on the LIVE fd
        // (the port never closes) — asserted by kernel readback through the
        // currentTermios test seam, then round-tripped home so the journal
        // leg's 115200-8N1 fixture settings stand.
        probe.add(ProbeStep(
            name: "serial-footer-baud-live", timeout: 8,
            action: {
                // Same NSMenuItem + action a human selection drives; only the
                // modal popUp is skipped (a probe cannot dismiss a tracking menu).
                serialPane?.footerView?.probeSelectBaud(9600)
            },
            condition: {
                guard let pane = serialPane, var t = pane.currentTermiosForProbe()
                else { return false }
                return cfgetispeed(&t) == 9600 && cfgetospeed(&t) == 9600
            },
            assert: {
                guard let pane = serialPane, let footer = pane.footerView else {
                    throw ProbeFailure("serial pane lost (baud leg)")
                }
                guard pane.isConnected else {
                    throw ProbeFailure("baud change closed the port — must apply live")
                }
                guard pane.setup.settings.baud == 9600,
                      footer.probeBaudTitle == "9600",
                      pane.paneTitle.contains("@ 9600") else {
                    throw ProbeFailure("baud did not propagate (settings=\(pane.setup.settings.compactString) footer=\(footer.probeBaudTitle) title=\(pane.paneTitle))")
                }
                print("UIPROBE-SERIAL baud_live_applied=true termios_ispeed=9600 footer_baud=\(footer.probeBaudTitle) still_connected=true")
                // Round-trip home (also proves a second live apply).
                footer.probeSelectBaud(115200)
                guard var t = pane.currentTermiosForProbe(),
                      cfgetispeed(&t) == 115200, pane.setup.settings.baud == 115200 else {
                    throw ProbeFailure("return to 115200 did not land on the fd")
                }
            },
            onFailure: {
                var speed: speed_t = 0
                if var t = serialPane?.currentTermiosForProbe() { speed = cfgetispeed(&t) }
                print("UIPROBE-SERIAL baud_live_applied=false termios_ispeed=\(speed) settings=\(serialPane?.setup.settings.compactString ?? "-") connected=\(serialPane?.isConnected == true)")
            }))
        // The other half of "applies live": the SAME fd keeps streaming
        // after the termios round-trip — RX written after the baud changes
        // must land in the pane through the original read pump. The pane is
        // in the HEX lens here (serial-tx-crlf switched it on), so the
        // marker is a 4-byte run written 4x — like the deadbeef pattern, at
        // least one run renders intact across any hex line wrap.
        probe.add(ProbeStep(
            name: "serial-baud-stream-after", timeout: 8,
            action: {
                let bytes: [UInt8] = [0xfa, 0xce, 0xb0, 0x0c, 0xfa, 0xce, 0xb0, 0x0c,
                                      0xfa, 0xce, 0xb0, 0x0c, 0xfa, 0xce, 0xb0, 0x0c]
                _ = bytes.withUnsafeBytes { write(serialMasterFD, $0.baseAddress, $0.count) }
            },
            condition: {
                serialPane?.scrollbackText(maxLines: 300).contains("fa ce b0 0c") == true
            },
            assert: {
                guard serialPane?.isConnected == true else {
                    throw ProbeFailure("pane not connected after the live baud round-trip")
                }
                print("UIPROBE-SERIAL post_baud_rx_streams=true")
            },
            onFailure: {
                print("UIPROBE-SERIAL post_baud_rx_streams=false connected=\(serialPane?.isConnected == true) tail=\(serialPane?.scrollbackText(maxLines: 100).suffix(200) ?? "")")
            }))
        // DTR/RTS chips: filled = asserted, click toggles — driven through
        // the REAL chip button action (gesture fidelity). Ptys ENOTTY every
        // modem-line ioctl, so the pane's stub seam stands in for the fd;
        // the gesture path footer → pane → line state is what's under test.
        probe.add(ProbeStep(
            name: "serial-footer-dtr-chip", timeout: 8,
            action: {
                guard let pane = serialPane else { probeFail("serial pane lost (dtr leg)") }
                pane.probeModemLinesStub = SerialModemLines(dtr: false, rts: true,
                                                            cts: false, carrierDetect: false)
                pane.refreshFooter()
                pane.footerView?.dtrChip.performClick(nil)
            },
            condition: {
                serialPane?.probeModemLinesStub?.dtr == true
                    && serialPane?.footerView?.dtrChip.isFilled == true
            },
            assert: {
                guard let pane = serialPane, let footer = pane.footerView else {
                    throw ProbeFailure("serial pane lost (dtr leg)")
                }
                // RTS chip mirrors its line too (stubbed asserted).
                guard footer.rtsChip.isFilled else {
                    throw ProbeFailure("RTS chip not filled while the line is asserted")
                }
                // Second toggle through the same gesture: chip empties.
                footer.dtrChip.performClick(nil)
                guard pane.probeModemLinesStub?.dtr == false, !footer.dtrChip.isFilled else {
                    throw ProbeFailure("DTR chip did not reflect the toggle back off")
                }
                // The footer never steals first responder from the terminal.
                if let fr = pane.window?.firstResponder as? NSView,
                   fr.isDescendant(of: footer) {
                    throw ProbeFailure("footer control took first responder: \(fr)")
                }
                pane.probeModemLinesStub = nil
                pane.refreshFooter()
                print("UIPROBE-SERIAL dtr_chip_reflects=true rts_chip_filled_when_asserted=true footer_never_steals_focus=true")
            },
            onFailure: {
                print("UIPROBE-SERIAL dtr_chip_reflects=false stub_dtr=\(serialPane?.probeModemLinesStub?.dtr == true) chip_filled=\(serialPane?.footerView?.dtrChip.isFilled == true)")
            }))
        probe.add(ProbeStep(
            name: "serial-hex-echo", timeout: 10,
            condition: {
                guard let text = serialPane?.scrollbackText(maxLines: 200) else { return false }
                return text.contains("de ad be ef") && text.contains("hex view on")
                    && text.contains("echo-on-test")
            },
            assert: { [self] in
                print("UIPROBE-SERIAL hex_lens=true echo_on_rendered=true")
                // Journal the pane (2 s poll may not have ticked): poll+flush.
                memory?.pollNow()
                memory?.flushSync()
                var journaled = false
                for window in memory?.store.loadState() ?? [] {
                    for tab in window.tabs {
                        for (_, paneRestore) in tab.panes {
                            if let snap = paneRestore.snapshot, snap.adapter == SerialAdapter.name,
                               snap.adapterState[SerialAdapter.settingsKey] == "115200-8N1",
                               snap.adapterState[SerialAdapter.pathKey]?.isEmpty == false {
                                journaled = true
                            }
                        }
                    }
                }
                print("UIPROBE-SERIAL adapter_journaled=\(journaled)")
                guard journaled else { throw ProbeFailure("serial adapter_state not journaled") }
                // "Unplug": closing the pty master REVOKES the slave; the
                // banner arrives via the 0.5 s liveness probe.
                _ = Darwin.close(serialMasterFD)
            },
            onFailure: {
                let text = serialPane?.scrollbackText(maxLines: 200) ?? ""
                print("UIPROBE-SERIAL hex/echo tail=\(text.suffix(300))")
            }))
        probe.add(ProbeStep(
            name: "serial-unplug-banner", timeout: 8,
            condition: {
                guard let pane = serialPane else { return false }
                return pane.scrollbackText(maxLines: 200)
                    .contains("device disconnected — will reconnect when it returns")
                    && !pane.isConnected
            },
            assert: {
                // Footer dot: unplug arms auto-reconnect — orange, driven by
                // the same liveness/hotplug machinery as the banner.
                guard serialPane?.footerView?.currentLinkState == .reconnecting else {
                    throw ProbeFailure("footer dot not reconnecting-orange after unplug (state=\(String(describing: serialPane?.footerView?.currentLinkState)))")
                }
                print("UIPROBE-SERIAL disconnect_banner=true still_connected=false footer_state=reconnecting")
                // Composited footer evidence (visible pass only): the orange
                // reconnecting dot as the founder sees it.
                probeCompositedShot(serialPane?.window, name: "serial-footer-reconnecting")
            },
            onFailure: {
                let text = serialPane?.scrollbackText(maxLines: 200) ?? ""
                print("UIPROBE-SERIAL disconnect_banner=false still_connected=\(serialPane?.isConnected == true) tail=\(text.suffix(200))")
            }))
        // Reconnect keeps the lifetime counters: the model lives on the PANE,
        // and every reconnect path (hotplug return, ⌘R) funnels through
        // connect() — driven here for real against a second pty standing in
        // for the returned device (the revoked slave path cannot come back;
        // probeRebindPath mirrors hotplugAttached's own /dev-renumber
        // rebinding). RX after the reconnect must ACCUMULATE on the old
        // totals, not restart them.
        var reconnectTxBefore = -1
        var reconnectRxBefore = -1
        probe.add(ProbeStep(
            name: "serial-reconnect-keeps-counters", timeout: 10,
            action: {
                guard let pane = serialPane else { probeFail("reconnect leg: pane lost") }
                reconnectTxBefore = pane.footerModel.txBytes
                reconnectRxBefore = pane.footerModel.rxBytes
                guard reconnectTxBefore > 0, reconnectRxBefore > 0 else {
                    probeFail("reconnect leg: counters not primed (tx=\(reconnectTxBefore) rx=\(reconnectRxBefore))")
                }
                let master = posix_openpt(O_RDWR | O_NOCTTY)
                guard master >= 0, grantpt(master) == 0, unlockpt(master) == 0,
                      let slaveC = ptsname(master),
                      case let slavePath = String(cString: slaveC), !slavePath.isEmpty else {
                    probeFail("reconnect leg: second pty pair")
                }
                var t = termios()
                tcgetattr(master, &t)
                cfmakeraw(&t)
                tcsetattr(master, TCSANOW, &t)
                _ = fcntl(master, F_SETFL, O_NONBLOCK)
                serialMasterFD = master
                serialSlavePath = slavePath
                pane.probeRebindPath(slavePath)
                do { try pane.connect() } catch {
                    probeFail("reconnect leg: connect() failed (\(error))")
                }
                // Hex lens is still on: a 4-byte run written 4x, as above.
                let bytes: [UInt8] = [0xca, 0xfe, 0xf0, 0x0d, 0xca, 0xfe, 0xf0, 0x0d,
                                      0xca, 0xfe, 0xf0, 0x0d, 0xca, 0xfe, 0xf0, 0x0d]
                _ = bytes.withUnsafeBytes { write(master, $0.baseAddress, $0.count) }
            },
            condition: {
                guard let pane = serialPane else { return false }
                return pane.footerModel.rxBytes > reconnectRxBefore
                    && pane.scrollbackText(maxLines: 300).contains("ca fe f0 0d")
            },
            assert: {
                guard let pane = serialPane, let footer = pane.footerView else {
                    throw ProbeFailure("reconnect leg: pane/footer lost")
                }
                guard pane.isConnected, footer.currentLinkState == .connected else {
                    throw ProbeFailure("reconnect did not land connected-green (connected=\(pane.isConnected))")
                }
                // ACCUMULATED, not reset: TX untouched by the reconnect, RX
                // strictly above its pre-unplug total.
                guard pane.footerModel.txBytes == reconnectTxBefore else {
                    throw ProbeFailure("reconnect changed the TX total (\(reconnectTxBefore) -> \(pane.footerModel.txBytes))")
                }
                guard pane.footerModel.rxBytes >= reconnectRxBefore + 16 else {
                    throw ProbeFailure("reconnect reset the RX total (\(reconnectRxBefore) -> \(pane.footerModel.rxBytes))")
                }
                print("UIPROBE-SERIAL reconnect_keeps_counters=true tx=\(pane.footerModel.txBytes) rx_before=\(reconnectRxBefore) rx_after=\(pane.footerModel.rxBytes)")
            },
            onFailure: {
                print("UIPROBE-SERIAL reconnect_keeps_counters=false connected=\(serialPane?.isConnected == true) tx=\(serialPane?.footerModel.txBytes ?? -1) rx=\(serialPane?.footerModel.rxBytes ?? -1) before_tx=\(reconnectTxBefore) before_rx=\(reconnectRxBefore)")
            }))
        // ------------------------------------------------------------------
        // Disconnect/connect stage (founder: "opened it at the wrong baud but
        // no way to close it and reopen with the right baud" — and RELEASE
        // the port so esptool/avrdude can flash, then reconnect, keeping
        // pane + scrollback + counters).
        //
        // USER disconnect through the REAL footer dot button action. The
        // money assertion: after the release the PROBE ITSELF open(2)s the
        // pty path — success means the port is genuinely free for a flasher.
        var disconnectTxBefore = -1
        var disconnectRxBefore = -1
        probe.add(ProbeStep(
            name: "serial-user-disconnect-releases-port", timeout: 8,
            action: {
                guard let pane = serialPane, let footer = pane.footerView else {
                    probeFail("disconnect leg: pane/footer lost")
                }
                disconnectTxBefore = pane.footerModel.txBytes
                disconnectRxBefore = pane.footerModel.rxBytes
                guard pane.isConnected else { probeFail("disconnect leg: not connected") }
                footer.dotButton.performClick(nil)  // the dot IS the toggle
            },
            condition: {
                guard let pane = serialPane else { return false }
                return !pane.isConnected
                    && pane.footerView?.currentLinkState == .userDisconnected
                    && pane.scrollbackText(maxLines: 200).contains("memterm: port released")
            },
            assert: {
                guard let pane = serialPane, let footer = pane.footerView else {
                    throw ProbeFailure("disconnect leg: pane/footer lost")
                }
                // MONEY: the fd is really closed — the probe can open the
                // node itself (what esptool/avrdude will do).
                let freeFD = Darwin.open(serialSlavePath, O_RDWR | O_NOCTTY | O_NONBLOCK)
                guard freeFD >= 0 else {
                    throw ProbeFailure("user disconnect did not release \(serialSlavePath) (errno=\(errno))")
                }
                _ = Darwin.close(freeFD)
                // No fd on the pane either (the termios seam answers nil).
                guard pane.currentTermiosForProbe() == nil else {
                    throw ProbeFailure("pane still holds a live fd after user disconnect")
                }
                // Dot flipped to the hollow connect affordance; tooltip
                // states the ACTION, distinct from the orange reconnect arm.
                guard footer.probeDotTitle == "○",
                      footer.probeDotTooltip == "Disconnected — click to connect" else {
                    throw ProbeFailure("footer dot did not flip to ○/connect (title=\(footer.probeDotTitle) tip=\(footer.probeDotTooltip))")
                }
                // Disconnect ≠ close: counters and scrollback stay.
                guard pane.footerModel.txBytes == disconnectTxBefore,
                      pane.footerModel.rxBytes == disconnectRxBefore else {
                    throw ProbeFailure("user disconnect touched the lifetime counters (tx \(disconnectTxBefore)->\(pane.footerModel.txBytes) rx \(disconnectRxBefore)->\(pane.footerModel.rxBytes))")
                }
                guard pane.scrollbackText(maxLines: 300).contains("ca fe f0 0d") else {
                    throw ProbeFailure("user disconnect lost the scrollback")
                }
                // Context-menu toggle title flipped with state.
                let titles = serialSubmenuTitles()
                guard titles.contains("Connect"), !titles.contains("Disconnect") else {
                    throw ProbeFailure("Serial submenu did not flip to Connect (items=\(titles))")
                }
                print("UIPROBE-SERIAL user_disconnect_released=true probe_reopened_path=true dot=\(footer.probeDotTitle) menu_connect=true")
                // Composited footer evidence: the hollow ○ deliberate-release
                // state, distinct from the orange reconnecting arm.
                probeCompositedShot(pane.window, name: "serial-footer-user-disconnected")
            },
            onFailure: {
                print("UIPROBE-SERIAL user_disconnect_released=false connected=\(serialPane?.isConnected == true) footer_state=\(String(describing: serialPane?.footerView?.currentLinkState)) tail=\(serialPane?.scrollbackText(maxLines: 100).suffix(200) ?? "")")
            }))
        // Hotplug suppression: a simulated device return through the EXACT
        // hotplug entry point must NOT auto-reopen a user-released port
        // (contrast with serial-unplug-banner/reconnect legs, where the
        // device-VANISHED arm keeps the tio-style auto-reopen).
        probe.add(ProbeStep(
            name: "serial-user-disconnect-suppresses-hotplug", timeout: 8,
            action: {
                guard let pane = serialPane else { probeFail("suppress leg: pane lost") }
                // Identity matches (path fallback) — the only gate that may
                // refuse this reopen is the userDisconnected state itself.
                pane.hotplugAttached([SerialPortInfo(path: pane.setup.path)])
            },
            condition: {
                serialPane?.isConnected == false
                    && serialPane?.footerView?.currentLinkState == .userDisconnected
            },
            assert: {
                guard let pane = serialPane else { throw ProbeFailure("suppress leg: pane lost") }
                guard pane.currentTermiosForProbe() == nil else {
                    throw ProbeFailure("hotplug return reopened a user-released port")
                }
                print("UIPROBE-SERIAL user_disconnect_hotplug_suppressed=true still_released=true")
            },
            onFailure: {
                print("UIPROBE-SERIAL user_disconnect_hotplug_suppressed=false connected=\(serialPane?.isConnected == true)")
            }))
        // Pending settings while disconnected: a footer baud click updates
        // the NEXT-open settings (the wrong-baud fix path) and the footer
        // summary reflects them — with no fd to apply anything to.
        probe.add(ProbeStep(
            name: "serial-disconnected-baud-pending", timeout: 8,
            action: {
                serialPane?.footerView?.probeSelectBaud(57600)
            },
            condition: {
                serialPane?.setup.settings.baud == 57600
                    && serialPane?.footerView?.probeBaudTitle == "57600"
            },
            assert: {
                guard let pane = serialPane else { throw ProbeFailure("pending-baud leg: pane lost") }
                guard !pane.isConnected, pane.currentTermiosForProbe() == nil else {
                    throw ProbeFailure("a disconnected baud click opened the port")
                }
                guard pane.paneTitle.contains("@ 57600") else {
                    throw ProbeFailure("pending baud not reflected in the title (\(pane.paneTitle))")
                }
                print("UIPROBE-SERIAL pending_baud_while_disconnected=true footer_baud=57600 still_released=true")
            },
            onFailure: {
                print("UIPROBE-SERIAL pending_baud_while_disconnected=false settings=\(serialPane?.setup.settings.compactString ?? "-") footer=\(serialPane?.footerView?.probeBaudTitle ?? "-")")
            }))
        // Connect through the same dot toggle: reopens with the CURRENT
        // (edited-while-disconnected) settings, banner names them, traffic
        // and counters RESUME on the old totals.
        var connectRxBefore = -1
        probe.add(ProbeStep(
            name: "serial-connect-restores-traffic", timeout: 10,
            action: {
                guard let pane = serialPane, let footer = pane.footerView else {
                    probeFail("connect leg: pane/footer lost")
                }
                connectRxBefore = pane.footerModel.rxBytes
                footer.dotButton.performClick(nil)  // toggle: now Connect
                guard pane.isConnected else {
                    probeFail("connect gesture did not reopen \(pane.setup.path)")
                }
                // Loopback across the fresh open (hex lens still on): a
                // 4-byte run written 4x, at least one renders intact.
                let bytes: [UInt8] = [0xf0, 0x0d, 0xab, 0x1e, 0xf0, 0x0d, 0xab, 0x1e,
                                      0xf0, 0x0d, 0xab, 0x1e, 0xf0, 0x0d, 0xab, 0x1e]
                _ = bytes.withUnsafeBytes { write(serialMasterFD, $0.baseAddress, $0.count) }
            },
            condition: {
                guard let pane = serialPane else { return false }
                return pane.isConnected
                    && pane.footerModel.rxBytes >= connectRxBefore + 16
                    && pane.scrollbackText(maxLines: 300).contains("f0 0d ab 1e")
            },
            assert: {
                guard let pane = serialPane, let footer = pane.footerView else {
                    throw ProbeFailure("connect leg: pane/footer lost")
                }
                // Banner names the CURRENT settings — proof the reopen used
                // the pending 57600 edited while the port was released.
                guard pane.scrollbackText(maxLines: 300).contains("memterm: connected @ 57600-8N1") else {
                    throw ProbeFailure("connect banner missing/wrong settings")
                }
                guard var t = pane.currentTermiosForProbe(),
                      cfgetispeed(&t) == 57600, cfgetospeed(&t) == 57600 else {
                    throw ProbeFailure("reopen did not apply the pending 57600 to the fd")
                }
                // Counters RESUMED, not reset: TX untouched since before the
                // release, RX accumulated past its pre-release total.
                guard pane.footerModel.txBytes == disconnectTxBefore,
                      pane.footerModel.rxBytes >= disconnectRxBefore + 16 else {
                    throw ProbeFailure("connect reset the counters (tx=\(pane.footerModel.txBytes) want \(disconnectTxBefore); rx=\(pane.footerModel.rxBytes) want >= \(disconnectRxBefore + 16))")
                }
                // Dot + tooltip + menu title flipped back.
                guard footer.currentLinkState == .connected,
                      footer.probeDotTitle == "●",
                      footer.probeDotTooltip == "Connected — click to disconnect" else {
                    throw ProbeFailure("footer dot did not flip back to ●/disconnect (title=\(footer.probeDotTitle) tip=\(footer.probeDotTooltip))")
                }
                let titles = serialSubmenuTitles()
                guard titles.contains("Disconnect"), !titles.contains("Connect") else {
                    throw ProbeFailure("Serial submenu did not flip to Disconnect (items=\(titles))")
                }
                print("UIPROBE-SERIAL connect_restores_traffic=true reopened_baud=57600 rx_before=\(connectRxBefore) rx_after=\(pane.footerModel.rxBytes) dot=\(footer.probeDotTitle)")
                // Composited footer evidence: the green connected dot.
                probeCompositedShot(pane.window, name: "serial-footer-connected")
                // Round-trip home so later legs meet the fixture settings.
                footer.probeSelectBaud(115200)
                guard var back = pane.currentTermiosForProbe(),
                      cfgetispeed(&back) == 115200 else {
                    throw ProbeFailure("return to 115200 did not land on the fd")
                }
            },
            onFailure: {
                print("UIPROBE-SERIAL connect_restores_traffic=false connected=\(serialPane?.isConnected == true) rx=\(serialPane?.footerModel.rxBytes ?? -1) before=\(connectRxBefore) tail=\(serialPane?.scrollbackText(maxLines: 100).suffix(300) ?? "")")
            }))
        // A user must be able to CANCEL the device-vanished auto-reopen arm
        // (the machine's userDisconnect-from-reconnectingAfterLoss): when a
        // flasher owns the device, its re-enumeration must not hand the port
        // back behind the user's back. First re-arm: unplug the live session
        // again (close the master → revoked slave → liveness disconnect).
        var cancelTxBefore = -1
        var cancelRxBefore = -1
        probe.add(ProbeStep(
            name: "serial-unplug-rearms", timeout: 8,
            action: {
                guard let pane = serialPane, pane.isConnected else {
                    probeFail("rearm leg: pane not connected")
                }
                cancelTxBefore = pane.footerModel.txBytes
                cancelRxBefore = pane.footerModel.rxBytes
                _ = Darwin.close(serialMasterFD)
            },
            condition: {
                serialPane?.isConnected == false
                    && serialPane?.footerView?.currentLinkState == .reconnecting
            },
            assert: {
                guard serialPane?.awaitingDeviceReturn == true else {
                    throw ProbeFailure("second unplug did not arm auto-reopen")
                }
                // The context menu offers the cancel while the arm stands.
                let titles = serialSubmenuTitles()
                guard titles.contains("Stop Auto-Reconnect") else {
                    throw ProbeFailure("Serial submenu missing Stop Auto-Reconnect while reconnecting (items=\(titles))")
                }
                print("UIPROBE-SERIAL unplug_rearms=true menu_offers_cancel=true")
            },
            onFailure: {
                print("UIPROBE-SERIAL unplug_rearms=false connected=\(serialPane?.isConnected == true) footer_state=\(String(describing: serialPane?.footerView?.currentLinkState))")
            }))
        // Cancel through the REAL menu item's target/action dispatch (gesture
        // fidelity): the arm drops to userDisconnected, and a simulated
        // device return through the exact hotplug entry point must NOT
        // reopen. Counters and scrollback untouched — cancel ≠ close.
        probe.add(ProbeStep(
            name: "serial-cancel-auto-reconnect", timeout: 8,
            action: {
                guard let pane = serialPane, let controller = serialController,
                      let submenu = controller.contextMenu(for: pane).items
                          .first(where: { $0.title == "Serial" })?.submenu,
                      let item = submenu.items
                          .first(where: { $0.title == "Stop Auto-Reconnect" }),
                      let action = item.action else {
                    probeFail("cancel leg: Stop Auto-Reconnect item missing")
                }
                NSApp.sendAction(action, to: item.target, from: item)
            },
            condition: {
                guard let pane = serialPane else { return false }
                return pane.footerView?.currentLinkState == .userDisconnected
                    && pane.scrollbackText(maxLines: 200)
                        .contains("memterm: auto-reconnect cancelled")
            },
            assert: {
                guard let pane = serialPane, let footer = pane.footerView else {
                    throw ProbeFailure("cancel leg: pane/footer lost")
                }
                // The suppressed hotplug return: same entry point, no reopen.
                pane.hotplugAttached([SerialPortInfo(path: pane.setup.path)])
                guard !pane.isConnected, pane.currentTermiosForProbe() == nil else {
                    throw ProbeFailure("hotplug return reopened after the cancel gesture")
                }
                guard footer.probeDotTitle == "○",
                      footer.probeDotTooltip == "Disconnected — click to connect" else {
                    throw ProbeFailure("cancel did not land the hollow-dot state (title=\(footer.probeDotTitle) tip=\(footer.probeDotTooltip))")
                }
                guard pane.footerModel.txBytes == cancelTxBefore,
                      pane.footerModel.rxBytes == cancelRxBefore else {
                    throw ProbeFailure("cancel touched the lifetime counters (tx \(cancelTxBefore)->\(pane.footerModel.txBytes) rx \(cancelRxBefore)->\(pane.footerModel.rxBytes))")
                }
                guard pane.scrollbackText(maxLines: 300).contains("f0 0d ab 1e") else {
                    throw ProbeFailure("cancel lost the scrollback")
                }
                let titles = serialSubmenuTitles()
                guard titles.contains("Connect"), !titles.contains("Stop Auto-Reconnect") else {
                    throw ProbeFailure("Serial submenu did not settle on Connect after cancel (items=\(titles))")
                }
                print("UIPROBE-SERIAL cancel_auto_reconnect=true hotplug_suppressed=true dot=\(footer.probeDotTitle)")
            },
            onFailure: {
                print("UIPROBE-SERIAL cancel_auto_reconnect=false connected=\(serialPane?.isConnected == true) footer_state=\(String(describing: serialPane?.footerView?.currentLinkState)) tail=\(serialPane?.scrollbackText(maxLines: 100).suffix(200) ?? "")")
            }))
        // Restore-offer: drives the EXACT per-tab restore path with a
        // journaled serial snapshot for an absent device. NOTE (TESTING.md
        // §2.4): this hand-built TabRestore fixture is legitimate here — it
        // is the CONSENT-GATE assertion (never auto-open on restore), not a
        // stand-in for restored-world gesture coverage, which now runs
        // through the real restoreWindows() pipeline in restored mode.
        var restoredSerialController: TerminalWindowController?
        probe.add(ProbeStep(
            name: "serial-restore-offer", timeout: 10,
            action: { [self] in
                let state = SerialAdapter.journalState(
                    path: "/dev/cu.memterm-probe-absent", identity: "usb:0000:0000:probe",
                    label: "probe-restore", settings: SerialSettings(),
                    txLineEnding: .crlf, localEcho: false)
                let snap = SnapshotRow(exe: "", argv: [], adapter: SerialAdapter.name,
                                       adapterState: state)
                let tab = TabRestore(title: "", tree: .pane("probe-serial-restore"),
                                     panes: ["probe-serial-restore":
                                                PaneRestore(cwd: nil, shell: nil, snapshot: snap)])
                let controller = TerminalWindowController(app: self,
                                                          workspaceId: activeWorkspaceId,
                                                          restoredTab: tab)
                registerController(controller)
                let host = makeHost(frame: nil)
                host.attach(controller, select: true)
                host.showWindow(nil)
                host.focusWindow()
                restoredSerialController = controller
            },
            condition: {
                guard let controller = restoredSerialController,
                      let pane = controller.allPanes().first as? SerialPaneView
                else { return false }
                return pane.scrollbackText(maxLines: 100)
                    .contains("was connected: memterm-probe-absent @ 115200-8N1 — press ⌘R to reconnect")
            },
            assert: { [self] in
                guard let controller = restoredSerialController,
                      let pane = controller.allPanes().first as? SerialPaneView else {
                    throw ProbeFailure("serial restore did not build a serial pane")
                }
                print("UIPROBE-SERIAL restore_offer=true auto_opened=\(pane.isConnected) pending=\(pane.pendingReconnectOffer)")
                guard !pane.isConnected, pane.pendingReconnectOffer else {
                    throw ProbeFailure("serial restore offer (consent gate)")
                }
                // Footer on the RESTORED pane: present, gray dot (waiting on
                // the ⌘R consent gesture — never auto-open).
                guard let footer = pane.footerView,
                      footer.currentLinkState == .disconnected else {
                    throw ProbeFailure("restored serial footer missing or not disconnected-gray (state=\(String(describing: pane.footerView?.currentLinkState)))")
                }
                print("UIPROBE-SERIAL restored_footer_present=true footer_state=disconnected")
                // ⌘R with the device absent: an honest line, no open.
                typeResumeCommand(nil)
            },
            onFailure: {
                let pane = restoredSerialController?.allPanes().first as? SerialPaneView
                print("UIPROBE-SERIAL restore_offer=false auto_opened=\(pane?.isConnected == true) pending=\(pane?.pendingReconnectOffer == true)")
            }))
        probe.add(ProbeStep(
            name: "serial-reconnect-absent", timeout: 8,
            condition: {
                guard let pane = restoredSerialController?.allPanes().first as? SerialPaneView
                else { return false }
                return pane.scrollbackText(maxLines: 100)
                    .contains("device not connected — memterm-probe-absent @ 115200-8N1")
                    && !pane.isConnected
            },
            assert: {
                print("UIPROBE-SERIAL reconnect_absent=true still_closed=true")
            },
            onFailure: {
                let pane = restoredSerialController?.allPanes().first as? SerialPaneView
                print("UIPROBE-SERIAL reconnect_absent=false still_closed=\(pane?.isConnected == false)")
            }))

        // Founder bug 2026-11-29: restore, don't use ⌘R, relaunch — the offer
        // was gone, and a folder that was unavailable at restore (external
        // drive not yet mounted) was replaced by its fallback for good. The
        // 2 s capture poll saw a bare shell and erased both. Drives the exact
        // per-tab restore path (hand-built TabRestore, as serial-restore-offer
        // does), runs the poll, and asserts the journal still holds the
        // offer and the saved folder — what the next launch restores from.
        var carryController: TerminalWindowController?
        weak var carryHost: WindowHostController?
        weak var carryPrevious: TerminalWindowController?
        let carryPaneId = "probe-restore-carry-\(UUID().uuidString.prefix(8))"
        let carrySession = UUID().uuidString.lowercased()
        let carryBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("memterm-probe-carry-\(UUID().uuidString.prefix(8))").path
        let carrySaved = carryBase + "/unmounted/project"
        func carryCleanup() {
            if let controller = carryController { controller.close() }
            if let host = carryHost, let previous = carryPrevious { host.select(previous) }
            try? FileManager.default.removeItem(atPath: carryBase)
        }
        probe.add(ProbeStep(
            name: "restore-offer-survives-relaunch", timeout: 10,
            action: { [self] in
                try? FileManager.default.createDirectory(atPath: carryBase,
                                                         withIntermediateDirectories: true)
                let snap = SnapshotRow(exe: "claude", argv: ["claude"], adapter: ClaudeAdapter.name,
                                       adapterState: ["sessionId": carrySession])
                let tab = TabRestore(title: "", tree: .pane(carryPaneId),
                                     panes: [carryPaneId: PaneRestore(cwd: carrySaved, shell: nil,
                                                                      snapshot: snap)])
                let controller = TerminalWindowController(app: self, workspaceId: activeWorkspaceId,
                                                          restoredTab: tab)
                registerController(controller)
                // A tab in an existing window: opening and closing a window of
                // its own here disturbed the later drop-down legs.
                guard let host = keyHost() ?? hosts.first else { return }
                carryHost = host
                carryPrevious = host.selectedTab
                host.attach(controller, select: true)
                carryController = controller
            },
            condition: {
                guard let pane = carryController?.allPanes().first,
                      let process = pane.process, process.running,
                      let cwd = ProcessInspector.cwd(of: process.shellPid) else { return false }
                return RestoredCarry.real(cwd) == RestoredCarry.real(carryBase)
            },
            assert: { [self] in
                guard let engine = memory, let controller = carryController,
                      let pane = controller.allPanes().first else {
                    throw ProbeFailure("restore-carry fixture tab missing")
                }
                let expected = "claude --resume \(carrySession)"
                guard pane.pendingResumeCommand == expected else {
                    throw ProbeFailure("restored offer not armed: \(pane.pendingResumeCommand ?? "nil")")
                }
                func journaled() -> PaneRestore? {
                    engine.store.loadState().flatMap(\.tabs).compactMap { $0.panes[carryPaneId] }.first
                }
                // Two capture polls with the shell idle at its prompt.
                engine.pollNow()
                engine.pollNow()
                engine.flushSync()
                let row = journaled()
                let snap = row?.snapshot
                let offer = snap.flatMap { Adapters.resumeOffer(for: $0, cwdUnavailable: true) }
                print("UIPROBE-RESTORE-CARRY adapter=\(snap?.adapter ?? "none") offer=\(offer?.command ?? "none") journaled_cwd=\(row?.cwd ?? "nil") live_cwd=\(pane.lastKnownCwd ?? "nil")")
                guard snap?.adapter == ClaudeAdapter.name,
                      snap?.adapterState["sessionId"] == carrySession,
                      offer?.command == expected else {
                    throw ProbeFailure("the restored claude offer was erased by the capture poll")
                }
                guard row?.cwd == carrySaved else {
                    throw ProbeFailure("the unavailable saved folder was replaced by the fallback")
                }
                // FR-57 (Codex review): Forget Pane must not be undone by the
                // next capture tick resurrecting the carried memory.
                engine.forgetPane(carryPaneId)
                engine.pollNow()
                engine.flushSync()
                let after = journaled()
                // A live non-agent job may legitimately be journaled here; what
                // must never come back is the carried claude record.
                let resurrected = after?.snapshot?.adapterState["sessionId"] == carrySession
                print("UIPROBE-RESTORE-CARRY-FORGET resurrected=\(resurrected) journaled_cwd=\(after?.cwd ?? "nil") pending=\(pane.pendingResumeCommand ?? "nil") live_snapshot=\(after?.snapshot?.exe ?? "none")")
                guard !resurrected, pane.pendingResumeCommand == nil,
                      after?.cwd != carrySaved else {
                    throw ProbeFailure("Forget Pane was undone by the next capture tick")
                }
            },
            onFailure: { carryCleanup() }))
        probe.add(ProbeStep(
            name: "restore-carry-cleanup", timeout: 5,
            action: { carryCleanup() },
            condition: { [self] in
                guard let controller = carryController else { return true }
                return !controllers.contains { $0 === controller }
            },
            assert: {}))

        // Codex review: an offer whose captured argv depends on the folder
        // (`ssh -F ./project.conf prod`) must not follow a cd — neither in the
        // journal (next launch) nor as this session's armed ⌘R command.
        var cdController: TerminalWindowController?
        weak var cdHost: WindowHostController?
        weak var cdPrevious: TerminalWindowController?
        let cdPaneId = "probe-restore-cd-\(UUID().uuidString.prefix(8))"
        let cdBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("memterm-probe-cd-\(UUID().uuidString.prefix(8))").path
        let cdAway = cdBase + "/elsewhere"
        let sshArgv = ["ssh", "-F", "./project.conf", "prod"]
        var cdSent = false
        func cdCleanup() {
            if let controller = cdController { controller.close() }
            if let host = cdHost, let previous = cdPrevious { host.select(previous) }
            try? FileManager.default.removeItem(atPath: cdBase)
        }
        probe.add(ProbeStep(
            name: "restore-offer-cwd-bound", timeout: 10,
            action: { [self] in
                try? FileManager.default.createDirectory(atPath: cdAway,
                                                         withIntermediateDirectories: true)
                let snap = SnapshotRow(exe: "ssh", argv: sshArgv, adapter: SSHAdapter.name,
                                       adapterState: [:])
                let tab = TabRestore(title: "", tree: .pane(cdPaneId),
                                     panes: [cdPaneId: PaneRestore(cwd: cdBase, shell: nil,
                                                                   snapshot: snap)])
                let controller = TerminalWindowController(app: self, workspaceId: activeWorkspaceId,
                                                          restoredTab: tab)
                registerController(controller)
                guard let host = keyHost() ?? hosts.first else { return }
                cdHost = host
                cdPrevious = host.selectedTab
                host.attach(controller, select: true)
                cdController = controller
            },
            condition: { [self] in
                guard let pane = cdController?.allPanes().first,
                      let process = pane.process, process.running,
                      let cwd = ProcessInspector.cwd(of: process.shellPid) else { return false }
                if RestoredCarry.real(cwd) == RestoredCarry.real(cdBase) {
                    // Armed and journaled before the cd; then hold the timer
                    // poll so only the ⌘R recheck can see the cd.
                    guard !cdSent, pane.pendingResumeCommand == "ssh -F ./project.conf prod" else { return false }
                    memory?.pollNow()
                    memory?.probeHoldTimerPoll = true
                    pane.send(txt: "cd \(cdAway)\r")
                    cdSent = true
                    return false
                }
                return RestoredCarry.real(cwd) == RestoredCarry.real(cdAway)
            },
            assert: { [self] in
                guard let engine = memory, let pane = cdController?.allPanes().first else {
                    throw ProbeFailure("restore-cd fixture tab missing")
                }
                // ⌘R right after the cd, with the timer poll held so only the
                // gesture's recheck can see it: nothing may be typed.
                let armedBefore = pane.pendingResumeCommand ?? "nil"
                let typed = typeResumeOffer(into: pane)
                engine.probeHoldTimerPoll = false
                print("UIPROBE-RESTORE-CD-GESTURE armed_before=\(armedBefore) typed=\(typed ?? "nothing") pending_after=\(pane.pendingResumeCommand ?? "nil")")
                guard armedBefore == "ssh -F ./project.conf prod" else {
                    throw ProbeFailure("the restored ssh offer was not armed when ⌘R was pressed")
                }
                guard typed == nil, pane.pendingResumeCommand == nil else {
                    throw ProbeFailure("⌘R after a cd typed or kept the old folder's offer")
                }
                engine.pollNow()
                engine.pollNow()
                engine.flushSync()
                let row = engine.store.loadState().flatMap(\.tabs).compactMap { $0.panes[cdPaneId] }.first
                let sshJournaled = row?.snapshot?.adapter == SSHAdapter.name
                print("UIPROBE-RESTORE-CD ssh_journaled=\(sshJournaled) pending=\(pane.pendingResumeCommand ?? "nil") journaled_cwd=\(row?.cwd ?? "nil") live_snapshot=\(row?.snapshot?.exe ?? "none")")
                guard !sshJournaled else {
                    throw ProbeFailure("a cwd-bound ssh offer was journaled after a cd")
                }
                guard pane.pendingResumeCommand == nil else {
                    throw ProbeFailure("the armed ⌘R command still targets the old folder after a cd")
                }
            },
            onFailure: { [self] in
                memory?.probeHoldTimerPoll = false
                cdCleanup()
            }))
        probe.add(ProbeStep(
            name: "restore-cd-cleanup", timeout: 5,
            action: { cdCleanup() },
            condition: { [self] in
                guard let controller = cdController else { return true }
                return !controllers.contains { $0 === controller }
            },
            assert: {}))
    }

    // MARK: - Claude browser extension legs (stage 3: the first kit consumer)
    //
    // Fixture ~/.claude world via the MEMTERM_CLAUDE_DIR core seam (under the
    // isolated MEMTERM_STATE_DIR — the founder's real ~/.claude is never
    // involved in these legs; the read-only real-data check lives in observe
    // mode as observe-claude-real). Every mutation+assertion pair runs inside
    // ONE synchronous assert block: MemoryEngine's 2 s poll re-derives
    // pane.lastClaudeSessionId from kernel truth and must never interleave
    // with a staged fixture value.

    private func addClaudeBrowserSteps(_ probe: ProbeRunner) {
        let attnId = "aaaa1111-attn-probe"   // live (our pid), jsonl quiet 120 s → needs input
        let workId = "bbbb2222-work-probe"   // live (pid 1), jsonl fresh → working
        let doneId = "cccc3333-done-probe"   // no registry entry → done
        let fixtureRoot = MemoryEngine.baseDir
            .appendingPathComponent("claude-probe-fixture", isDirectory: true)

        func browserBits() throws -> (ExtensionHostRuntime, ClaudeBrowserExtension) {
            guard let runtime = extensionRuntime,
                  let ext = runtime.compiledInExtension(
                      id: ClaudeBrowserExtension.extensionId) as? ClaudeBrowserExtension
            else { throw ProbeFailure("claude-browser extension not compiled in") }
            return (runtime, ext)
        }

        probe.addStateful(ProbeStep(
            name: "claude-fixtures",
            assert: {
                let fm = FileManager.default
                let projDirA = fixtureRoot.appendingPathComponent("projects/-tmp-probeA")
                let projDirB = fixtureRoot.appendingPathComponent("projects/-tmp-probeB")
                let sessionsDir = fixtureRoot.appendingPathComponent("sessions")
                for dir in [projDirA, projDirB, sessionsDir] {
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                }
                func writeJsonl(_ dir: URL, id: String, cwd: String, prompt: String,
                                mtime: Date?) throws {
                    let url = dir.appendingPathComponent("\(id).jsonl")
                    let lines = "{\"type\":\"system\",\"cwd\":\"\(cwd)\",\"version\":\"9.9.9\"}\n"
                        + "{\"type\":\"last-prompt\",\"lastPrompt\":\"\(prompt)\"}"
                    try lines.write(to: url, atomically: true, encoding: .utf8)
                    if let mtime {
                        try fm.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
                    }
                }
                try writeJsonl(projDirA, id: attnId, cwd: "/tmp/probeA",
                               prompt: "probe: needs input",
                               mtime: Date(timeIntervalSinceNow: -120))
                try writeJsonl(projDirA, id: workId, cwd: "/tmp/probeA",
                               prompt: "probe: working", mtime: nil)
                try writeJsonl(projDirB, id: doneId, cwd: "/tmp/probeB",
                               prompt: "probe: finished",
                               mtime: Date(timeIntervalSinceNow: -60))
                func writeRegistry(pid: Int32, sessionId: String) throws {
                    let record = "{\"pid\":\(pid),\"sessionId\":\"\(sessionId)\",\"cwd\":\"/tmp/probeA\",\"version\":\"9.9.9\"}"
                    try record.write(to: sessionsDir.appendingPathComponent("\(pid).json"),
                                     atomically: true, encoding: .utf8)
                }
                try writeRegistry(pid: ProcessInfo.processInfo.processIdentifier,
                                  sessionId: attnId)
                try writeRegistry(pid: 1, sessionId: workId)  // launchd: always alive
                setenv("MEMTERM_CLAUDE_DIR", fixtureRoot.path, 1)
                let scans = Adapters.claudeProjectScans()
                guard scans.map(\.slug) == ["-tmp-probeA", "-tmp-probeB"] else {
                    throw ProbeFailure("fixture scan mismatch: \(scans.map(\.slug))")
                }
                print("UIPROBE-CLAUDEFIXTURE root=\(fixtureRoot.path) projects=\(scans.count)")
            }))

        // Panel opens (⌘⇧C's Window-menu item exists), lists the fixture
        // sessions grouped by REAL cwd, newest first; search narrows; the
        // empty state names the looked-in path; the content renders pixels.
        probe.addStateful(ProbeStep(
            name: "claude-browser-panel", timeout: 10,
            assert: {
                let (runtime, ext) = try browserBits()
                guard let menuItem = NSApp.windowsMenu?.items
                    .first(where: { $0.title == "Claude Sessions" }),
                      menuItem.keyEquivalent == "c",
                      menuItem.keyEquivalentModifierMask == [.command, .shift] else {
                    throw ProbeFailure("Claude Sessions (⌘⇧C) missing from the Window menu")
                }
                runtime.showPanel(id: ClaudeBrowserExtension.panelId)
                guard let window = runtime.panelWindow(id: ClaudeBrowserExtension.panelId),
                      window.isVisible, let panel = ext.probePanel else {
                    throw ProbeFailure("claude sessions panel did not open")
                }
                ext.refreshNow()
                window.layoutIfNeeded()
                let rows = panel.probeVisibleRows()
                let expected = ["project:/tmp/probeA",
                                "session:\(workId)", "session:\(attnId)",
                                "project:/tmp/probeB", "session:\(doneId)"]
                guard rows == expected else {
                    throw ProbeFailure("panel rows mismatch: \(rows) expected \(expected)")
                }
                panel.probeSetSearch("probeB")
                guard panel.probeVisibleRows() ==
                    ["project:/tmp/probeB", "session:\(doneId)"] else {
                    throw ProbeFailure("search 'probeB' did not narrow to project B: \(panel.probeVisibleRows())")
                }
                panel.probeSetSearch("zzz-no-such-session")
                let empty = panel.probeEmptyState()
                guard empty.visible, empty.path.contains("claude-probe-fixture") else {
                    throw ProbeFailure("empty state absent or missing the looked-in path: \(empty)")
                }
                panel.probeSetSearch("")
                guard panel.probeVisibleRows() == expected,
                      panel.probeEmptyState().visible == false else {
                    throw ProbeFailure("clearing the search did not restore the full list")
                }
                // Rendered half (§2.3): the panel content actually paints.
                guard let bmp = probeBitmap(panel.view) else {
                    throw ProbeFailure("panel view yielded no bitmap")
                }
                try assertRendered(bmp, region: panel.view.bounds, what: "claude panel")
                probeCompositedShot(window, name: "claude-browser-panel")
                print("UIPROBE-CLAUDEPANEL rows=\(rows.count) search_ok=true empty_state_ok=true rendered_ok=true")
            }))

        // Resume flow: openTab + stageResume — the consent-gated offer line
        // appears feed()-only in the NEW tab with the exact --resume id;
        // FR-36 claims dedupe downgrades a second stage of the same UUID to
        // an honest `claude --continue`; an invalid id can never stage.
        probe.addStateful(ProbeStep(
            name: "claude-browser-resume", timeout: 10,
            assert: { [self] in
                let (runtime, ext) = try browserBits()
                guard let panel = ext.probePanel else {
                    throw ProbeFailure("panel not built (resume leg)")
                }
                let before = Set(controllers.map(\.tabId))
                guard panel.probeSelectSession(id: doneId) else {
                    throw ProbeFailure("could not select fixture session \(doneId) (visible rows: \(panel.probeVisibleRows()))")
                }
                guard panel.probeResumeSelected() else {
                    throw ProbeFailure("resume action failed to stage")
                }
                guard let fresh = controllers.first(where: { !before.contains($0.tabId) }),
                      let pane = fresh.currentPane() else {
                    throw ProbeFailure("resume did not open a new tab with a pane")
                }
                let expectedCommand = "claude --resume \(doneId)"
                guard pane.pendingResumeCommand == expectedCommand else {
                    throw ProbeFailure("pendingResumeCommand=\(pane.pendingResumeCommand ?? "nil") expected \(expectedCommand)")
                }
                // feed()-only: the offer line is IN the buffer, the command
                // armed behind ⌘R (FR-29) — the pty received nothing.
                let text = pane.scrollbackText(maxLines: 200)
                guard text.contains("press ⌘R to type: \(expectedCommand)") else {
                    throw ProbeFailure("consent-gated offer line missing from the new tab's buffer")
                }
                // FR-36: the UUID is claimed by the fresh pane now — staging
                // it again on another tab downgrades honestly.
                guard let other = controllers.first(where: { c in
                    c.tabId != fresh.tabId && c.currentPane() != nil
                        && !(c.currentPane() is SerialPaneView)
                }), let otherPane = other.currentPane() else {
                    throw ProbeFailure("no second tab for the claims-dedupe half")
                }
                let savedPending = otherPane.pendingResumeCommand
                guard runtime.host.workspace.stageResume(
                    ClaudeSessionID(raw: doneId), TabRef(tabId: other.tabId)) else {
                    throw ProbeFailure("second stageResume refused instead of downgrading")
                }
                guard otherPane.pendingResumeCommand == "claude --continue" else {
                    throw ProbeFailure("claims dedupe did not downgrade to --continue: \(otherPane.pendingResumeCommand ?? "nil")")
                }
                // Validity/denylist gate intact: garbage can never stage.
                guard !runtime.host.workspace.stageResume(
                    ClaudeSessionID(raw: "bad;$(rm -rf ~)"), TabRef(tabId: other.tabId)) else {
                    throw ProbeFailure("stageResume accepted an invalid session id")
                }
                otherPane.pendingResumeCommand = savedPending
                print("UIPROBE-CLAUDERESUME new_tab=\(fresh.tabId.prefix(8)) offer_feed_only=true resume_id_ok=true dedupe_downgrade=true invalid_refused=true")
            }))

        // Badges: working / needs-input / done from the core-side parser,
        // through the kit's tabSessions + setBadge into the EXISTING
        // activity-indicator slot (spinner / unseen dot / clear).
        probe.addStateful(ProbeStep(
            name: "claude-browser-badges", timeout: 10,
            assert: { [self] in
                let (_, ext) = try browserBits()
                guard let controller = controllers.first(where: { c in
                    c.currentPane() != nil && !(c.currentPane() is SerialPaneView)
                }), let pane = controller.currentPane() else {
                    throw ProbeFailure("no shell pane for the badge leg")
                }
                let savedCwd = pane.lastKnownCwd
                defer {
                    pane.lastClaudeSessionId = nil
                    pane.lastKnownCwd = savedCwd
                    ext.refreshNow()
                }
                pane.lastKnownCwd = "/tmp/probeA"  // slug-joins to -tmp-probeA
                pane.lastClaudeSessionId = attnId
                ext.refreshNow()
                let attn = controller.extensionBadgeForProbe()
                pane.lastClaudeSessionId = workId
                ext.refreshNow()
                let work = controller.extensionBadgeForProbe()
                pane.lastKnownCwd = "/tmp/probeB"
                pane.lastClaudeSessionId = doneId
                ext.refreshNow()
                let done = controller.extensionBadgeForProbe()
                pane.lastClaudeSessionId = nil
                ext.refreshNow()
                let cleared = controller.extensionBadgeForProbe()
                print("UIPROBE-CLAUDEBADGE attn=\(attn) work=\(work) done=\(done) cleared=\(cleared)")
                guard attn == .unseen, work == .active, done == .idle, cleared == .idle else {
                    throw ProbeFailure("badge states wrong: attn=\(attn) work=\(work) done=\(done) cleared=\(cleared) (want unseen/active/idle/idle)")
                }
            }))

        // Codex review 2026-12-27 §3: the closed panel stays alive, and used
        // to rebuild every project on every ~/.claude change while nobody
        // could see it. Closed, a change only marks it stale; reopened, it
        // shows the change.
        probe.addStateful(ProbeStep(
            name: "claude-browser-reopen-fresh", timeout: 10,
            assert: {
                let (runtime, ext) = try browserBits()
                guard let window = runtime.panelWindow(id: ClaudeBrowserExtension.panelId),
                      let panel = ext.probePanel else {
                    throw ProbeFailure("panel not built (reopen leg)")
                }
                let lateId = "dddd4444-late-probe"
                let late = fixtureRoot.appendingPathComponent("projects/-tmp-probeB/\(lateId).jsonl")
                defer {
                    try? FileManager.default.removeItem(at: late)
                    if !window.isVisible { runtime.showPanel(id: ClaudeBrowserExtension.panelId) }
                    ext.refreshNow()
                }
                window.close()
                guard !window.isVisible else { throw ProbeFailure("the panel did not close") }
                let before = panel.probeRebuildState().count
                try ("{\"type\":\"system\",\"cwd\":\"/tmp/probeB\",\"version\":\"9.9.9\"}\n"
                     + "{\"type\":\"last-prompt\",\"lastPrompt\":\"probe: late\"}")
                    .write(to: late, atomically: true, encoding: .utf8)
                ext.refreshNow()
                let hidden = panel.probeRebuildState()
                let hiddenHasLate = panel.probeVisibleRows().contains("session:\(lateId)")
                runtime.showPanel(id: ClaudeBrowserExtension.panelId)
                window.layoutIfNeeded()
                let shown = panel.probeRebuildState()
                let shownHasLate = panel.probeVisibleRows().contains("session:\(lateId)")
                print("UIPROBE-CLAUDEREOPEN hidden_rebuilds=\(hidden.count - before) hidden_stale=\(hidden.stale) reopen_rebuilds=\(shown.count - hidden.count) reopened_fresh=\(shownHasLate)")
                guard hidden.count == before, hidden.stale, !hiddenHasLate else {
                    throw ProbeFailure("the closed panel rebuilt on a change: rebuilds=\(hidden.count - before) stale=\(hidden.stale) late_listed=\(hiddenHasLate)")
                }
                guard window.isVisible, shown.count == hidden.count + 1, !shown.stale, shownHasLate else {
                    throw ProbeFailure("the reopened panel is not fresh: visible=\(window.isVisible) rebuilds=\(shown.count - hidden.count) stale=\(shown.stale) late_listed=\(shownHasLate) rows=\(panel.probeVisibleRows())")
                }
            }))
    }

    // MARK: - Remote end-to-end (Task 12): a real local relay + a headless
    // Swift device client (RemoteProbeClient) driving the actual RemoteHost
    // over the actual wire protocol — nothing here is mocked. Skips loudly
    // (never a pass) when node or the built relay isn't available, so a
    // machine without Node still gets a green run rather than a false one.

    // MARK: - Agent status legs (FR-61 / FR-62)
    //
    // A stand-in agent: a symlink named `claude` to /bin/sleep sits in the
    // foreground of one tab (argv[0] ends in /claude — all detection reads),
    // and the leg paints Claude Code's screens straight into that pane with
    // feed(text:), the way the real TUI would draw them. MEMTERM_CLAUDE_DIR
    // points at an empty fixture so the adapter never reads a real ~/.claude.
    // Alerts land in the RecordingAgentAlertSink (no banners, sounds or Dock
    // badge in probe runs). The leg runs in a workspace of its own, forgotten
    // at the end, so nothing it creates reaches the journal of later legs.

    private func addAgentStatusSteps(_ probe: ProbeRunner) {
        final class AgentProbe {
            var workspaceId: String?
            var returnTo: String?
            var home: TerminalWindowController?
            var agentTab: TerminalWindowController?
            var savedClaudeDir: String?
            var base: URL?
            var alertsBefore = 0
        }
        let state = AgentProbe()

        func agentPane() -> PaneView? { state.agentTab?.allPanes().first }
        func badge() -> AgentBadge {
            agentPane().map { self.agentStatus.badge(forPane: $0.paneId) } ?? .none
        }
        func sink() -> RecordingAgentAlertSink? { self.agentStatus.sink as? RecordingAgentAlertSink }
        func strip() -> TabStripView? { state.agentTab?.host?.tabStrip }
        func chip() -> WorkspaceChipView? {
            guard let id = state.workspaceId else { return nil }
            return state.agentTab?.host?.workspaceBar?.probeChipView(id)
        }
        func show(_ lines: [String], title: String? = nil) {
            guard let pane = agentPane() else { return }
            if let title { pane.feed(text: "\u{1b}]0;\(title)\u{07}") }
            pane.feed(text: "\u{1b}[2J\u{1b}[H" + lines.joined(separator: "\r\n"))
        }
        func diagnostics(_ tag: String) {
            let pane = agentPane()
            let shown = state.agentTab.flatMap { strip()?.probeAgentBadge(of: $0.tabId) }
            let looking = state.agentTab.map { self.agentStatus.isLooking($0) } ?? false
            let tail = pane?.liveScreenText().split(separator: "\n").suffix(6).map(String.init) ?? []
            print("UIPROBE-AGENT \(tag) kind=\(pane?.agentKind?.rawValue ?? "nil") badge=\(badge()) shown=\(shown.map { "\($0)" } ?? "nil") looking=\(looking) title=\(pane?.paneTitle ?? "") alerts=\(sink()?.entries.map { "\($0.alert):\($0.looking)" } ?? []) dock=\(sink()?.dockBadge ?? -1) screen_tail=\(tail)")
        }
        func cleanUp() {
            if let back = state.returnTo, activeWorkspaceId != back { switchToWorkspace(back) }
            if let id = state.workspaceId { forgetWorkspace(id) }
            state.workspaceId = nil
            if let saved = state.savedClaudeDir {
                setenv("MEMTERM_CLAUDE_DIR", saved, 1)
            } else {
                unsetenv("MEMTERM_CLAUDE_DIR")
            }
            if let base = state.base { try? FileManager.default.removeItem(at: base) }
        }

        let working = [
            "⏺ Reading files.",
            "",
            "✻ Pondering… (12s · ↑ 1.2k tokens · esc to interrupt)",
            "",
            "────────────────────────────────────────",
            "❯ ",
            "────────────────────────────────────────",
            "  ⏵⏵ accept edits on (shift+tab to cycle)",
        ]
        let permission = [
            "⏺ I'll clean the build directory.",
            "",
            "────────────────────────────────────────",
            " Bash command",
            "",
            "   rm -rf build",
            "",
            " Do you want to proceed?",
            " ❯ 1. Yes",
            "   2. Yes, and don't ask again for rm commands",
            "   3. No, and tell Claude what to do differently (esc)",
        ]
        let idle = [
            "⏺ Done.",
            "",
            "────────────────────────────────────────",
            "❯ ",
            "────────────────────────────────────────",
            "  ? for shortcuts",
        ]
        let isOrange: (CGFloat, CGFloat, CGFloat) -> Bool = { r, g, b in
            r > 0.85 && g > 0.35 && g < 0.78 && b < 0.35
        }
        let isGreen: (CGFloat, CGFloat, CGFloat) -> Bool = { r, g, b in
            g > 0.6 && r < 0.5 && b < 0.55
        }

        probe.addStateful(ProbeStep(
            name: "agent-status-setup", timeout: 20,
            action: { [self] in
                let fm = FileManager.default
                let base = MemoryEngine.baseDir
                    .appendingPathComponent("agent-probe-\(UUID().uuidString.prefix(8))")
                let bin = base.appendingPathComponent("bin")
                let claudeRoot = base.appendingPathComponent("claude-empty")
                do {
                    for dir in [bin, claudeRoot.appendingPathComponent("projects"),
                                claudeRoot.appendingPathComponent("sessions")] {
                        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                    }
                    try fm.createSymbolicLink(atPath: bin.appendingPathComponent("claude").path,
                                              withDestinationPath: "/bin/sleep")
                } catch {
                    probeFail("agent-status leg: fixture: \(error)")
                }
                state.base = base
                state.savedClaudeDir = ProcessInfo.processInfo.environment["MEMTERM_CLAUDE_DIR"]
                setenv("MEMTERM_CLAUDE_DIR", claudeRoot.path, 1)
                sink()?.reset()

                state.returnTo = activeWorkspaceId
                guard let id = createWorkspace(named: "Agent Probe") else {
                    probeFail("agent-status leg: could not create a workspace")
                }
                state.workspaceId = id
                let holder = makeHost(frame: nil)
                let home = TerminalWindowController(app: self, workspaceId: id,
                                                    initialCwd: base.path)
                let agent = TerminalWindowController(app: self, workspaceId: id,
                                                     initialCwd: base.path)
                for tab in [home, agent] {
                    registerController(tab)
                    holder.attach(tab, select: true)
                }
                holder.select(home)
                state.home = home
                state.agentTab = agent
                materializedWorkspaceIds.insert(id)
                switchToWorkspace(id)
                let claudeBin = bin.appendingPathComponent("claude").path
                agent.allPanes().first?.send(txt: "'\(claudeBin)' 600\r")
            },
            condition: { [self] in
                agentPane()?.agentKind == .claude
                    && state.workspaceId == activeWorkspaceId
                    && state.home?.host?.selectedTab === state.home
            },
            assert: { diagnostics("setup") },
            onFailure: { diagnostics("setup-failed"); cleanUp() }))

        // Working: spinner on the (unselected) agent tab, no alert.
        probe.addStateful(ProbeStep(
            name: "agent-status-working", timeout: 10,
            action: { show(working, title: "⠂ Claude Code") },
            condition: { badge() == .working },
            assert: {
                diagnostics("working")
                guard let tab = state.agentTab, strip()?.probeAgentBadge(of: tab.tabId) == .working else {
                    throw ProbeFailure("the agent tab does not show the working spinner")
                }
                guard sink()?.entries.isEmpty == true else {
                    throw ProbeFailure("working raised an alert: \(sink()?.entries ?? [])")
                }
            },
            onFailure: { diagnostics("working-failed"); cleanUp() }))

        // Blocked: orange on the tab and the chip, one alert, Dock badge 1,
        // and the orange actually rendered.
        probe.addStateful(ProbeStep(
            name: "agent-status-blocked", timeout: 10,
            action: { show(permission, title: "✳ Claude Code") },
            condition: { badge() == .blocked },
            assert: {
                diagnostics("blocked")
                guard let tab = state.agentTab, let pane = agentPane(),
                      strip()?.probeAgentBadge(of: tab.tabId) == .blocked else {
                    throw ProbeFailure("the agent tab does not show blocked")
                }
                guard let entries = sink()?.entries, entries.count == 1,
                      entries[0].alert == .blocked, entries[0].paneId == pane.paneId,
                      !entries[0].looking else {
                    throw ProbeFailure("expected exactly one unlooked blocked alert, got \(sink()?.entries ?? [])")
                }
                guard sink()?.dockBadge == 1 else {
                    throw ProbeFailure("Dock badge \(sink()?.dockBadge ?? -1), expected 1")
                }
                guard chip()?.agentBadge == .blocked else {
                    throw ProbeFailure("the workspace chip does not show blocked (\(chip()?.agentBadge.rawValue ?? -1))")
                }
                // Codex review 2026-12-27 §4: a still agent screen is not
                // rebuilt on every pass (the steps after this one prove a
                // real screen change is still seen). One pass first absorbs
                // any redraw still pending from the feed.
                self.agentStatus.evaluateAll()
                let readsBefore = self.agentStatus.probeScreenReads[pane.paneId] ?? 0
                self.agentStatus.evaluateAll()
                self.agentStatus.evaluateAll()
                let stillReads = (self.agentStatus.probeScreenReads[pane.paneId] ?? 0) - readsBefore
                print("UIPROBE-AGENT still_screen_reads=\(stillReads) total_reads=\(readsBefore)")
                guard stillReads == 0, badge() == .blocked else {
                    throw ProbeFailure("two passes over a still agent screen rebuilt its text \(stillReads) times (badge \(badge()))")
                }
                guard let view = strip()?.probeActivityView(of: tab.tabId),
                      let rep = probeLayerBitmap(view) else {
                    throw ProbeFailure("could not render the agent tab's indicator")
                }
                let orange = probeCountPixels(rep, where: isOrange)
                print("UIPROBE-AGENT blocked_orange_pixels=\(orange)")
                guard orange >= 8 else {
                    throw ProbeFailure("the blocked dot did not render orange (\(orange) orange pixels)")
                }
                // Agents list (founder ask 2026-11-29): the blocked pane is
                // listed first as needs-you, in every host's sidebar list and
                // in Window ▸ Agents; a row click reveals the pane; the row
                // renders its orange state dot.
                self.agentStatus.publishList()
                let listed = tab.host?.agentList.entries.first
                // Grouped by host (spec 2026-12-14): the first agent item
                // follows its host's section header.
                let menuTitle = self.agentsMenu.items.first { $0.action != nil && $0.representedObject is String }?.title ?? ""
                let menuHeader = self.agentsMenu.items.first?.isSectionHeader == true
                var rendered = 0
                var revealed = false
                var lastReachable = false
                var clickRaceSafe = false
                if let listed {
                    // Offscreen host windows (outside every display) so rows get
                    // real layers and real window hit testing; ordered front
                    // without activating, so a quiet run stays quiet.
                    let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
                    func renderHost(_ list: AgentListView, height: CGFloat) -> NSWindow {
                        let window = NSWindow(contentRect: NSRect(x: screens.maxX + 2000, y: screens.minY,
                                                                  width: 200, height: height),
                                              styleMask: [.borderless], backing: .buffered, defer: false)
                        window.isReleasedWhenClosed = false
                        window.contentView = list
                        window.orderFrontRegardless()
                        list.layoutSubtreeIfNeeded()
                        window.displayIfNeeded()
                        return window
                    }
                    func click(_ window: NSWindow, at point: NSPoint) {
                        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                            if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                              timestamp: ProcessInfo.processInfo.systemUptime,
                                                              windowNumber: window.windowNumber, context: nil,
                                                              eventNumber: 0, clickCount: 1,
                                                              pressure: type == .leftMouseDown ? 1 : 0) {
                                window.sendEvent(event)
                            }
                        }
                    }
                    let probeList = AgentListView(app: self)
                    probeList.onStateChange = { [unowned probeList] in probeList.apply($0) }
                    probeList.apply(AgentListViewState(sectionOpen: true, mode: .all))
                    probeList.update([listed])
                    // Opened (header + Hosts/All switch above the rows): tall
                    // enough for one row; the short column below still has
                    // room for under three of its six rows, so it must scroll.
                    let renderWindow = renderHost(probeList, height: 110)
                    defer { renderWindow.close() }
                    if let row = probeList.probeRows().first {
                        if let rowRep = probeLayerBitmap(row) {
                            rendered = probeCountPixels(rowRep, where: isOrange)
                        }
                        // Clicks through the window on the dot and on the label:
                        // each reveals exactly this pane once (reveal itself is
                        // the notification-click path; a spy stands in, since
                        // revealing activates the app).
                        var asked: [String] = []
                        probeList.onReveal = { asked.append($0) }
                        for sub in row.subviews {
                            click(renderWindow, at: sub.convert(NSPoint(x: sub.bounds.midX, y: sub.bounds.midY), to: nil))
                        }
                        revealed = asked == Array(repeating: pane.paneId, count: row.subviews.count)
                            && !asked.isEmpty
                    }
                    // A short column with more agents than fit: the last one
                    // scrolls into view and is still clickable.
                    let many = (0..<6).map { index in
                        AgentListEntry(paneId: "probe-agent-\(index)", kind: listed.kind, badge: .working,
                                       label: "agent \(index)", workspaceName: listed.workspaceName,
                                       workspaceOrder: 0, tabOrder: index)
                    }
                    let shortList = AgentListView(app: self)
                    shortList.apply(AgentListViewState(sectionOpen: true, mode: .all))
                    shortList.update(many)
                    let shortWindow = renderHost(shortList, height: 120)
                    defer { shortWindow.close() }
                    if let last = shortList.probeRows().last {
                        last.scrollToVisible(last.bounds)
                        shortWindow.displayIfNeeded()
                        var asked: [String] = []
                        shortList.onReveal = { asked.append($0) }
                        click(shortWindow, at: last.convert(NSPoint(x: last.bounds.midX, y: last.bounds.midY), to: nil))
                        lastReachable = asked == ["probe-agent-5"]
                    }
                    // Codex review 2026-12-27: the list reorders between press and release
                    // (a status change): the release must not reveal the agent that slid
                    // under the pointer. The next ordinary click works.
                    if let first = shortList.probeRows().first {
                        first.scrollToVisible(first.bounds)
                        shortWindow.displayIfNeeded()
                        let point = first.convert(NSPoint(x: first.bounds.midX, y: first.bounds.midY), to: nil)
                        var asked: [String] = []
                        shortList.onReveal = { asked.append($0) }
                        func send(_ type: NSEvent.EventType) {
                            if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                              timestamp: ProcessInfo.processInfo.systemUptime,
                                                              windowNumber: shortWindow.windowNumber, context: nil,
                                                              eventNumber: 0, clickCount: 1,
                                                              pressure: type == .leftMouseDown ? 1 : 0) {
                                shortWindow.sendEvent(event)
                            }
                        }
                        send(.leftMouseDown)
                        shortList.update(many.reversed().enumerated().map { index, entry in
                            AgentListEntry(paneId: entry.paneId, kind: entry.kind, badge: entry.badge, label: entry.label,
                                           workspaceName: entry.workspaceName, workspaceOrder: 0, tabOrder: index)
                        })
                        shortWindow.contentView?.layoutSubtreeIfNeeded()
                        send(.leftMouseUp)
                        let swappedUnder = shortList.probeRows().first?.entry.paneId
                        clickRaceSafe = asked.isEmpty && swappedUnder == "probe-agent-5"
                        click(shortWindow, at: point)
                        clickRaceSafe = clickRaceSafe && asked == ["probe-agent-5"]
                    }
                }
                // Spec 2026-12-14 (agents by host): folded by default with the
                // needs-you count on the header; Hosts mode shows a host row
                // with its orange count and opens on a click; a long name
                // stays on one line with its right-hand part whole.
                var foldedOK = false
                var hostRowOK = false
                var hostOpens = false
                var oneLine = false
                var headerStable = false
                var labelsKept = false
                if let listed {
                    let remote = AgentListEntry(paneId: "probe-remote-agent", kind: listed.kind, badge: .blocked,
                                                label: "remote", workspaceName: listed.workspaceName,
                                                workspaceOrder: 0, tabOrder: 99, host: "probe-zeus")
                    let folded = AgentListView(app: self)
                    folded.onStateChange = { [unowned folded] in folded.apply($0) }
                    folded.update(AgentList.ordered([listed, remote]))
                    foldedOK = !folded.isHidden && !folded.probeHeader.open && folded.probeHeader.count == 2
                        && folded.probeHeader.needsYou == 2 && folded.probeRows().isEmpty && folded.probeHostRows().isEmpty
                    // Re-configuring the long-lived header (every badge change,
                    // every window) must not pile up constraints on it.
                    let before = folded.probeHeader.constraints.count
                    for badge in [AgentBadge.working, .done, .blocked, .none, .blocked] {
                        let changed = AgentListEntry(paneId: remote.paneId, kind: remote.kind, badge: badge,
                                                     label: remote.label, workspaceName: remote.workspaceName,
                                                     workspaceOrder: 0, tabOrder: 99, host: remote.host)
                        folded.update(AgentList.ordered([listed, changed]))
                    }
                    headerStable = folded.probeHeader.constraints.count == before
                    folded.probeHeader.onClick()
                    let hosts = folded.probeHostRows()
                    let zeus = hosts.first { $0.name == "probe-zeus" }
                    hostRowOK = folded.state.sectionOpen && hosts.count == 2 && hosts.first?.name == nil
                        && zeus?.needsYou == 1 && zeus?.count == 1 && folded.probeRows().isEmpty
                    zeus?.onClick()
                    hostOpens = folded.probeRows().map(\.entry.paneId) == ["probe-remote-agent"]
                    // Founder report 2026-12-27 (memterm at 2.4 GB): on macOS 26 every
                    // label made leaves ~3 AppKit dependency records on the list for
                    // good, so remaking rows on each badge change (10 windows, 11 days)
                    // held 6 million of them. A badge change keeps the same labels.
                    let labelsBefore = folded.probeLabelIds
                    for badge in [AgentBadge.working, .done, .none, .blocked] {
                        let changed = AgentListEntry(paneId: remote.paneId, kind: remote.kind, badge: badge,
                                                     label: remote.label, workspaceName: remote.workspaceName,
                                                     workspaceOrder: 0, tabOrder: 99, host: remote.host)
                        folded.update(AgentList.ordered([listed, changed]))
                    }
                    let reshown = folded.probeHostRows().first { $0.name == "probe-zeus" }
                    labelsKept = !labelsBefore.isEmpty && folded.probeLabelIds == labelsBefore
                        && reshown?.needsYou == 1 && folded.probeRows().first?.entry.badge == .blocked
                    // Codex review 2026-12-27: an agent leaving and coming back (2 → 1 → 2)
                    // reuses the rows that dropped out instead of making new ones. The
                    // labels are held strongly, so a freed label's address can't be reused.
                    let held = folded.probeLabelObjects
                    let heldIds = Set(held.map(ObjectIdentifier.init))
                    var cycledKept = true
                    for _ in 0..<5 {
                        folded.update(AgentList.ordered([listed]))
                        if !folded.probeLabelIds.isSubset(of: heldIds) { cycledKept = false }
                        folded.update(AgentList.ordered([listed, remote]))
                        if !folded.probeLabelIds.isSubset(of: heldIds) { cycledKept = false }
                    }
                    labelsKept = labelsKept && cycledKept && folded.probeRows().map(\.entry.paneId) == ["probe-remote-agent"]
                    withExtendedLifetime(held) {}

                    let long = AgentListEntry(paneId: "probe-long-agent", kind: listed.kind, badge: .working,
                                              label: String(repeating: "a very long agent tab name ", count: 4),
                                              workspaceName: listed.workspaceName, workspaceOrder: 0, tabOrder: 0,
                                              host: "probe-host-with-a-long-name")
                    let narrow = AgentListView(app: self)
                    narrow.apply(AgentListViewState(sectionOpen: true, mode: .all))
                    narrow.update([long])
                    let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
                    let window = NSWindow(contentRect: NSRect(x: screens.maxX + 2000, y: screens.minY, width: 180, height: 90),
                                          styleMask: [.borderless], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.contentView = narrow
                    window.orderFrontRegardless()
                    narrow.layoutSubtreeIfNeeded()
                    if let row = narrow.probeRows().first {
                        let labels = row.descendants(of: NSTextField.self)
                        let fits = labels.allSatisfy { $0.frame.height <= AgentListView.rowHeight }
                        let detail = labels.last
                        let whole = detail.map { $0.frame.width + 0.5 >= $0.intrinsicContentSize.width } ?? false
                        let inside = labels.allSatisfy { row.convert($0.bounds, from: $0).maxX <= row.bounds.maxX + 0.5 }
                        oneLine = labels.count == 2 && fits && whole && inside && row.frame.height == AgentListView.rowHeight
                    }
                    window.close()
                }
                print("UIPROBE-AGENT-HOSTS folded=\(foldedOK) host_row=\(hostRowOK) host_opens=\(hostOpens) one_line=\(oneLine) menu_header=\(menuHeader) header_constraints_stable=\(headerStable) labels_kept=\(labelsKept)")
                guard foldedOK, hostRowOK, hostOpens, oneLine, menuHeader, headerStable, labelsKept else {
                    throw ProbeFailure("the Agents list is not folded by host as designed (folded=\(foldedOK) host_row=\(hostRowOK) host_opens=\(hostOpens) one_line=\(oneLine) menu_header=\(menuHeader) header_constraints_stable=\(headerStable) labels_kept=\(labelsKept))")
                }
                print("UIPROBE-AGENT-LIST first=\(listed?.paneId == pane.paneId) state=\(listed.map { AgentList.stateLabel($0.badge) } ?? "none") menu_needs_you=\(menuTitle.hasSuffix("needs you")) row_orange_px=\(rendered) revealed=\(revealed) last_row_reachable=\(lastReachable)")
                guard listed?.paneId == pane.paneId, listed?.badge == .blocked else {
                    throw ProbeFailure("the Agents list does not lead with the blocked pane (\(String(describing: listed)))")
                }
                guard menuTitle.hasSuffix("needs you") else {
                    throw ProbeFailure("Window ▸ Agents does not show the blocked agent (\(menuTitle))")
                }
                guard rendered >= 8 else { throw ProbeFailure("the Agents row did not render its orange dot (\(rendered) px)") }
                guard revealed else { throw ProbeFailure("clicking the Agents row did not jump to the agent's tab") }
                guard lastReachable else { throw ProbeFailure("the last agent in a short Agents column could not be scrolled to and clicked") }
                print("UIPROBE-AGENT-CLICK-RACE safe=\(clickRaceSafe)")
                guard clickRaceSafe else { throw ProbeFailure("a click whose row was reassigned between press and release revealed the wrong agent") }
                // Founder report 2026-12-16 ("memterm is lagging"): an agent's
                // spinner animating in its title rebuilds neither the sidebar
                // list nor Window ▸ Agents; a folded list whose rows did not
                // change remakes no views.
                let savedTitle = pane.paneTitle
                pane.feed(text: "\u{1b}]0;⠋ probe spinner\u{07}")
                self.agentStatus.publishList()
                let rebuildsBefore = tab.host?.agentList.probeRebuilds ?? -1
                let menuBefore = self.agentsMenu.items.map(\.title)
                for frame in ["⠙", "⠹", "⠸", "⠼", "✳"] {
                    pane.feed(text: "\u{1b}]0;\(frame) probe spinner\u{07}")
                    self.agentStatus.publishList()
                }
                let spinnerRebuilds = (tab.host?.agentList.probeRebuilds ?? -1) - rebuildsBefore
                let menuSame = self.agentsMenu.items.map(\.title) == menuBefore
                let labelClean = tab.host?.agentList.entries.first { $0.paneId == pane.paneId }?.label == "probe spinner"
                pane.feed(text: "\u{1b}]0;\(savedTitle)\u{07}")
                self.agentStatus.publishList()
                var foldedRebuilds = -1
                if let listed {
                    let folded = AgentListView(app: self)
                    folded.update([listed])
                    let before = folded.probeRebuilds
                    for n in 0..<4 {
                        folded.update([AgentListEntry(paneId: listed.paneId, kind: listed.kind, badge: listed.badge,
                                                      label: "renamed \(n)", workspaceName: listed.workspaceName,
                                                      workspaceOrder: listed.workspaceOrder, tabOrder: listed.tabOrder,
                                                      host: listed.host)])
                    }
                    foldedRebuilds = folded.probeRebuilds - before
                }
                print("UIPROBE-AGENT-CHURN spinner_rebuilds=\(spinnerRebuilds) menu_same=\(menuSame) label_clean=\(labelClean) folded_rebuilds=\(foldedRebuilds)")
                guard spinnerRebuilds == 0, menuSame, labelClean, foldedRebuilds == 0 else {
                    throw ProbeFailure("title spinner frames rebuilt the Agents list (spinner_rebuilds=\(spinnerRebuilds) menu_same=\(menuSame) label_clean=\(labelClean) folded_rebuilds=\(foldedRebuilds))")
                }
            },
            onFailure: { diagnostics("blocked-failed"); cleanUp() }))

        // FR-61/67: a blocked agent in a COLLAPSED group keeps its needs-you
        // signal: the label shows the orange badge and pulses (pinned here),
        // the alert stands, and selecting the agent's tab (the path a
        // notification click takes: reveal → host.select) expands the group.
        probe.addStateful(ProbeStep(
            name: "tab-group-agent-blocked-visible",
            assert: { [self] in
                guard let tab = state.agentTab, let host = tab.host, let pane = agentPane() else {
                    throw ProbeFailure("agent fixture lost")
                }
                let strip = host.tabStrip!
                let previous = host.selectedTab
                let other = host.tabs.first { $0 !== tab }
                guard let other, let g = createGroup(named: "Agents", color: "#0a84ff", from: [tab]) else {
                    throw ProbeFailure("needs another tab and a group")
                }
                host.select(other, revealing: false)
                setGroupCollapsed(g, true)
                strip.layoutSubtreeIfNeeded()
                let hidden = !strip.probeSegments().contains(.tab(tabId: tab.tabId))
                guard let label = strip.probeGroupLabelView(g) else { throw ProbeFailure("no label") }
                let badge = label.badge
                // The timer state is asserted in each branch (Codex review):
                // running with motion on, stopped under Reduce Motion, stopped
                // while the window is ordered out, running again when shown.
                func spin(until done: () -> Bool) {
                    let deadline = Date().addingTimeInterval(1.5)
                    while !done(), Date() < deadline { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
                }
                TabGroupLabelView.probeReduceMotionOverride = false
                NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
                let pulsing = label.probePulseRunning
                TabGroupLabelView.probeReduceMotionOverride = true
                NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
                let stoppedUnderReduceMotion = !label.probePulseRunning
                TabGroupLabelView.probeReduceMotionOverride = false
                NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
                let resumedWithMotion = label.probePulseRunning
                host.window?.orderOut(nil)
                spin { !label.probePulseRunning }
                let stoppedWhenHidden = !label.probePulseRunning
                host.window?.orderFront(nil)
                spin { label.probePulseRunning }
                let resumedWhenShown = label.probePulseRunning
                TabGroupLabelView.probeReduceMotionOverride = nil
                label.probePinPulse(1)
                let orange = probeLayerBitmap(label).map { probeCountPixels($0, where: isOrange) } ?? 0
                let alertStands = sink()?.entries.contains { $0.alert == .blocked && $0.paneId == pane.paneId } == true
                host.select(tab)
                let expanded = tabGroups[g]?.collapsed == false
                print("UIPROBE-TABGROUP-AGENT hidden=\(hidden) label_badge=\(badge.rawValue) pulsing=\(pulsing) reduce_motion_stops=\(stoppedUnderReduceMotion) resumes=\(resumedWithMotion) hidden_window_stops=\(stoppedWhenHidden) shown_resumes=\(resumedWhenShown) orange_px=\(orange) alert_stands=\(alertStands) reveal_expands=\(expanded)")
                tab.tabGroupId = nil
                tabGroupsChanged(in: host)
                if let previous { host.select(previous, revealing: false) }
                guard hidden, badge == .blocked, pulsing, stoppedUnderReduceMotion, resumedWithMotion,
                      stoppedWhenHidden, resumedWhenShown, orange >= 8, alertStands, expanded else {
                    throw ProbeFailure("a collapsed group hid its blocked agent's signal")
                }
            },
            onFailure: { diagnostics("group-blocked-failed"); cleanUp() }))

        // Done while unseen: green, a done alert, still counted on the Dock.
        probe.addStateful(ProbeStep(
            name: "agent-status-done-unseen", timeout: 10,
            action: { show(idle, title: "✳ Claude Code") },
            condition: { badge() == .done },
            assert: {
                diagnostics("done")
                guard let tab = state.agentTab,
                      strip()?.probeAgentBadge(of: tab.tabId) == .done else {
                    throw ProbeFailure("the agent tab does not show done")
                }
                guard let last = sink()?.entries.last, last.alert == .done, !last.looking,
                      sink()?.entries.count == 2 else {
                    throw ProbeFailure("expected a done alert after blocked, got \(sink()?.entries ?? [])")
                }
                guard sink()?.dockBadge == 1, chip()?.agentBadge == .done else {
                    throw ProbeFailure("done: dock=\(sink()?.dockBadge ?? -1) chip=\(chip()?.agentBadge.rawValue ?? -1)")
                }
                guard let view = strip()?.probeActivityView(of: tab.tabId),
                      let rep = probeLayerBitmap(view),
                      probeCountPixels(rep, where: isGreen) >= 8 else {
                    throw ProbeFailure("the done dot did not render green")
                }
            },
            onFailure: { diagnostics("done-failed"); cleanUp() }))

        // Looking at it clears done and the Dock badge.
        probe.addStateful(ProbeStep(
            name: "agent-status-seen", timeout: 10,
            action: {
                guard let tab = state.agentTab else { return }
                tab.host?.select(tab)
                tab.host?.focusWindow()
            },
            condition: { badge() == .none && sink()?.dockBadge == 0 },
            assert: {
                diagnostics("seen")
                state.alertsBefore = sink()?.entries.count ?? 0
                guard let tab = state.agentTab, self.agentStatus.isLooking(tab) else {
                    throw ProbeFailure("the selected agent tab does not count as looked at")
                }
            },
            onFailure: { diagnostics("seen-failed"); cleanUp() }))

        // Finishing while you watch is not news: working → idle, no alert.
        probe.addStateful(ProbeStep(
            name: "agent-status-working-watched", timeout: 10,
            action: { show(working, title: "⠂ Claude Code") },
            condition: { badge() == .working },
            onFailure: { diagnostics("watched-working-failed"); cleanUp() }))
        probe.addStateful(ProbeStep(
            name: "agent-status-finish-watched", timeout: 10,
            action: { show(idle, title: "✳ Claude Code") },
            condition: { badge() == .none },
            assert: {
                diagnostics("finish-watched")
                guard sink()?.entries.count == state.alertsBefore else {
                    throw ProbeFailure("finishing in view alerted: \(sink()?.entries ?? [])")
                }
            },
            onFailure: { diagnostics("finish-watched-failed"); cleanUp() }))

        // OSC 7501: a self-report outranks the idle screen, and shows on the
        // selected tab (blocked always does); clearing it hands back to the
        // screen rules.
        probe.addStateful(ProbeStep(
            name: "agent-status-osc7501", timeout: 10,
            action: { agentPane()?.feed(text: "\u{1b}]7501;state=blocked:kind=permission\u{1b}\\") },
            condition: { badge() == .blocked },
            assert: {
                diagnostics("osc7501")
                guard let tab = state.agentTab,
                      strip()?.probeAgentBadge(of: tab.tabId) == .blocked else {
                    throw ProbeFailure("blocked must show on the selected tab too")
                }
                guard let last = sink()?.entries.last, last.alert == .blocked, last.looking else {
                    throw ProbeFailure("the 7501 report did not alert: \(sink()?.entries ?? [])")
                }
            },
            onFailure: { diagnostics("osc7501-failed"); cleanUp() }))
        probe.addStateful(ProbeStep(
            name: "agent-status-osc7501-clear", timeout: 10,
            action: { agentPane()?.feed(text: "\u{1b}]7501;state=clear\u{1b}\\") },
            condition: { badge() == .none && sink()?.dockBadge == 0 },
            assert: { diagnostics("osc7501-clear") },
            onFailure: { diagnostics("osc7501-clear-failed"); cleanUp() }))

        // Leaving: the workspace is forgotten; its panes drop out of the
        // tracker on the next tick and the Dock badge stays clear.
        probe.addStateful(ProbeStep(
            name: "agent-status-cleanup", timeout: 10,
            action: { cleanUp() },
            condition: { [self] in
                controllers.allSatisfy { $0.workspaceId != state.workspaceId }
                    && self.agentStatus.tracker.trackedPanes.isEmpty
                    && sink()?.dockBadge == 0
            },
            onFailure: { diagnostics("cleanup-failed") }))
    }

    private func addRemoteSteps(_ probe: ProbeRunner) {
        // Opt-in by environment (controller ruling, 2026-09-20): every
        // fresh-mode probe invocation shares this same buildProbeSteps
        // call, and this leg's own full relay+client cycle is real
        // per-invocation weight (a spawned node process, a live pairing,
        // an echo round trip) that only needs to run once per verify.sh
        // pass, not once per config variant. verify.sh sets this only on
        // the fresh-default invocation.
        guard ProcessInfo.processInfo.environment["MEMTERM_PROBE_REMOTE"] == "1" else {
            probe.skipLine(step: "remote-end-to-end", reason: "MEMTERM_PROBE_REMOTE=unset")
            return
        }
        guard let nodePath = Self.findNode() else {
            probe.skipLine(step: "remote-end-to-end", reason: "node not on PATH")
            return
        }
        let relayRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("relay", isDirectory: true)
        let serverScript = relayRoot.appendingPathComponent("dist/src/server.js")
        guard FileManager.default.fileExists(atPath: relayRoot.appendingPathComponent("node_modules").path)
        else {
            probe.skipLine(step: "remote-end-to-end", reason: "relay/node_modules missing — run npm --prefix relay ci")
            return
        }
        guard FileManager.default.fileExists(atPath: serverScript.path) else {
            probe.skipLine(step: "remote-end-to-end", reason: "relay/dist missing — run npm --prefix relay run build")
            return
        }
        guard let port = Self.freeLoopbackPort() else {
            probe.skipLine(step: "remote-end-to-end", reason: "could not allocate a free loopback port")
            return
        }
        let relayURL = URL(string: "ws://127.0.0.1:\(port)")!

        func spawnRelay() -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: nodePath)
            process.arguments = [serverScript.path]
            var env = ProcessInfo.processInfo.environment
            env["HOST"] = "127.0.0.1"
            env["PORT"] = String(port)
            process.environment = env
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            return process
        }

        var relay = spawnRelay()
        let client = RemoteProbeClient()
        var pairingPayload: PairingPayload?
        var incomingPairName: String?
        var pairingWindowClosedClient: RemoteProbeClient?
        var badProofClient: RemoteProbeClient?
        var badProofDenied = false
        var pane: PaneView?
        var closePane: PaneView?
        var closeProbeController: TerminalWindowController?
        var screenCountBeforeCloseAttach = 0
        var treeChangedCountBeforeClose = 0
        var closePrunesVerified = false
        // M9: fields for the UIPROBE-REMOTE summary below, set by the step
        // that establishes each one — same pattern as closePrunesVerified
        // and badProofDenied above, so the printed line reports what was
        // actually measured instead of literal "true" text.
        var paired = false
        var listed = false
        var attached = false
        var echoRoundtrip = false
        var resized = false
        var reconnected = false
        var revoked = false

        // Plan-mandated teardown (review round 1, 2026-09-20): a probe
        // failure anywhere in this leg routes straight to ProbeRunner.fail()
        // -> exit(1), which does NOT reap a spawned child process — an
        // orphaned `node relay/dist/src/server.js` would otherwise survive
        // every assert throw or condition timeout except the two steps that
        // happened to call `relay.terminate()` inline. One idempotent
        // closure, registered as every step's `onFailure`, closes that gap:
        // safe to call whether the relay is already dead (the deliberate
        // mid-leg kill), never launched, or already torn down by the
        // success path.
        var remoteLegTornDown = false
        let tearDownRemoteLeg: () -> Void = { [self] in
            guard !remoteLegTornDown else { return }
            remoteLegTornDown = true
            client.disconnect()
            pairingWindowClosedClient?.disconnect()
            badProofClient?.disconnect()
            if relay.isRunning {
                relay.terminate()
                relay.waitUntilExit()
            }
            var off = config
            off.remoteEnabled = false
            applyConfigLive(off)
        }

        probe.add(ProbeStep(
            name: "remote-relay-start", timeout: 10,
            action: { try? relay.run() },
            condition: { Self.relayHealthy(port: port) },
            assert: {
                guard relay.isRunning else { throw ProbeFailure("relay process exited before /healthz answered") }
            },
            onFailure: { tearDownRemoteLeg() }))

        probe.add(ProbeStep(
            name: "remote-config-apply", timeout: 10,
            action: { [self] in
                var c = config
                c.remoteEnabled = true
                c.remoteRelayURL = relayURL.absoluteString
                applyConfigLive(c)
            },
            condition: { [self] in remote.probeState == "connected" },
            assert: { [self] in
                guard remote.probeState == "connected" else {
                    throw ProbeFailure("host did not reach the loopback relay (state=\(remote.probeState) error=\(remote.probeLastError ?? "none"))")
                }
            },
            onFailure: { tearDownRemoteLeg() }))

        probe.add(ProbeStep(
            name: "remote-pairing", timeout: 10,
            action: { [self] in
                remote.onPairRequest = { name, _, _, accept in
                    incomingPairName = name
                    accept(true)
                }
                let payload = remote.startPairing()
                pairingPayload = payload
                client.connect(relay: relayURL)
                client.pair(payload)
            },
            // `paired == false` (a pair-denied answer) short-circuits the
            // wait instead of running out the clock only to report the
            // generic "timeout waiting for condition".
            condition: { [self] in
                client.paired == false || (client.handshakeComplete && remote.probeSessionCount == 1)
            },
            assert: { [self] in
                guard client.paired != false else {
                    throw ProbeFailure("relay answered pair-denied instead of paired")
                }
                guard incomingPairName == "probe-client" else {
                    throw ProbeFailure("pair-request name never arrived (got \(incomingPairName ?? "nil"))")
                }
                guard let payload = pairingPayload,
                      let hostSPKI = Data(base64Encoded: payload.hostPublicKey),
                      RemoteIdentity.peerId(forSPKI: hostSPKI) == payload.hostId
                else {
                    throw ProbeFailure("payload.hostPublicKey does not hash to payload.hostId — SPKI header mismatch")
                }
                // The QR code is the only way the secret half of the token
                // reaches a device (security review C2), so the fragment
                // has to survive the round trip intact — a dropped field
                // here would leave every real phone unable to prove
                // anything, while this headless client (which is handed
                // the payload directly) sailed on.
                guard payload.token.count == RemotePairing.routingTokenLength,
                      let secret = RemotePairing.data(fromBase64url: payload.secret),
                      secret.count == 16
                else {
                    throw ProbeFailure("pairing payload token/secret are not the 16-byte halves")
                }
                guard let url = RemoteHost.pairingURL(for: payload),
                      let fragment = URLComponents(url: url, resolvingAgainstBaseURL: false)?.fragment,
                      fragment.hasPrefix("pair="),
                      let json = RemotePairing.data(fromBase64url: String(fragment.dropFirst(5))),
                      let round = try? JSONDecoder().decode(PairingPayload.self, from: json)
                else {
                    throw ProbeFailure("the pairing URL's fragment did not decode back to a payload")
                }
                guard round == payload else {
                    throw ProbeFailure("the pairing URL's payload does not match the minted one")
                }
                // And `[remote] web_url` moves the page origin without
                // touching the payload (security review C1).
                let elsewhere = RemoteHost.pairingURL(for: payload, webBase: "https://pages.example.test")
                guard let elsewhere,
                      elsewhere.host == "pages.example.test",
                      elsewhere.fragment == fragment
                else {
                    throw ProbeFailure("web_url did not move the pairing URL's origin while keeping its payload: url=\(elsewhere?.absoluteString.prefix(60) ?? "nil") host=\(elsewhere?.host ?? "nil") fragment_match=\(elsewhere?.fragment == fragment) original=\(url.absoluteString.prefix(60))")
                }
                // The shipped default is a Pages PROJECT site, so the page
                // lives under a path and the fragment has to land after it.
                guard let pages = RemoteHost.pairingURL(for: payload, webBase: Config.defaultRemoteWebURL),
                      pages.absoluteString == "https://ril3y.github.io/memterm/#" + fragment
                else {
                    throw ProbeFailure("the default web_url did not produce a Pages URL with the payload after its path")
                }
                guard remote.probeSessionCount == 1 else {
                    throw ProbeFailure("host session count \(remote.probeSessionCount) after handshake, want 1")
                }
                paired = true
            },
            onFailure: { tearDownRemoteLeg() }))

        probe.add(ProbeStep(
            // Final-review Important 3: a QR sheet's token must stop being
            // able to reach the "Allow ?" prompt the moment the sheet
            // closes, even though the relay itself keeps the token alive
            // for the rest of its 120 s window. This mints a SECOND token,
            // closes its pairing window immediately (mirroring the sheet's
            // completion handler calling endPairing()), and has a fresh
            // device attempt it — the still-cryptographically-valid token
            // must still come back pair-denied, without ever reaching
            // onPairRequest (which would auto-accept, per the step above).
            name: "remote-pairing-window-closes", timeout: 10,
            action: { [self] in
                incomingPairName = nil
                let payload = remote.startPairing()
                remote.endPairing()
                let device = RemoteProbeClient()
                pairingWindowClosedClient = device
                device.connect(relay: relayURL)
                device.pair(payload, name: "probe-client-late")
            },
            condition: { pairingWindowClosedClient?.paired == false },
            assert: {
                guard pairingWindowClosedClient?.paired == false else {
                    throw ProbeFailure("pair attempt after endPairing() was not denied (paired=\(String(describing: pairingWindowClosedClient?.paired)))")
                }
                guard incomingPairName == nil else {
                    throw ProbeFailure("closed-window pair-request reached onPairRequest (name=\(incomingPairName ?? "nil")) instead of being auto-denied")
                }
                pairingWindowClosedClient?.disconnect()
                pairingWindowClosedClient = nil
            },
            onFailure: { tearDownRemoteLeg() }))

        probe.add(ProbeStep(
            // Security review C2: the whole point of the pair proof. This
            // is the hostile-relay move — a request arriving while the QR
            // sheet is genuinely OPEN, carrying a key whose holder never
            // scanned the code. The proof is the only thing that can tell
            // it apart from the real device, so the assertion is that the
            // "Allow ?" prompt (auto-accepting, per the pairing step) never
            // fires and no device is added. Note the window is deliberately
            // left open here: a denial from the closed-window check would
            // prove nothing about the proof.
            name: "remote-bad-proof", timeout: 10,
            action: { [self] in
                incomingPairName = nil
                let payload = remote.startPairing()
                let device = RemoteProbeClient()
                badProofClient = device
                device.connect(relay: relayURL)
                // A well-formed MAC over nothing in particular: the shape
                // is right, only the secret is missing.
                device.pair(payload, name: "probe-client-forged",
                            proof: Data(repeating: 0, count: 32).base64EncodedString())
            },
            condition: { badProofClient?.paired == false },
            assert: { [self] in
                guard badProofClient?.paired == false else {
                    throw ProbeFailure("forged-proof pair attempt was not denied (paired=\(String(describing: badProofClient?.paired)))")
                }
                guard incomingPairName == nil else {
                    throw ProbeFailure("forged-proof pair-request reached onPairRequest (name=\(incomingPairName ?? "nil")) — the proof is not being checked before the prompt")
                }
                guard remote.store.devices.count == 1 else {
                    throw ProbeFailure("device count \(remote.store.devices.count) after a forged proof, want 1 (only the real probe client)")
                }
                guard remote.store.device(id: badProofClient?.deviceId ?? "") == nil else {
                    throw ProbeFailure("the forged-proof device was added to the store")
                }
                badProofDenied = true
                badProofClient?.disconnect()
                badProofClient = nil
                // Leave the window as every other step expects it: shut.
                remote.endPairing()
            },
            onFailure: { tearDownRemoteLeg() }))

        probe.add(ProbeStep(
            name: "remote-list", timeout: 10,
            action: { [self] in
                pane = keyHost()?.selectedTab?.currentPane()
                client.send(.list)
            },
            condition: { client.lastTree != nil },
            assert: {
                guard let paneId = pane?.paneId else { throw ProbeFailure("no selected pane to list (remote leg)") }
                guard let tree = client.lastTree, Self.treeContains(tree, paneId: paneId) else {
                    throw ProbeFailure("listed tree does not contain the key host's selected pane \(paneId.prefix(8))")
                }
                listed = true
            },
            onFailure: { tearDownRemoteLeg() }))

        probe.add(ProbeStep(
            name: "remote-attach", timeout: 10,
            action: { guard let paneId = pane?.paneId else { return }; client.send(.attach(paneId: paneId)) },
            condition: { client.lastScreen != nil },
            assert: {
                guard let pane, let screen = client.lastScreen else { throw ProbeFailure("no screen after attach") }
                guard screen.cols == pane.getTerminal().cols else {
                    throw ProbeFailure("attach screen cols \(screen.cols) != pane cols \(pane.getTerminal().cols)")
                }
                attached = true
            },
            onFailure: { tearDownRemoteLeg() }))

        probe.add(ProbeStep(
            name: "remote-echo", timeout: 10,
            action: { client.send(.input(Data("echo remote-probe\r".utf8))) },
            condition: {
                String(decoding: client.receivedOutput, as: UTF8.self).contains("remote-probe")
            },
            assert: {
                guard let pane else { throw ProbeFailure("no pane (remote-echo leg)") }
                guard pane.scrollbackText(maxLines: 50).contains("remote-probe") else {
                    throw ProbeFailure("echoed bytes reached the client but never the real pty's scrollback")
                }
                echoRoundtrip = true
            },
            onFailure: { tearDownRemoteLeg() }))

        var originalGrid = (cols: 0, rows: 0)
        probe.add(ProbeStep(
            name: "remote-resize", timeout: 10,
            action: {
                guard let terminal = pane?.getTerminal() else { return }
                originalGrid = (terminal.cols, terminal.rows)
                client.send(.resize(cols: terminal.cols == 35 ? 36 : 35, rows: 12))
            },
            condition: { client.lastResized != nil },
            assert: {
                guard let answer = client.lastResized, let terminal = pane?.getTerminal(),
                      answer.cols == originalGrid.cols, answer.rows == originalGrid.rows,
                      terminal.cols == originalGrid.cols, terminal.rows == originalGrid.rows else {
                    throw ProbeFailure("a phone resize changed the desktop grid")
                }
                resized = true
            },
            onFailure: { tearDownRemoteLeg() }))

        // Founder 2026-12-29: Claude Code and Codex keep their history inside
        // them, so a phone swipe must reach them as the Mac's wheel does. The
        // program turns mouse tracking on BEFORE the viewer attaches (the
        // snapshot cannot carry it): the Mac must say so, encode the swipe
        // with the pane's real modes, and drop it once tracking is off.
        var appScrolled = false
        probe.add(ProbeStep(
            name: "remote-app-scroll-setup", timeout: 10,
            action: { client.send(.input(Data("printf '\\033[?1049h\\033[?1000h\\033[?1006h'; cat\r".utf8))) },
            condition: { pane?.wantsAppScroll == true },
            assert: {},
            onFailure: { tearDownRemoteLeg() }))
        probe.add(ProbeStep(
            name: "remote-app-scroll-attach", timeout: 10,
            action: {
                guard let paneId = pane?.paneId else { return }
                client.send(.attach(paneId: paneId, includeHistory: true, styled: true, appScroll: true))
            },
            condition: { client.lastScrollMode == true },
            assert: {},
            onFailure: { tearDownRemoteLeg() }))
        probe.add(ProbeStep(
            name: "remote-app-scroll-wheel", timeout: 10,
            action: { client.send(.scroll(lines: 2)) },
            // The tty echoes the wheel reports cat receives (^[[<64;x;yM).
            condition: { pane?.liveScreenText().contains("[<64;") == true },
            assert: {
                guard let text = pane?.liveScreenText(), !text.contains("^[[A") else {
                    throw ProbeFailure("a swipe over a mouse-tracking program was sent as an arrow key")
                }
            },
            onFailure: {
                print("UIPROBE-REMOTE-APPSCROLL screen=\(pane?.liveScreenText().split(separator: "\n").suffix(3).joined(separator: " | ") ?? "")")
                tearDownRemoteLeg()
            }))
        probe.add(ProbeStep(
            name: "remote-app-scroll-off", timeout: 10,
            action: {
                client.send(.input(Data("\u{3}".utf8)))
                client.send(.input(Data("printf '\\033[?1000l\\033[?1006l\\033[?1049l'; clear\r".utf8)))
            },
            condition: { client.lastScrollMode == false && pane?.wantsAppScroll == false },
            assert: {
                // Tracking is off: a stale swipe now must type nothing.
                client.send(.scroll(lines: 1))
                appScrolled = true
                print("UIPROBE-REMOTE-APPSCROLL wheel=true off=true")
            },
            onFailure: { tearDownRemoteLeg() }))
        var staleSentAt: TimeInterval = 0
        probe.add(ProbeStep(
            name: "remote-app-scroll-stale-dropped", timeout: 4,
            action: { staleSentAt = ProcessInfo.processInfo.systemUptime },
            condition: { ProcessInfo.processInfo.systemUptime - staleSentAt > 0.8 },
            assert: {
                guard let text = pane?.liveScreenText() else { return }
                guard !text.contains("[<64;"), !text.contains("^[[A") else {
                    throw ProbeFailure("a swipe after the program stopped tracking the mouse still typed into the shell")
                }
                _ = appScrolled
            },
            onFailure: { tearDownRemoteLeg() }))

        // Founder report 2026-12-16 ("memterm is lagging"): output no longer
        // repaints every chip (which also broadcast the tree), so a title
        // change reaches the phone on its own, coalesced; plain output with
        // an unchanged title sends nothing.
        var treeChangedBeforeTitle = 0
        probe.add(ProbeStep(
            name: "remote-title-change-notifies", timeout: 8,
            action: {
                treeChangedBeforeTitle = client.treeChangedCount
                pane?.feed(text: "\u{1b}]0;probe remote title \(Int(ProcessInfo.processInfo.systemUptime))\u{07}")
            },
            condition: { client.treeChangedCount > treeChangedBeforeTitle },
            assert: {
                print("UIPROBE-REMOTE-TITLE tree_changed=\(client.treeChangedCount - treeChangedBeforeTitle)")
            },
            onFailure: { tearDownRemoteLeg() }))
        var treeChangedBeforeQuiet = 0
        var quietStart: TimeInterval = 0
        probe.add(ProbeStep(
            name: "remote-plain-output-quiet", timeout: 8,
            action: {
                treeChangedBeforeQuiet = client.treeChangedCount
                quietStart = ProcessInfo.processInfo.systemUptime
                for n in 0..<5 {
                    pane?.dataReceived(slice: Array("plain probe output \(n)\r\n".utf8)[...])
                }
            },
            condition: { ProcessInfo.processInfo.systemUptime - quietStart > RemoteHost.titleCoalesce + 1.5 },
            assert: {
                let sent = client.treeChangedCount - treeChangedBeforeQuiet
                print("UIPROBE-REMOTE-QUIET tree_changed=\(sent)")
                guard sent == 0 else {
                    throw ProbeFailure("plain output with an unchanged title sent \(sent) tree update(s) to the phone")
                }
            },
            onFailure: { tearDownRemoteLeg() }))

        probe.add(ProbeStep(
            // Final-review Important 1: split off a THROWAWAY pane (never
            // touching the shared tab `pane` points at, which later legs —
            // dropdown, forget-everything — still need intact) so the close
            // test below exercises the real split-pane close(pane:) path.
            name: "remote-close-split", timeout: 8,
            action: { [self] in
                guard let controller = keyHost()?.selectedTab else { return }
                closeProbeController = controller
                let before = controller.allPanes()
                controller.splitCurrentPane(vertical: false)
                let after = controller.allPanes()
                closePane = after.first { p in !before.contains { $0 === p } }
            },
            condition: { closePane?.process?.running == true },
            assert: {
                guard closePane != nil else { throw ProbeFailure("split for remote-close leg produced no new pane") }
            },
            onFailure: { tearDownRemoteLeg() }))

        probe.add(ProbeStep(
            name: "remote-close-attach", timeout: 10,
            action: {
                guard let closePane else { return }
                screenCountBeforeCloseAttach = client.screenCount
                client.send(.attach(paneId: closePane.paneId))
            },
            condition: { client.screenCount > screenCountBeforeCloseAttach },
            assert: {
                guard client.screenCount > screenCountBeforeCloseAttach else {
                    throw ProbeFailure("client never got a screen for the throwaway split pane")
                }
            },
            onFailure: { tearDownRemoteLeg() }))

        probe.add(ProbeStep(
            // Closing the attached pane LOCALLY (the way a user's ✕ or ⌘W
            // would) must reach the phone as a tree-changed —
            // TerminalWindowController.close(pane:) and
            // MemtermAppDelegate.controllerClosed now both call
            // app.refreshWorkspaceChips(), which broadcasts and prunes.
            name: "remote-close-prunes", timeout: 10,
            action: {
                guard let target = closePane, let controller = closeProbeController else { return }
                treeChangedCountBeforeClose = client.treeChangedCount
                controller.close(pane: target)
            },
            condition: { client.treeChangedCount > treeChangedCountBeforeClose },
            assert: {
                guard client.treeChangedCount > treeChangedCountBeforeClose else {
                    throw ProbeFailure("closing the attached pane locally never produced a tree-changed for the client")
                }
                // pruneClosedPanes() (run from broadcastTreeChanged) should
                // have cleared this session's attachedPaneId; the next input
                // must come back refused, not vanish into a dead pty.
                client.send(.input(Data("after-close\r".utf8)))
            },
            onFailure: { tearDownRemoteLeg() }))

        probe.add(ProbeStep(
            name: "remote-close-refuses-input", timeout: 10,
            action: {},
            condition: { client.lastRefusedReason != nil },
            assert: {
                guard client.lastRefusedReason == "unknown-pane" else {
                    throw ProbeFailure("post-close input got reason=\(client.lastRefusedReason ?? "nil"), want unknown-pane")
                }
                closePrunesVerified = true
                // Otherwise this stale "unknown-pane" would satisfy
                // remote-revoke's own `lastRefusedReason != nil` condition
                // instantly, before its actual "not-allowed" answer ever
                // arrives.
                client.resetLastRefusedReason()
            },
            onFailure: { tearDownRemoteLeg() }))

        probe.add(ProbeStep(
            name: "remote-relay-kill", timeout: 10,
            action: {
                relay.terminate()
                relay.waitUntilExit()
            },
            condition: { [self] in remote.probeState == "offline" },
            assert: { [self] in
                guard remote.probeState == "offline" else {
                    throw ProbeFailure("host did not notice the relay dying (state=\(remote.probeState))")
                }
            },
            onFailure: { tearDownRemoteLeg() }))

        probe.add(ProbeStep(
            // Generous timeout: the host's own reconnect backoff (1s -> 30s)
            // means this can legitimately take a while, and a fixed sleep
            // would either race it or waste everyone's time either way.
            name: "remote-relay-restart", timeout: 45,
            action: { relay = spawnRelay(); try? relay.run() },
            condition: { [self] in remote.probeState == "connected" },
            assert: { [self] in
                guard remote.probeState == "connected" else {
                    throw ProbeFailure("host never reconnected after the relay restart (state=\(remote.probeState))")
                }
                reconnected = true
            },
            onFailure: { tearDownRemoteLeg() }))

        probe.add(ProbeStep(
            name: "remote-client-reauth", timeout: 15,
            action: { client.connect(relay: relayURL) },
            condition: { client.authed },
            assert: {
                guard client.authed else { throw ProbeFailure("client never re-authed against the restarted relay") }
            },
            onFailure: { tearDownRemoteLeg() }))

        probe.add(ProbeStep(
            name: "remote-revoke", timeout: 10,
            action: { [self] in
                remote.revoke(deviceId: client.deviceId)
                client.send(.list)
            },
            condition: { client.lastRefusedReason != nil },
            assert: {
                guard client.lastRefusedReason == "not-allowed" else {
                    throw ProbeFailure("post-revoke envelope got reason=\(client.lastRefusedReason ?? "nil"), want not-allowed")
                }
                revoked = true
                print("UIPROBE-REMOTE paired=\(paired) listed=\(listed) attached=\(attached) echo_roundtrip=\(echoRoundtrip) resized=\(resized) reconnected=\(reconnected) revoked=\(revoked) close_prunes=\(closePrunesVerified) bad_proof_denied=\(badProofDenied)")
                tearDownRemoteLeg()
            },
            onFailure: { tearDownRemoteLeg() }))
    }

    private static func findNode() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["which", "node"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let path = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (path?.isEmpty == false) ? path : nil
    }

    /// Binds port 0 on loopback to let the kernel pick a free port, then
    /// closes it — PORT=0 passed straight to the relay can't be read back,
    /// so this is how the leg gets a port number to hand it instead.
    private static func freeLoopbackPort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return nil }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard got == 0 else { return nil }
        return Int(UInt16(bigEndian: actual.sin_port))
    }

    private static func relayHealthy(port: Int) -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/healthz") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 0.3
        let semaphore = DispatchSemaphore(value: 0)
        var ok = false
        let task = URLSession.shared.dataTask(with: request) { _, response, _ in
            if let http = response as? HTTPURLResponse, http.statusCode == 200 { ok = true }
            semaphore.signal()
        }
        task.resume()
        _ = semaphore.wait(timeout: .now() + 0.35)
        return ok
    }

    private static func treeContains(_ tree: RemoteTree, paneId: String) -> Bool {
        tree.workspaces.contains { workspace in
            workspace.windows.contains { window in
                window.tabs.contains { tab in
                    tab.panes.contains { $0.id == paneId }
                }
            }
        }
    }

    // MARK: - Archive legs (founder-amended FR-56, schema v6: close =
    // archive; Forget Everything = TRUE deletion, archive included)

    private func addArchiveSteps(_ probe: ProbeRunner) {
        var doomedTabId: String?
        var doomedPaneIds: [String] = []
        var doomedWorkspaceName: String?
        // The FTS fixture: a known command written as the first doomed pane's
        // .hist (the zsh hook's exact extended-history format — the hook
        // itself can't run: probe panes execute no commands). Archived at
        // close, found by the timeline-search leg.
        let needleCommand = "timeline-probe-needle --from-hist"
        probe.addStateful(ProbeStep(
            name: "archive-on-close", timeout: 10,
            action: { [self] in
                newWindowForTab(nil)
                if let host = keyHost(), let tab = host.selectedTab {
                    doomedTabId = tab.tabId
                    doomedPaneIds = tab.allPanes().map { $0.paneId }
                    doomedWorkspaceName = memory?.store.listWorkspaces()
                        .first { $0.id == (controllers.first(where: { $0.tabId == tab.tabId })?.workspaceId ?? "") }?
                        .name
                }
                if let engine = memory, let paneId = doomedPaneIds.first,
                   let line = ShellIntegration.formatHistoryLine(
                       epoch: Int(Date().timeIntervalSince1970),
                       command: needleCommand) {
                    try? line.write(
                        to: ShellIntegration.histFileURL(dir: engine.historyDir,
                                                         paneId: paneId),
                        atomically: true, encoding: .utf8)
                }
                // The archive reads the pane's LIVE rows for its metadata,
                // so the new tab must be captured before the close.
                memory?.flushSync()
            },
            condition: { [self] in
                guard doomedTabId != nil, !doomedPaneIds.isEmpty else { return false }
                let restored = memory?.store.loadState() ?? []
                return restored.contains { win in
                    win.tabs.contains { tab in
                        doomedPaneIds.allSatisfy { tab.panes[$0] != nil }
                    }
                }
            },
            assert: { [self] in
                guard let engine = memory, let tabId = doomedTabId,
                      let doomed = controllers.first(where: { $0.tabId == tabId })
                else { throw ProbeFailure("archive leg lost its tab") }
                doomed.close()  // user close through the real funnel
                engine.store.barrier()
                // Sessions row + honest reason + frozen files + clean live rows.
                let rows = engine.store.archivedSessions(limit: 100)
                    .filter { $0.tabId == tabId }
                guard rows.count == doomedPaneIds.count,
                      rows.allSatisfy({ $0.closeReason == SessionCloseReason.userClose.rawValue })
                else {
                    throw ProbeFailure("close archived \(rows.count)/\(doomedPaneIds.count) panes (reasons \(rows.map(\.closeReason)))")
                }
                for row in rows {
                    let dir = StateStore.archiveSessionDir(engine.archiveDir, id: row.id)
                    guard FileManager.default.fileExists(
                        atPath: dir.appendingPathComponent("scrollback.txt").path) else {
                        throw ProbeFailure("archived session \(row.id) missing frozen scrollback.txt")
                    }
                    // Kit surface round-trip: the frozen text is readable.
                    guard engine.store.archivedScrollbackText(
                        id: row.id, archiveDir: engine.archiveDir) != nil else {
                        throw ProbeFailure("archivedScrollbackText nil for \(row.id)")
                    }
                }
                for paneId in doomedPaneIds {
                    if FileManager.default.fileExists(
                        atPath: engine.scrollbackURL(for: paneId).path) {
                        throw ProbeFailure("live scrollback file survived the archive move")
                    }
                }
                let livePanes = engine.store.loadState().flatMap(\.tabs)
                    .flatMap { $0.panes.keys }
                guard doomedPaneIds.allSatisfy({ !livePanes.contains($0) }) else {
                    throw ProbeFailure("live pane rows survived the archive")
                }
                print("UIPROBE-ARCHIVE sessions=\(rows.map(\.id)) reason=user-close live_clean=true")
            }))

        // The timeline legs consume the just-archived sessions; they must
        // run between archive-on-close and forget-everything (which wipes
        // the archive by design).
        addTimelineSteps(probe,
                         doomedTabId: { doomedTabId },
                         doomedPaneIds: { doomedPaneIds },
                         doomedWorkspaceName: { doomedWorkspaceName },
                         needleCommand: needleCommand)

        // Forget Everything leaves an EMPTY archive (the amended FR-56's
        // other half: explicit Forget stays TRUE deletion). Runs LAST — it
        // wipes the isolated probe state dir's memory by design.
        probe.addStateful(ProbeStep(
            name: "forget-everything-empties-archive", timeout: 10,
            assert: { [self] in
                guard let engine = memory,
                      engine.store.archivedSessionCount() > 0 else {
                    throw ProbeFailure("archive empty before Forget Everything — leg ordering broken")
                }
                let archiveDir = engine.archiveDir
                forgetEverything()
                guard let fresh = memory else { throw ProbeFailure("no engine after forget") }
                fresh.store.barrier()
                let count = fresh.store.archivedSessionCount()
                let leftovers = (try? FileManager.default.contentsOfDirectory(
                    atPath: archiveDir.path)) ?? []
                print("UIPROBE-FORGET-EVERYTHING archive_rows=\(count) archive_files=\(leftovers.count)")
                guard count == 0, leftovers.isEmpty else {
                    throw ProbeFailure("Forget Everything left archive rows=\(count) files=\(leftovers)")
                }
                // The emptied timeline explains itself (explanatory empty
                // state), captured for the founder-taste record.
                if let runtime = extensionRuntime,
                   let ext = runtime.compiledInExtension(
                       id: TimelineExtension.extensionId) as? TimelineExtension {
                    runtime.showPanel(id: TimelineExtension.panelId)
                    ext.refreshNow()
                    let window = runtime.panelWindow(id: TimelineExtension.panelId)
                    window?.layoutIfNeeded()
                    guard let panel = ext.probePanel, panel.probeEmptyState().visible,
                          panel.probeEmptyState().title == "Your timeline is empty" else {
                        throw ProbeFailure("emptied timeline lacks its explanatory empty state")
                    }
                    probeCompositedShot(window, name: "timeline-empty")
                }
            }))
    }

    // MARK: - Timeline legs (FR-43/54: the archive train's second kit
    // consumer). Registered between archive-on-close (their fixture) and
    // forget-everything (which wipes the archive by design). Same discipline
    // as the claude-browser legs: every mutation+assertion pair runs inside
    // ONE synchronous assert block so MemoryEngine's 2 s poll never
    // interleaves with a staged snapshot.

    // swiftlint:disable:next function_body_length
    private func addTimelineSteps(_ probe: ProbeRunner,
                                  doomedTabId: @escaping () -> String?,
                                  doomedPaneIds: @escaping () -> [String],
                                  doomedWorkspaceName: @escaping () -> String?,
                                  needleCommand: String) {
        func timelineBits() throws -> (ExtensionHostRuntime, TimelineExtension) {
            guard let runtime = extensionRuntime,
                  let ext = runtime.compiledInExtension(
                      id: TimelineExtension.extensionId) as? TimelineExtension
            else { throw ProbeFailure("timeline extension not compiled in") }
            return (runtime, ext)
        }
        /// The archived rows of the archive-on-close tab, newest first.
        func doomedRows() throws -> [ArchivedSessionRow] {
            guard let engine = memory, let tabId = doomedTabId() else {
                throw ProbeFailure("timeline legs lost the archived tab")
            }
            return engine.store.archivedSessions(limit: 200)
                .filter { $0.tabId == tabId }
        }

        // Panel opens (⌘⇧T Window-menu item exists), the archived sessions
        // present as cards under a Today header, newest first, attributed to
        // their workspace by name; the content renders pixels.
        probe.addStateful(ProbeStep(
            name: "timeline-panel", timeout: 10,
            assert: {
                let (runtime, ext) = try timelineBits()
                guard let menuItem = NSApp.windowsMenu?.items
                    .first(where: { $0.title == "Timeline" }),
                      menuItem.keyEquivalent == "t",
                      menuItem.keyEquivalentModifierMask == [.command, .shift] else {
                    throw ProbeFailure("Timeline (⌘⇧T) missing from the Window menu")
                }
                runtime.showPanel(id: TimelineExtension.panelId)
                guard let window = runtime.panelWindow(id: TimelineExtension.panelId),
                      window.isVisible, let panel = ext.probePanel else {
                    throw ProbeFailure("timeline panel did not open")
                }
                ext.refreshNow()
                window.layoutIfNeeded()
                let rows = panel.probeVisibleRows()
                // Sessions lead with Today; in a restored world a parked
                // workspace's card section (FR-54, seeded by --smoke=save)
                // legitimately precedes it — but ONLY that section may.
                guard let todayIndex = rows.firstIndex(of: "header:Today") else {
                    throw ProbeFailure("timeline has no Today header: \(rows.prefix(4))")
                }
                let leading = rows[..<todayIndex]
                guard leading.allSatisfy({ $0 == "header:Parked Workspaces"
                        || $0.hasPrefix("workspace:") }) else {
                    throw ProbeFailure("unexpected rows before Today: \(Array(leading))")
                }
                let archived = try doomedRows()
                guard !archived.isEmpty else {
                    throw ProbeFailure("no archived sessions for the timeline leg")
                }
                guard let wsName = doomedWorkspaceName() else {
                    throw ProbeFailure("timeline leg lost the workspace attribution fixture")
                }
                // Newest-first: the archive-on-close sessions are the newest
                // archive rows, so the first session row is theirs — and it
                // carries the workspace attribution.
                guard rows.count > todayIndex + 1,
                      rows[todayIndex + 1] == "session:\(archived[0].id) ws=\(wsName)" else {
                    throw ProbeFailure("first card wrong: \(rows.prefix(todayIndex + 2)) expected session:\(archived[0].id) ws=\(wsName)")
                }
                for row in archived {
                    guard rows.contains("session:\(row.id) ws=\(wsName)") else {
                        throw ProbeFailure("archived session \(row.id) missing from timeline rows")
                    }
                }
                // Rendered half (§2.3): the panel content actually paints.
                guard let bmp = probeBitmap(panel.view) else {
                    throw ProbeFailure("timeline view yielded no bitmap")
                }
                try assertRendered(bmp, region: panel.view.bounds, what: "timeline panel")
                probeCompositedShot(window, name: "timeline-panel")
                print("UIPROBE-TIMELINE rows=\(rows.count) today_first=true attribution=\(wsName)")
            }))

        // Search: the FTS index over archived COMMAND history finds the
        // .hist fixture command; a garbage query shows the no-matches empty
        // state; clearing restores the full list.
        probe.addStateful(ProbeStep(
            name: "timeline-search", timeout: 10,
            assert: {
                let (runtime, ext) = try timelineBits()
                guard let panel = ext.probePanel else {
                    throw ProbeFailure("panel not built (search leg)")
                }
                guard let needlePane = doomedPaneIds().first else {
                    throw ProbeFailure("no fixture pane (search leg)")
                }
                let expected = try doomedRows().filter { $0.paneId == needlePane }
                guard expected.count == 1 else {
                    throw ProbeFailure("fixture pane archived \(expected.count) rows")
                }
                // Kit-surface truth first: the card carries the command as
                // its preview (last command wins).
                let hits = runtime.host.archive.search("timeline-probe-needle")
                guard hits.map(\.id.raw) == [String(expected[0].id)],
                      hits[0].preview == needleCommand else {
                    throw ProbeFailure("archive.search mismatch: \(hits.map { "\($0.id.raw):\($0.preview)" })")
                }
                // Panel search narrows to exactly that card.
                panel.probeSetSearch("timeline-probe-needle")
                let rows = panel.probeVisibleRows()
                guard rows.count == 2, rows[0] == "header:Today",
                      rows[1].hasPrefix("session:\(expected[0].id) ") else {
                    throw ProbeFailure("search rows wrong: \(rows)")
                }
                let window = runtime.panelWindow(id: TimelineExtension.panelId)
                window?.layoutIfNeeded()
                probeCompositedShot(window, name: "timeline-search-hit")
                panel.probeSetSearch("zzz-no-such-command")
                let empty = panel.probeEmptyState()
                guard empty.visible, empty.title == "No matches" else {
                    throw ProbeFailure("no-matches empty state absent: \(empty)")
                }
                window?.layoutIfNeeded()
                probeCompositedShot(window, name: "timeline-empty-no-matches")
                panel.probeSetSearch("")
                guard panel.probeEmptyState().visible == false,
                      panel.probeVisibleRows().count > 2 else {
                    throw ProbeFailure("clearing the search did not restore the list")
                }
                print("UIPROBE-TIMELINE-SEARCH hit=\(expected[0].id) preview_ok=true empty_state_ok=true")
            }))

        // Reopen Here: a fresh tab opens and receives the frozen scrollback
        // as a feed()-only ghost with the honest divider line.
        probe.addStateful(ProbeStep(
            name: "timeline-reopen-ghost", timeout: 10,
            assert: { [self] in
                let (_, ext) = try timelineBits()
                guard let panel = ext.probePanel else {
                    throw ProbeFailure("panel not built (reopen leg)")
                }
                guard let target = try doomedRows().first else {
                    throw ProbeFailure("no archived session to reopen")
                }
                panel.probeSetSearch("")
                guard panel.probeSelectSession(id: String(target.id)) else {
                    throw ProbeFailure("could not select archived session \(target.id)")
                }
                let before = Set(controllers.map(\.tabId))
                guard panel.probeReopenSelected() else {
                    throw ProbeFailure("Reopen Here failed")
                }
                guard let fresh = controllers.first(where: { !before.contains($0.tabId) }),
                      let pane = fresh.currentPane() else {
                    throw ProbeFailure("reopen did not open a new tab with a pane")
                }
                let text = pane.scrollbackText(maxLines: 400)
                guard text.contains("── restored — "), pane.restoredDividerCount >= 1 else {
                    throw ProbeFailure("ghost divider missing from the reopened tab")
                }
                print("UIPROBE-TIMELINE-REOPEN new_tab=\(fresh.tabId.prefix(8)) session=\(target.id) ghost_divider=true")
            }))

        // Resume: an archived claude session's card warrants Resume; the
        // action runs the SAME consent-gated stageResume flow — offer line
        // feed()-only in the new tab, command armed behind ⌘R, nothing
        // reaches the pty.
        var resumeTabId: String?
        var resumePaneId: String?
        let resumeSessionUUID = "dddd4444-timeline-probe"
        probe.addStateful(ProbeStep(
            name: "timeline-resume", timeout: 10,
            action: { [self] in
                newWindowForTab(nil)
                if let host = keyHost(), let tab = host.selectedTab {
                    resumeTabId = tab.tabId
                    resumePaneId = tab.allPanes().first?.paneId
                }
                memory?.flushSync()
            },
            condition: { [self] in
                guard let paneId = resumePaneId else { return false }
                let restored = memory?.store.loadState() ?? []
                return restored.contains { win in
                    win.tabs.contains { $0.panes[paneId] != nil }
                }
            },
            assert: { [self] in
                let (runtime, ext) = try timelineBits()
                guard let engine = memory, let tabId = resumeTabId,
                      let paneId = resumePaneId, let panel = ext.probePanel,
                      let doomed = controllers.first(where: { $0.tabId == tabId })
                else { throw ProbeFailure("resume leg lost its fixture tab") }
                // Stage the claude snapshot and close INSIDE one synchronous
                // block (writer-queue ordering lands the snapshot before the
                // archive reads it; the 2 s poll cannot interleave).
                engine.store.upsertSnapshot(paneId, exe: "claude", argv: ["claude"],
                                            pid: 0, adapter: ClaudeAdapter.name,
                                            adapterState: ["sessionId": resumeSessionUUID])
                doomed.close()
                engine.store.barrier()
                let rows = engine.store.archivedSessions(limit: 50)
                    .filter { $0.tabId == tabId }
                guard rows.count == 1 else {
                    throw ProbeFailure("resume fixture archived \(rows.count) rows")
                }
                // The kit card carries the resume warrant, resolved core-side.
                guard let card = runtime.host.archive
                    .query(ArchiveQuery(limit: 50))
                    .first(where: { $0.id.raw == String(rows[0].id) }),
                      card.claudeSessionId?.raw == resumeSessionUUID,
                      card.kind == .claude else {
                    throw ProbeFailure("archived claude card lacks the resume warrant")
                }
                ext.refreshNow()
                guard panel.probeSelectSession(id: String(rows[0].id)) else {
                    throw ProbeFailure("could not select the claude card")
                }
                let actions = panel.probeActionState()
                guard actions.resumeHidden == false else {
                    throw ProbeFailure("Resume hidden on a claude card")
                }
                let before = Set(controllers.map(\.tabId))
                guard panel.probeResumeSelected() else {
                    throw ProbeFailure("Resume failed to stage")
                }
                guard let fresh = controllers.first(where: { !before.contains($0.tabId) }),
                      let pane = fresh.currentPane() else {
                    throw ProbeFailure("resume did not open a new tab")
                }
                let expectedCommand = "claude --resume \(resumeSessionUUID)"
                guard pane.pendingResumeCommand == expectedCommand else {
                    throw ProbeFailure("pendingResumeCommand=\(pane.pendingResumeCommand ?? "nil") expected \(expectedCommand)")
                }
                let text = pane.scrollbackText(maxLines: 400)
                guard text.contains("press ⌘R to type: \(expectedCommand)") else {
                    throw ProbeFailure("consent-gated offer line missing from the resumed tab")
                }
                guard text.contains("── restored — ") else {
                    throw ProbeFailure("resume tab missing the ghost divider")
                }
                print("UIPROBE-TIMELINE-RESUME card=\(rows[0].id) offer_feed_only=true resume_warrant=true")
            }))

        // Per-card Forget: TRUE deletion of exactly that session — row, FTS
        // entry, frozen files — while every other archived session survives.
        probe.addStateful(ProbeStep(
            name: "timeline-forget-card", timeout: 10,
            assert: { [self] in
                let (runtime, ext) = try timelineBits()
                guard let engine = memory, let panel = ext.probePanel else {
                    throw ProbeFailure("panel not built (forget leg)")
                }
                guard let needlePane = doomedPaneIds().first,
                      let target = try doomedRows().first(where: { $0.paneId == needlePane })
                else { throw ProbeFailure("forget leg lost its target session") }
                let countBefore = engine.store.archivedSessionCount()
                let targetDir = StateStore.archiveSessionDir(engine.archiveDir,
                                                             id: target.id)
                guard FileManager.default.fileExists(atPath: targetDir.path) else {
                    throw ProbeFailure("target session has no archive dir to delete")
                }
                panel.probeSetSearch("")
                guard panel.probeSelectSession(id: String(target.id)),
                      panel.probeForgetSelected() else {
                    throw ProbeFailure("could not Forget the selected card")
                }
                engine.store.barrier()
                guard engine.store.archivedSession(id: target.id) == nil else {
                    throw ProbeFailure("forgotten session row survived")
                }
                guard !FileManager.default.fileExists(atPath: targetDir.path) else {
                    throw ProbeFailure("forgotten session's frozen files survived")
                }
                guard engine.store.archivedSessionCount() == countBefore - 1 else {
                    throw ProbeFailure("Forget deleted more than one session (\(countBefore) → \(engine.store.archivedSessionCount()))")
                }
                guard runtime.host.archive.search("timeline-probe-needle").isEmpty else {
                    throw ProbeFailure("FTS entry survived the per-card Forget")
                }
                ext.refreshNow()
                guard !panel.probeVisibleRows()
                    .contains(where: { $0.hasPrefix("session:\(target.id) ") }) else {
                    throw ProbeFailure("forgotten card still rendered")
                }
                print("UIPROBE-TIMELINE-FORGET session=\(target.id) rows=\(countBefore)→\(countBefore - 1) fts_clean=true files_clean=true")
            }))

        // FR-54: a parked workspace is one reopenable card; opening it runs
        // the standard unpark funnel (journal → resurrect).
        var parkedWorkspaceId: String?
        var previousWorkspaceId: String?
        probe.addStateful(ProbeStep(
            name: "timeline-parked-workspace", timeout: 10,
            action: { [self] in
                guard let engine = memory else { return }
                previousWorkspaceId = activeWorkspaceId
                parkedWorkspaceId = engine.store.createWorkspace(
                    name: "TimelinePark", color: "#0a84ff")
                if let id = parkedWorkspaceId {
                    engine.store.setWorkspaceParked(id, parked: true)
                }
                engine.store.barrier()
            },
            assert: { [self] in
                let (runtime, ext) = try timelineBits()
                guard let engine = memory, let panel = ext.probePanel,
                      let parkedId = parkedWorkspaceId,
                      let previousId = previousWorkspaceId else {
                    throw ProbeFailure("parked-workspace fixture missing")
                }
                // Kit surface: the parked workspace lists as a card.
                guard runtime.host.workspace.parkedWorkspaces()
                    .contains(where: { $0.id.raw == parkedId }) else {
                    throw ProbeFailure("parkedWorkspaces does not list the fixture")
                }
                ext.refreshNow()
                let rows = panel.probeVisibleRows()
                // The parked section leads; the fixture's card sits in it
                // (a restored world's seed may park workspaces of its own —
                // switcher order within the section).
                guard rows.first == "header:Parked Workspaces",
                      let cardIndex = rows.firstIndex(of: "workspace:TimelinePark"),
                      let todayIndex = rows.firstIndex(of: "header:Today"),
                      cardIndex < todayIndex else {
                    throw ProbeFailure("parked card not in the leading section: \(rows.prefix(5))")
                }
                guard panel.probeSelectWorkspace(name: "TimelinePark") else {
                    throw ProbeFailure("could not select the parked card")
                }
                guard panel.probeActionState().reopenTitle == "Open Workspace" else {
                    throw ProbeFailure("primary action did not follow the workspace card")
                }
                guard panel.probeOpenSelectedWorkspace() else {
                    throw ProbeFailure("openWorkspace refused the parked card")
                }
                guard activeWorkspaceId == parkedId,
                      engine.store.listWorkspaces()
                          .first(where: { $0.id == parkedId })?.isParked == false,
                      controllers.contains(where: { $0.workspaceId == parkedId }) else {
                    throw ProbeFailure("opening the parked card did not unpark+present it")
                }
                // Unparked → its card leaves the timeline.
                ext.refreshNow()
                guard !panel.probeVisibleRows().contains("workspace:TimelinePark") else {
                    throw ProbeFailure("unparked workspace still renders as a parked card")
                }
                switchToWorkspace(previousId)  // leave the world as found
                print("UIPROBE-TIMELINE-PARKED workspace=\(parkedId.prefix(8)) reopened=true card_cleared=true")
            }))
    }

    // MARK: - Hidden-window GPU surfaces (founder 2026-09-21: a 1.0 GB
    // instance whose 442 MB of IOSurface belonged to windows nobody could
    // see). FR-59 keeps hidden workspaces' ptys and processes alive; it must
    // NOT keep their window-sized GPU drawables resident.

    /// Cross-phase state for the single `hidden-windows-release-surfaces`
    /// step (the leg is a timed sequence, unlike most).
    private final class HiddenSurfaceProbe {
        var settled = false
        var skipped = false
        var failure: String?
        var workspaces: [String] = []
        var startWorkspace = ""
        var hosts: [WindowHostController] = []
        var framesBefore: [NSRect] = []
        var framesAfter: [NSRect] = []
        var baselineBytes: UInt64 = 0
        /// One entry per present/release cycle: the hidden state it started
        /// from, the presented state, and the hidden state it ended at.
        var cycles: [(from: UInt64, before: UInt64, after: UInt64)] = []
        var churnStartBytes: UInt64 = 0
        var churnBytes: UInt64 = 0
        var expectedBytes: Double = 0
        var rendered = false
        /// The cycle with the clearest signal — the one the verdict reads.
        var best: (from: UInt64, before: UInt64, after: UInt64) {
            cycles.max { bump($0) < bump($1) } ?? (0, 0, 0)
        }
        func released(_ cycle: (from: UInt64, before: UInt64, after: UInt64)) -> Double {
            Double(cycle.before) - Double(cycle.after)
        }
        func cost(_ cycle: (from: UInt64, before: UInt64, after: UInt64)) -> Double {
            Double(cycle.before) - Double(cycle.from)
        }
        /// THE statistic, and the reason this leg is not a coin flip: a
        /// released window has no drawables, so presenting it must ALLOCATE
        /// and hiding it must FREE — the cycle's footprint has to rise above
        /// the settled hidden states on BOTH sides of it. Taking the smaller
        /// of the two rises is what makes the reading immune to the slow
        /// downward drift this process shows over a probe run: drift moves
        /// `from -> before` and `before -> after` the same way, so it can
        /// only ever cancel out here, while a real allocate/free moves them
        /// in opposite directions. Measured with the release stubbed out,
        /// 11 MB of drift landed inside one cycle's hide window and read as
        /// a 10.8 MB "release" — this statistic read -0.1 MB for the same
        /// cycle and refused it.
        func bump(_ cycle: (from: UInt64, before: UInt64, after: UInt64)) -> Double {
            min(cost(cycle), released(cycle))
        }
        var beforeBytes: UInt64 { best.before }
        var afterBytes: UInt64 { best.after }
        var releasedBytes: Double { released(best) }
        /// What presenting the (released) windows cost in that same cycle,
        /// measured against the settled hidden state it started from.
        var presentedCost: Double { cost(best) }
        var bestBump: Double { bump(best) }
        var framesStable: Bool {
            framesBefore.count == framesAfter.count
                && zip(framesBefore, framesAfter).allSatisfy { $0 == $1 }
        }
    }

    // swiftlint:disable:next function_body_length
    private func addHiddenWindowMemorySteps(_ probe: ProbeRunner) {
        let state = HiddenSurfaceProbe()
        func mb(_ bytes: Double) -> String { String(format: "%.1f", bytes / (1024 * 1024)) }

        probe.addStateful(ProbeStep(
            name: "hidden-windows-release-surfaces", timeout: 150,
            action: { [self] in
                guard config.workspaceBar else {
                    state.skipped = true
                    state.settled = true
                    return
                }
                state.startWorkspace = activeWorkspaceId
                for i in 0..<3 {
                    guard let id = createWorkspace(named: "HiddenSurfaces-\(i)") else {
                        state.failure = "createWorkspace failed"
                        state.settled = true
                        return
                    }
                    state.workspaces.append(id)
                }
                // Visit each in turn: every one materializes a window of its
                // own, and each visit hides the one before it — exactly the
                // founder's ten-workspace shape, at three.
                func visit(_ index: Int) {
                    guard index < state.workspaces.count else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { measure() }
                        return
                    }
                    switchToWorkspace(state.workspaces[index])
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { visit(index + 1) }
                }
                func measure() {
                    // Every host that is not presenting the active workspace.
                    state.hosts = hosts.filter {
                        $0.window != nil
                            && $0.workspaceId != self.activeWorkspaceId
                    }
                    guard state.hosts.count >= 3 else {
                        state.failure = "only \(state.hosts.count) hidden hosts after three switches"
                        state.settled = true
                        return
                    }
                    state.framesBefore = state.hosts.compactMap { $0.window?.frame }
                    state.expectedBytes = state.hosts
                        .compactMap { $0.window.map(probeWindowDrawableBytes) }
                        .min() ?? 0
                    // BASELINE: the hidden steady state the switches left.
                    // Settled, not read once — the leg that runs just before
                    // this one (the remote end-to-end teardown) and the three
                    // switches themselves leave tens of MB draining for
                    // seconds, and an unsettled baseline read as "-52 MB of
                    // presenting cost" on a loaded machine (2026-09-21).
                    settle { bytes in
                        state.baselineBytes = bytes
                        cycle(0, from: bytes)
                    }
                }
                // ONE present/release cycle, repeated up to three times.
                // Presenting three windows costs ~5 MB of real drawables and
                // warms ~60 MB of something else (glyph and compositor
                // scratch) that drains in steps for up to ten seconds.
                // Settling handles that; the repeat is the belt to its
                // braces, since a later cycle runs against an already-warm
                // allocator. A stubbed release returns nothing in ANY cycle,
                // so repeating cannot manufacture a pass — it only removes
                // the one-in-three chance that a slow drain hid a real one.
                func cycle(_ index: Int, from: UInt64) {
                    // BEFORE: the same windows with their drawables resident.
                    // Presenting a released window re-allocates them; quiet
                    // runs keep the windows offscreen, so nothing appears.
                    for host in state.hosts {
                        host.restoreGPUSurfaces()
                        host.window?.orderFront(nil)
                        host.window?.displayIfNeeded()
                    }
                    settle { before in
                        // AFTER: the same windows through the REAL hide path.
                        for host in state.hosts { host.orderOutReleasingSurfaces() }
                        settle { after in
                            let measured = (from: from, before: before, after: after)
                            state.cycles.append(measured)
                            if state.bump(measured) >= state.expectedBytes || index >= 2 {
                                switchBack()
                            } else {
                                cycle(index + 1, from: after)
                            }
                        }
                    }
                }
                /// Samples the footprint every 0.3 s and reports the LOWEST
                /// reading once it has stopped falling for twenty samples (or
                /// after sixty). Both numbers come off measured curves, not
                /// taste: presenting three windows drains in a staircase
                /// whose plateaus run as long as SIXTEEN samples before the
                /// next step lands, and the whole drain takes thirty-five.
                /// A six-sample rule exited on those plateaus and read
                /// anything from 0.4 MB to 64 MB for the SAME release. The
                /// lowest reading rather than the last, because this
                /// footprint only falls as memory drains — an upward blip is
                /// some other allocation arriving, not this one failing.
                func settle(_ done: @escaping (UInt64) -> Void) {
                    func poll(best: UInt64, stable: Int, samples: Int) {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            let now = probePhysFootprint() ?? 0
                            let improved = now + 512 * 1024 < best
                            let stableNow = improved ? 0 : stable + 1
                            if stableNow >= 20 || samples >= 60 {
                                done(min(now, best))
                            } else {
                                poll(best: min(now, best), stable: stableNow,
                                     samples: samples + 1)
                            }
                        }
                    }
                    poll(best: .max, stable: 0, samples: 0)
                }
                func switchBack() {
                    switchToWorkspace(state.startWorkspace)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { finish() }
                }
                func finish() {
                    state.framesAfter = state.hosts.compactMap { $0.window?.frame }
                    if let host = self.hosts.first(where: { $0.window?.isVisible == true }),
                       let tab = host.selectedTab,
                       let bmp = probeBitmap(tab.paneRoot) {
                        state.rendered = (try? assertRendered(
                            bmp, region: CGRect(origin: .zero, size: bmp.size),
                            what: "pane after switch-back")) != nil
                    }
                    churn(0)
                }
                // Switching must not ACCUMULATE either: each switch snapshots
                // the outgoing content into a window-sized overlay image
                // (WindowHost.beginContentCrossfade) and re-homes whole tab
                // sets, so a per-switch leak would compound over a founder's
                // day. The FIRST switch back legitimately costs the visible
                // window a full re-render, so the baseline is taken after
                // four switches and compared with the twenty-fourth. Measured
                // over 48 rounds the curve is flat (133 MB at round 4, 127 MB
                // at round 48) — no per-switch accumulation on this path.
                func churn(_ round: Int) {
                    if round == 4 { state.churnStartBytes = probePhysFootprint() ?? 0 }
                    guard round < 24 else {
                        state.churnBytes = probePhysFootprint() ?? 0
                        state.settled = true
                        return
                    }
                    let target = round.isMultiple(of: 2)
                        ? state.workspaces[0] : state.startWorkspace
                    switchToWorkspace(target)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        churn(round + 1)
                    }
                }
                visit(0)
            },
            condition: { state.settled },
            assert: { [self] in
                defer { for id in state.workspaces { forgetWorkspace(id) } }
                guard !state.skipped else {
                    probe.skipLine(step: "hidden-windows-release-surfaces",
                                   reason: "workspace_bar=false")
                    return
                }
                if let failure = state.failure { throw ProbeFailure(failure) }
                print("UIPROBE-HIDDEN-SURFACES before_mb=\(mb(Double(state.beforeBytes))) after_mb=\(mb(Double(state.afterBytes))) released_mb=\(mb(state.releasedBytes)) frames_stable=\(state.framesStable)")
                print("UIPROBE-HIDDEN-SURFACES-DETAIL hidden_windows=\(state.hosts.count) baseline_mb=\(mb(Double(state.baselineBytes))) expected_per_window_mb=\(mb(state.expectedBytes)) pane_rendered=\(state.rendered) switch_churn_mb=\(mb(Double(state.churnStartBytes)))->\(mb(Double(state.churnBytes)))")
                print("UIPROBE-HIDDEN-SURFACES-CYCLES \(state.cycles.map { "\(mb(Double($0.from)))/\(mb(Double($0.before)))/\(mb(Double($0.after)))" })")
                guard state.expectedBytes > 0 else {
                    throw ProbeFailure("no drawable size for the hidden windows")
                }
                guard !state.cycles.isEmpty else {
                    throw ProbeFailure("no present/release cycle completed")
                }
                // FLOOR: one window's single-buffer drawable. Calibrated
                // against the stubbed-out release, where hidden windows keep
                // every byte and the bump is zero (measured -0.1 and -0.0 MB)
                // in every cycle. With the release in place the same three
                // 980x640 windows bump 10-15 MB against a 2.4 MB floor, so
                // this separates behavior from noise by ~4x.
                let floorBytes = state.expectedBytes
                print("UIPROBE-HIDDEN-SURFACES-PRESENT cost_mb=\(mb(state.presentedCost)) bump_mb=\(mb(state.bestBump)) floor_mb=\(mb(floorBytes))")
                guard state.bestBump >= floorBytes else {
                    throw ProbeFailure("across \(state.cycles.count) cycles the best showed presenting \(state.hosts.count) hidden windows cost \(mb(state.presentedCost)) MB and hiding them returned \(mb(state.releasedBytes)) MB — under one window's \(mb(floorBytes)) MB drawable on one side or the other, so they were holding their drawables while hidden")
                }
                guard state.framesStable else {
                    throw ProbeFailure("FR-59: window frames moved across the hide/show round trip \(state.framesBefore) -> \(state.framesAfter)")
                }
                guard state.rendered else {
                    throw ProbeFailure("the pane did not render after switching back")
                }
                // Per-switch accumulation: twenty more switches must not move
                // the footprint. A leaked window-sized snapshot per switch
                // would be an order of magnitude past this ceiling.
                let churnCeiling = Double(state.churnStartBytes) + floorBytes * 9
                guard Double(state.churnBytes) <= churnCeiling else {
                    throw ProbeFailure("twenty switches grew the footprint to \(mb(Double(state.churnBytes))) MB from \(mb(Double(state.churnStartBytes))) MB — something accumulates per switch")
                }
            },
            onFailure: { [self] in
                // Which half failed: did the hide path not release (the
                // content views would still be showing), or did the window
                // server not give the memory back?
                print("UIPROBE-HIDDEN-SURFACES-STATE released_flags=\(state.hosts.map(\.surfacesReleased))")
                print("UIPROBE-HIDDEN-SURFACES before_mb=\(mb(Double(state.beforeBytes))) after_mb=\(mb(Double(state.afterBytes))) released_mb=\(mb(state.releasedBytes)) frames_stable=\(state.framesStable)")
                print("UIPROBE-HIDDEN-SURFACES-DETAIL hidden_windows=\(state.hosts.count) baseline_mb=\(mb(Double(state.baselineBytes))) expected_per_window_mb=\(mb(state.expectedBytes)) pane_rendered=\(state.rendered) switch_churn_mb=\(mb(Double(state.churnStartBytes)))->\(mb(Double(state.churnBytes)))")
                print("UIPROBE-HIDDEN-SURFACES-CYCLES \(state.cycles.map { "\(mb(Double($0.from)))/\(mb(Double($0.before)))/\(mb(Double($0.after)))" })")
                for id in state.workspaces { forgetWorkspace(id) }
            }))
    }

    // MARK: - Workspace close + tab gestures (keep-list: FR-56 forget at the
    // gesture, real button/sheet event routing, identity-preserving re-homing)

    private func addWorkspaceCloseSteps(_ probe: ProbeRunner,
                                        probeWorkspaceId: @escaping () -> String?) {
        probe.addStateful(ProbeStep(
            name: "workspace-close-setup", timeout: 8,
            action: { [self] in
                guard let probeWs = probeWorkspaceId() else {
                    probeFail("no Probe workspace (last-tab-close leg)")
                }
                switchToWorkspace(probeWs)
            },
            condition: { [self] in
                guard let probeWs = probeWorkspaceId() else { return false }
                return activeWorkspaceId == probeWs
                    && controllers.contains { $0.workspaceId == probeWs }
            },
            assert: { [self] in
                guard let probeWs = probeWorkspaceId(),
                      memory?.store.listWorkspaces()
                          .contains(where: { $0.id == probeWs }) == true,
                      let doomed = controllers.first(where: { $0.workspaceId == probeWs })
                else { throw ProbeFailure("Probe workspace not presented for last-tab close") }
                doomed.close()  // user close of the workspace's only tab
            }))
        probe.addStateful(ProbeStep(
            name: "workspace-close-surfaces-default", timeout: 8,
            condition: { [self] in
                guard let probeWs = probeWorkspaceId(), let store = memory?.store
                else { return false }
                return store.listWorkspaces().contains { $0.id == probeWs && $0.isParked }
                    && store.listWorkspaces().contains { $0.id == StateStore.defaultWorkspaceId }
                    && activeWorkspaceId == StateStore.defaultWorkspaceId
                    && hosts.contains { $0.window?.isVisible == true }
            },
            assert: { [self] in
                let list = memory?.store.listWorkspaces() ?? []
                let names = list.map { $0.name }
                let probe = list.first { $0.id == probeWorkspaceId() }
                print("UIPROBE-WSCLOSE probe_parked=\(probe?.isParked == true) probe_name_kept=\(probe?.name == "Probe") probe_removed=false default_kept=true surfaced_default=true visible_window=true names=\(names)")
            },
            onFailure: { [self] in
                guard let probeWs = probeWorkspaceId(), let store = memory?.store else { return }
                let list = store.listWorkspaces()
                print("UIPROBE-WSCLOSE probe_removed=\(!list.contains { $0.id == probeWs }) default_kept=\(list.contains { $0.id == StateStore.defaultWorkspaceId }) surfaced_default=\(activeWorkspaceId == StateStore.defaultWorkspaceId) visible_window=\(hosts.contains { $0.window?.isVisible == true }) names=\(list.map { $0.name })")
            }))
    }

    // -----------------------------------------------------------------
    // Quake-style drop-down terminal (founder ask 2026-09-09). The hotkey
    // itself is never registered in automated runs (a real system-wide
    // hotkey would fire into the founder's session); the legs drive the
    // controller the hotkey drives. Quiet runs place the panel on a virtual
    // off-screen "screen", so frames are asserted against the same
    // DropdownLayout math with that screen — geometry, not pixels.
    // -----------------------------------------------------------------
    private func addDropdownSteps(_ probe: ProbeRunner) {
        func dropdownConfig(edge: String = "top", width: Double = 1.0, height: Double = 0.5,
                            align: String = "center", hideOnFocusLoss: Bool = true) -> Config {
            var c = config
            c.dropdownEnabled = true
            c.dropdownHotkey = "ctrl+`"
            c.dropdownEdge = edge
            c.dropdownWidth = width
            c.dropdownHeight = height
            c.dropdownAlign = align
            c.dropdownHideOnFocusLoss = hideOnFocusLoss
            c.dropdownAnimationMs = 0
            return c
        }
        func frameString(_ f: NSRect) -> String {
            "\(Int(f.origin.x)),\(Int(f.origin.y)),\(Int(f.width)),\(Int(f.height))"
        }
        func visibleHosts() -> [WindowHostController] {
            hosts.filter { $0.window?.isVisible == true }
        }
        var panelTab: TerminalWindowController?
        var windowHost: WindowHostController?
        var windowFrame = NSRect.zero
        var controllersBefore = 0
        let originalConfig = config

        // Spec 2026-10-02 §5/§7 (founder: "if you select quake style it
        // should be that window with all the current tabs and workspaces"):
        // switching the mode ON turns the window already on screen into the
        // panel — the SAME host, the same tabs, no new tab or shell — at the
        // configured frame, floating, unmovable, traffic lights hidden, and
        // it is the only memterm window on screen. No hotkey registers here.
        probe.add(ProbeStep(
            name: "dropdown-show", timeout: 10,
            action: { [self] in
                windowHost = keyHost()
                windowFrame = windowHost?.window?.frame ?? .zero
                controllersBefore = controllers.count
                applyConfigLive(dropdownConfig())
            },
            condition: { [self] in
                dropdown.panelHost?.window?.isVisible == true
            },
            assert: { [self] in
                guard let host = dropdown.panelHost, let window = host.window else {
                    throw ProbeFailure("no drop-down panel after enabling the mode")
                }
                panelTab = host.selectedTab
                let expected = dropdown.targetFrame(config)
                let off = max(abs(window.frame.minX - expected.minX), abs(window.frame.minY - expected.minY),
                              abs(window.frame.width - expected.width), abs(window.frame.height - expected.height))
                let lightsHidden = window.standardWindowButton(.closeButton)?.isHidden != false
                let visible = visibleHosts()
                print("UIPROBE-DROPDOWN show=true same_window=\(host === windowHost) tabs_before=\(controllersBefore) tabs_after=\(controllers.count) visible_windows=\(visible.count) frame=\(frameString(window.frame)) expected_off=\(String(format: "%.1f", off)) level_floating=\(window.level == .floating) movable=\(window.isMovable) lights_hidden=\(lightsHidden) resting=\(host.restingFrame.map(frameString) ?? "nil") hotkey_registered=\(dropdown.probeRegisteredHotkey ?? "none")")
                guard host === windowHost else {
                    throw ProbeFailure("quake style built a second window instead of presenting the one on screen")
                }
                guard controllers.count == controllersBefore else {
                    throw ProbeFailure("enabling quake style opened a tab (\(controllersBefore) → \(controllers.count))")
                }
                guard visible.count == 1, visible[0] === host else {
                    throw ProbeFailure("\(visible.count) memterm windows visible with quake style on")
                }
                guard host.workspaceId == activeWorkspaceId, off <= 1 else {
                    throw ProbeFailure("panel geometry wrong: off=\(off) ws=\(host.workspaceId ?? "nil")")
                }
                guard window.level == .floating, !window.isMovable, lightsHidden else {
                    throw ProbeFailure("panel must float, not move, and hide its traffic lights")
                }
                guard host.restingFrame.map(frameString) == frameString(windowFrame) else {
                    throw ProbeFailure("the window's resting frame was not kept (\(host.restingFrame.map(frameString) ?? "nil") vs \(frameString(windowFrame)))")
                }
                guard dropdown.probeRegisteredHotkey == nil else {
                    throw ProbeFailure("a global hotkey was registered inside an automated run")
                }
            }))

        // Founder bug 2026-11-23: tab clicks in the drop-down only sometimes
        // landed. With the bar on top, then in a sidebar (strip = top row).
        // The click leg is about an INACTIVE panel's first click, not focus
        // loss: handing focus away from a key panel with hide_on_focus_loss
        // on slides it off screen (gate 406dc91: "hits NSThemeFrame").
        probe.add(ProbeStep(
            name: "dropdown-tab-clicks-keep-panel",
            action: { [self] in applyConfigLive(dropdownConfig(hideOnFocusLoss: false)) },
            condition: { [self] in !config.dropdownHideOnFocusLoss }))
        addQuietDeactivateStep(probe, before: "dropdown-tab-clicks")
        probe.add(ProbeStep(
            name: "dropdown-tab-clicks-panel-locked",
            assert: { [self] in
                guard let panel = dropdown.panelHost, let window = panel.window, let strip = panel.tabStrip
                else { throw ProbeFailure("no panel") }
                // Founder bug 2026-11-30: dragging empty strip space moved
                // the locked panel (snapped back on the next switch). Press
                // (single and double) on BOTH background handlers; count the
                // calls that reached AppKit's drag/zoom.
                func pressBackgrounds() -> Int {
                    let before = TabStripView.probeWindowMoveCalls
                    for view in [strip as NSView, strip.probeBackgroundContent] {
                        for clicks in [1, 2] {
                            guard let event = NSEvent.mouseEvent(
                                with: .leftMouseDown, location: NSPoint(x: 2, y: 2), modifierFlags: [],
                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                context: nil, eventNumber: 0, clickCount: clicks, pressure: 1) else { continue }
                            view.mouseDown(with: event)
                        }
                    }
                    return TabStripView.probeWindowMoveCalls - before
                }
                let lockedCalls = pressBackgrounds()
                // Control: the same presses on a movable window do reach AppKit.
                window.isMovable = true
                let movableCalls = pressBackgrounds()
                window.isMovable = false
                print("UIPROBE-DROPDOWN panel_background_moves=\(lockedCalls) movable_control_moves=\(movableCalls)")
                guard lockedCalls == 0 else { throw ProbeFailure("a press on the panel's empty strip space reaches the window drag/zoom") }
                guard movableCalls == 4 else { throw ProbeFailure("control: the background handlers did not reach drag/zoom on a movable window (\(movableCalls)/4)") }
            }))
        probe.add(ProbeStep(
            name: "dropdown-tab-clicks",
            assert: { [self] in
                defer { applyConfigLive(dropdownConfig()) }
                guard let host = dropdown.panelHost else { throw ProbeFailure("no panel") }
                try ensureTabs(3, in: host, label: "dropdown")
                try assertTabStripClicks(host, label: "dropdown-top-bar")
                guard originalConfig.workspaceBar else { return }
                var side = dropdownConfig(hideOnFocusLoss: false)
                side.workspaceBarPosition = .left
                applyConfigLive(side)
                try assertTabStripClicks(host, label: "dropdown-sidebar")
            }))

        // Toggle OFF: slides off its edge and orders out; the host and its
        // live tabs stay (the panel is hidden, not closed).
        probe.add(ProbeStep(
            name: "dropdown-hide", timeout: 8,
            action: { [self] in dropdown.toggle() },
            condition: { [self] in dropdown.panelHost?.window?.isVisible == false },
            assert: { [self] in
                guard let host = dropdown.panelHost, let window = host.window, let tab = panelTab else {
                    throw ProbeFailure("panel host vanished on hide")
                }
                let hidden = DropdownLayout.hiddenFrame(target: dropdown.targetFrame(config),
                                                        screen: dropdown.screenFrame(config),
                                                        edge: DropdownLayout.Edge(rawValue: config.dropdownEdge) ?? .top)
                let parked = abs(window.frame.minY - hidden.minY) <= 1 && abs(window.frame.minX - hidden.minX) <= 1
                let alive = controllers.contains { $0 === tab } && host.tabs.contains { $0 === tab }
                    && tab.allPanes().first?.process?.running == true
                print("UIPROBE-DROPDOWN hide=true parked_off_edge=\(parked) tab_alive=\(alive) still_panel=\(host.isPanel)")
                guard parked, alive, host.isPanel else { throw ProbeFailure("hide must park off-edge and keep the tab live") }
            }))

        // Every edge and placement lands where DropdownLayout says.
        probe.add(ProbeStep(
            name: "dropdown-edges",
            assert: { [self] in
                for (edge, width, height, align) in [("left", 0.35, 1.0, "center"), ("right", 0.4, 0.8, "center"),
                                                     ("top", 0.5, 0.4, "left"), ("top", 0.6, 0.3, "right")] {
                    applyConfigLive(dropdownConfig(edge: edge, width: width, height: height, align: align))
                    dropdown.show()
                    guard let window = dropdown.panelHost?.window, window.isVisible else {
                        throw ProbeFailure("edge \(edge): panel not shown")
                    }
                    let expected = dropdown.targetFrame(config)
                    let off = max(abs(window.frame.minX - expected.minX), abs(window.frame.minY - expected.minY),
                                  abs(window.frame.width - expected.width), abs(window.frame.height - expected.height))
                    print("UIPROBE-DROPDOWN edge=\(edge) align=\(align) size=\(width)x\(height) frame=\(frameString(window.frame)) off=\(String(format: "%.1f", off))")
                    guard off <= 1 else { throw ProbeFailure("edge \(edge) align \(align): frame off by \(off)") }
                    dropdown.hide()
                    guard window.isVisible == false else { throw ProbeFailure("edge \(edge): hide left it visible") }
                }
                applyConfigLive(dropdownConfig())
            }))

        // hide_on_focus_loss: another window taking key slides the panel away;
        // with the option off it stays. There is no second memterm window to
        // take key any more (one window), so visible runs use a scratch
        // window; quiet runs are never the ACTIVE app, so a real key-window
        // transition may not happen — they drive the delegate entry point.
        var scratch: NSWindow?
        var realKeyPath = false
        func loseFocus() {
            realKeyPath = false
            if ProbeSupport.visible {
                let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 200, height: 120),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.makeKeyAndOrderFront(nil)
                scratch = window
                // While the person is using another app, macOS will not make
                // a memterm window key, so the real transition cannot happen;
                // fall back to the delegate entry point it would call.
                realKeyPath = window.isKeyWindow
                if realKeyPath { return }
            }
            if let panel = dropdown.panelHost { dropdown.panelResignedKey(panel) }
        }
        probe.add(ProbeStep(
            name: "dropdown-focus-loss", timeout: 8,
            action: { [self] in
                dropdown.show()
                loseFocus()
            },
            condition: { [self] in dropdown.panelHost?.window?.isVisible == false },
            assert: { [self] in
                scratch?.close()
                scratch = nil
                print("UIPROBE-DROPDOWN focus_loss_hides=true real_key_path=\(realKeyPath)")
                applyConfigLive(dropdownConfig(hideOnFocusLoss: false))
                dropdown.show()
                loseFocus()
                let stayed = dropdown.panelHost?.window?.isVisible == true
                scratch?.close()
                scratch = nil
                print("UIPROBE-DROPDOWN focus_loss_off_stays=\(stayed)")
                guard stayed else { throw ProbeFailure("hide_on_focus_loss=false must keep the panel") }
                dropdown.hide()
                applyConfigLive(dropdownConfig())
            }))

        // Double-tap trigger: with "double-tap ctrl", two clean quick taps
        // fed into the controller toggle the panel; slow taps and a
        // shortcut in between (⌃C) do not; no event tap runs in a probe.
        probe.add(ProbeStep(
            name: "dropdown-double-tap",
            assert: { [self] in
                var c = dropdownConfig()
                c.dropdownHotkey = "double-tap ctrl"
                applyConfigLive(c)
                guard dropdown.probeTrigger == "double-tap ctrl", !dropdown.doubleTapIsGlobal else {
                    throw ProbeFailure("double-tap trigger not honored (trigger=\(dropdown.probeTrigger ?? "nil") global=\(dropdown.doubleTapIsGlobal))")
                }
                let wasShowing = dropdown.isShowing
                let t0: TimeInterval = 100
                dropdown.tap(.control, pressed: true, at: t0)
                dropdown.tap(.control, pressed: false, at: t0 + 0.05)
                dropdown.tap(.control, pressed: true, at: t0 + 0.2)
                dropdown.tap(.control, pressed: false, at: t0 + 0.25)
                let toggled = dropdown.isShowing != wasShowing
                // Slow taps: nothing.
                let before = dropdown.isShowing
                dropdown.tap(.control, pressed: true, at: t0 + 2)
                dropdown.tap(.control, pressed: false, at: t0 + 2.1)
                dropdown.tap(.control, pressed: true, at: t0 + 3)
                dropdown.tap(.control, pressed: false, at: t0 + 3.1)
                let slowStayed = dropdown.isShowing == before
                // ⌃C between taps: a shortcut, not a tap.
                dropdown.tap(.control, pressed: true, at: t0 + 5)
                dropdown.otherKey()
                dropdown.tap(.control, pressed: false, at: t0 + 5.1)
                dropdown.tap(.control, pressed: true, at: t0 + 5.2)
                dropdown.tap(.control, pressed: false, at: t0 + 5.25)
                let shortcutStayed = dropdown.isShowing == before
                // A different modifier's tap never counts.
                dropdown.tap(.option, pressed: true, at: t0 + 7)
                dropdown.tap(.option, pressed: false, at: t0 + 7.05)
                dropdown.tap(.option, pressed: true, at: t0 + 7.1)
                dropdown.tap(.option, pressed: false, at: t0 + 7.15)
                let otherStayed = dropdown.isShowing == before
                print("UIPROBE-DROPDOWN double_tap_toggles=\(toggled) slow_ignored=\(slowStayed) shortcut_ignored=\(shortcutStayed) other_key_ignored=\(otherStayed) global_tap=\(dropdown.doubleTapIsGlobal)")
                guard toggled, slowStayed, shortcutStayed, otherStayed else {
                    throw ProbeFailure("double-tap recognition wrong")
                }
                if dropdown.isShowing { dropdown.hide() }
                applyConfigLive(dropdownConfig())
            }))

        // Settings size fields (founder 2026-09-09: "nothing works unless we
        // hit enter", "we can enter letters"): typing digits through the
        // real field editor applies WITHOUT Enter; letters never land.
        probe.add(ProbeStep(
            name: "dropdown-settings-size-typing",
            assert: { [self] in
                let settings = SettingsWindowController(app: self)
                let typed = settings.probeTypeDropdownWidth("40")
                let letters = settings.probeTypeDropdownWidth("ab")
                print("UIPROBE-DROPDOWN settings_typed_field=\(typed.field) width_after_typing=\(typed.width) letters_field=\"\(letters.field)\" width_after_letters=\(letters.width)")
                let speed = settings.probeSetDropdownSpeed(320)
                print("UIPROBE-DROPDOWN speed_readout=\(speed.readout) speed_config_ms=\(speed.configMs)")
                settings.window?.orderOut(nil)
                guard speed.readout == "320 ms", speed.configMs == 320 else {
                    throw ProbeFailure("slide speed slider did not apply (\(speed.readout), \(speed.configMs))")
                }
                guard typed.field == "40", abs(typed.width - 0.4) < 0.001 else {
                    throw ProbeFailure("typing 40 without Enter did not apply (field=\(typed.field) width=\(typed.width))")
                }
                guard letters.field.isEmpty || letters.field == "40", abs(letters.width - 0.4) < 0.001 else {
                    throw ProbeFailure("letters landed in the percent field (\"\(letters.field)\")")
                }
                applyConfigLive(dropdownConfig())
            }))

        // Journal (spec §7): the panel is the normal window's presentation,
        // so it journals as a plain window — no "dropdown" role — with the
        // window's RESTING frame, never the panel geometry.
        probe.add(ProbeStep(
            name: "dropdown-journal-resting-frame",
            assert: { [self] in
                guard let engine = memory, let host = dropdown.panelHost,
                      let resting = host.restingFrame, let panel = host.window?.frame else {
                    throw ProbeFailure("no engine/panel")
                }
                dropdown.show()
                engine.flushSync()
                let rows = engine.store.loadState(workspaceId: activeWorkspaceId)
                let roles = rows.compactMap(\.role)
                let frames = rows.compactMap(\.frame)
                print("UIPROBE-DROPDOWN journal_roles=\(roles) frames=\(frames) resting=\(frameString(resting)) panel=\(frameString(panel))")
                guard roles.isEmpty else { throw ProbeFailure("the panel was journaled with a role (\(roles))") }
                guard frames.contains(frameString(resting)), !frames.contains(frameString(host.window?.frame ?? panel)) else {
                    throw ProbeFailure("the journal holds the panel geometry instead of the resting frame")
                }
                dropdown.hide()
            }))

        // One window (spec §7): with the mode on, ⌘N opens a TAB in the
        // panel and Move Tab to New Window is off — neither makes a second
        // window.
        probe.add(ProbeStep(
            name: "dropdown-one-window-commands", timeout: 10,
            action: { [self] in
                dropdown.show()
            },
            condition: { [self] in dropdown.isShowing },
            assert: { [self] in
                guard let host = dropdown.panelHost else { throw ProbeFailure("no panel") }
                let hostsBefore = hosts.count
                let tabsBefore = host.tabs.count
                newWindow(nil)
                let added = host.tabs.count - tabsBefore
                let hostsAfterNew = hosts.count
                let moveItem = NSMenuItem(title: "Move Tab to New Window",
                                          action: #selector(moveTabToNewWindowAction(_:)), keyEquivalent: "")
                let moveEnabled = validateMenuItem(moveItem)
                moveTabToNewWindowAction(nil)
                let hostsAfterMove = hosts.count
                print("UIPROBE-DROPDOWN cmd_n_added_tabs=\(added) hosts=\(hostsBefore)/\(hostsAfterNew)/\(hostsAfterMove) move_tab_enabled=\(moveEnabled) visible_windows=\(visibleHosts().count)")
                if added == 1, let extra = host.tabs.last { host.close(tab: extra, userInitiated: false) }
                guard added == 1, hostsAfterNew == hostsBefore else {
                    throw ProbeFailure("⌘N with quake style on must add a tab to the panel, not a window")
                }
                guard !moveEnabled, hostsAfterMove == hostsBefore else {
                    throw ProbeFailure("Move Tab to New Window must be off with quake style on")
                }
                guard visibleHosts().count == 1 else {
                    throw ProbeFailure("\(visibleHosts().count) windows visible with quake style on")
                }
            }))

        // FR-59 + spec §7: a workspace switch never shows a second window.
        // Into a workspace with no live window (fresh windows are built),
        // the panel moves to the incoming window and the old one goes back
        // to a normal, hidden window with its resting frame. Back again (an
        // in-place swap), the panel shows the first workspace's tabs.
        var otherWorkspace: String?
        var firstWindow: WindowHostController?
        var firstResting: NSRect?
        probe.addStateful(ProbeStep(
            name: "dropdown-workspace-switch", timeout: 12,
            action: { [self] in
                dropdown.show()
                firstWindow = dropdown.panelHost
                firstResting = firstWindow?.restingFrame
                otherWorkspace = createWorkspace(named: "Dropdown Probe")
                if let id = otherWorkspace { switchToWorkspace(id) }
            },
            condition: { [self] in
                guard let id = otherWorkspace else { return false }
                return activeWorkspaceId == id && dropdown.panelHost?.workspaceId == id
                    && dropdown.isShowing
            },
            assert: { [self] in
                guard let id = otherWorkspace, let tab = panelTab, let first = firstWindow,
                      let panel = dropdown.panelHost else { throw ProbeFailure("switch setup lost") }
                let visible = visibleHosts()
                let firstBack = !first.isPanel && first.window?.isVisible != true
                    && first.window.map { frameString($0.frame) } == firstResting.map(frameString)
                let slid = dropdown.probeLastShowSlid
                let inPlace = panel.window.map { frameString($0.frame) } == frameString(dropdown.targetFrame(config))
                print("UIPROBE-DROPDOWN switch_visible_windows=\(visible.count) panel_ws_is_new=\(panel.workspaceId == id) old_window_normal_hidden=\(firstBack) old_frame=\(first.window.map { frameString($0.frame) } ?? "nil") old_resting=\(firstResting.map(frameString) ?? "nil") slid=\(slid) in_place=\(inPlace)")
                // Founder bug 2026-11-30: a switch into a never-visited
                // workspace (a fresh window) slid the panel in once.
                guard !slid, inPlace else {
                    throw ProbeFailure("switching workspaces with the panel down slid the incoming window in")
                }
                guard visible.count == 1, visible[0] === panel else {
                    throw ProbeFailure("\(visible.count) windows visible after a switch with quake style on")
                }
                guard firstBack else {
                    throw ProbeFailure("the old panel did not go back to a hidden normal window at its resting frame")
                }
                switchToWorkspace(StateStore.defaultWorkspaceId)
                guard let back = dropdown.panelHost else { throw ProbeFailure("no panel after switching back") }
                let backVisible = visibleHosts()
                let showsTab = back.tabs.contains { $0 === tab }
                print("UIPROBE-DROPDOWN switch_back visible_windows=\(backVisible.count) panel_has_first_tab=\(showsTab) panel_showing=\(dropdown.isShowing)")
                guard activeWorkspaceId == StateStore.defaultWorkspaceId, showsTab, dropdown.isShowing,
                      backVisible.count == 1, backVisible[0] === back else {
                    throw ProbeFailure("switching back did not present the first workspace's tabs in the one panel")
                }
                dropdown.hide()
            }))

        // Spec §7 journal migration: rows written by earlier builds with
        // role "dropdown" fold into the workspace's normal window on
        // restore — one window, all tabs — and the next capture drops the
        // role.
        var legacyWorkspace: String?
        probe.addStateful(ProbeStep(
            name: "dropdown-legacy-panel-row-merges", timeout: 15,
            action: { [self] in
                guard let engine = memory, let id = createWorkspace(named: "Legacy Panel Probe") else { return }
                legacyWorkspace = id
                func window(_ tag: String, role: String?) -> WindowSnap {
                    let wid = "legacy-\(tag)-\(UUID().uuidString.prefix(8))"
                    return WindowSnap(id: wid, frame: "100,100,900,600", focusedTab: "\(wid)-t",
                                      tabs: [TabSnap(id: "\(wid)-t", title: "legacy \(tag)",
                                                     tree: .pane("\(wid)-p"),
                                                     panes: [PaneSnap(id: "\(wid)-p", shell: nil,
                                                                      cwd: NSTemporaryDirectory(), cwdSource: nil)])],
                                      workspaceId: id, role: role)
                }
                engine.store.saveTopology([window("normal", role: nil),
                                           window("panel", role: WindowRestore.dropdownRole)],
                                          forWorkspaces: [id])
                engine.store.barrier()
                switchToWorkspace(id)
            },
            condition: { [self] in
                guard let id = legacyWorkspace else { return false }
                return activeWorkspaceId == id && hosts.contains { $0.workspaceId == id }
            },
            assert: { [self] in
                guard let id = legacyWorkspace, let engine = memory else { throw ProbeFailure("legacy setup lost") }
                let wsHosts = hosts.filter { $0.workspaceId == id }
                let titles = wsHosts.flatMap(\.tabs).map(\.displayTitle)
                engine.flushSync()
                let roles = engine.store.loadState(workspaceId: id).compactMap(\.role)
                print("UIPROBE-DROPDOWN legacy_hosts=\(wsHosts.count) legacy_tabs=\(titles.count) panel=\(wsHosts.first?.isPanel == true) roles_after_capture=\(roles)")
                guard wsHosts.count == 1, wsHosts[0].tabs.count == 2 else {
                    throw ProbeFailure("legacy panel row did not merge into one window (\(wsHosts.count) hosts, tabs \(titles))")
                }
                guard wsHosts[0].isPanel, roles.isEmpty else {
                    throw ProbeFailure("merged window is not the panel, or the role survived a capture (\(roles))")
                }
                switchToWorkspace(StateStore.defaultWorkspaceId)
                forgetWorkspace(id)
                if let other = otherWorkspace { forgetWorkspace(other) }
            }))

        // A workspace with TWO windows (Codex review): quake style presents
        // the focused one, keeps the other a hidden holder; clicking the
        // already-active workspace never brings the holder forward; leaving
        // the mode shows both again (FR-59).
        var twoGroup: (first: WindowHostController, second: WindowHostController)?
        var twoGroupExtraTab: TerminalWindowController?
        probe.add(ProbeStep(
            name: "dropdown-two-window-workspace", timeout: 12,
            action: { [self] in
                var off = originalConfig
                off.dropdownEnabled = false
                applyConfigLive(off)
                guard let first = keyHost() else { return }
                newWindowForTab(nil)
                moveTabToNewWindowAction(nil)
                guard let second = keyHost(), second !== first else { return }
                twoGroup = (first, second)
                twoGroupExtraTab = second.tabs.first
                second.focusWindow()
                applyConfigLive(dropdownConfig(hideOnFocusLoss: false))
            },
            condition: { [self] in dropdown.isShowing },
            assert: { [self] in
                guard let pair = twoGroup else { throw ProbeFailure("could not build a two-window workspace") }
                let presented = dropdown.panelHost
                let afterEnable = visibleHosts()
                switchToWorkspace(activeWorkspaceId)  // the active chip's click path
                let afterClick = visibleHosts()
                let keyIsPanel = keyHost() === dropdown.panelHost
                print("UIPROBE-DROPDOWN two_windows panel_is_focused=\(presented === pair.second) visible_after_enable=\(afterEnable.count) visible_after_active_click=\(afterClick.count) key_is_panel=\(keyIsPanel)")
                guard presented === pair.second, afterEnable.count == 1, afterEnable[0] === pair.second else {
                    throw ProbeFailure("quake style did not present the focused window alone")
                }
                guard afterClick.count == 1, afterClick[0] === pair.second, keyIsPanel else {
                    throw ProbeFailure("clicking the active workspace brought a second window forward")
                }
                var off = originalConfig
                off.dropdownEnabled = false
                applyConfigLive(off)
                let bothBack = pair.first.window?.isVisible == true && pair.second.window?.isVisible == true
                print("UIPROBE-DROPDOWN two_windows_after_off both_visible=\(bothBack)")
                guard bothBack else { throw ProbeFailure("leaving quake style did not show both windows (FR-59)") }
                pair.first.focusWindow()
                mergeAllWindowsAction(nil)
                if let extra = twoGroupExtraTab, let host = extra.host, host.tabs.count > 1 {
                    host.close(tab: extra, userInitiated: false)
                }
                applyConfigLive(dropdownConfig())
            }))

        // Real slides (automated runs otherwise slide instantly): a hide
        // followed at once by a show must end DOWN at the panel frame — the
        // old slide-away's completion may not order it out — and a hide
        // followed at once by turning the mode off must end as a normal,
        // visible window at its resting frame (the slide is settled first).
        var raceDeadline = Date()
        var raceResting = NSRect.zero
        probe.add(ProbeStep(
            name: "dropdown-race-hide-then-show", timeout: 6,
            action: { [self] in
                // Races only: with hide_on_focus_loss on, a visible run where
                // the person is in another app resigns the panel's key mid-
                // slide and it (correctly) slides away — slide trace of
                // 2026-11-28. Focus loss has its own leg.
                applyConfigLive(dropdownConfig(hideOnFocusLoss: false))
                dropdown.probeSlideSeconds = nil
                dropdown.show()
                dropdown.probeSlideSeconds = 0.3
                dropdown.hide()
                dropdown.show()
                raceDeadline = Date().addingTimeInterval(0.9)
            },
            condition: { Date() >= raceDeadline },
            assert: { [self] in
                let window = dropdown.panelHost?.window
                let target = dropdown.targetFrame(config)
                let atTarget = window.map { $0.frame.equalTo(target) } ?? false
                let stats = dropdown.probeSlideStats
                print("UIPROBE-DROPDOWN race_hide_show visible=\(window?.isVisible == true) at_target=\(atTarget) frame=\(window.map { frameString($0.frame) } ?? "nil") ticks=\(stats.ticks) max_tick_ms=\(Int(stats.maxTickMs)) progress=\(String(format: "%.2f", stats.progress))")
                guard window?.isVisible == true, atTarget else {
                    throw ProbeFailure("a hide immediately followed by show did not end down at the panel frame")
                }
            }))
        // Codex review: a live placement change mid-slide must win — the
        // slide is settled, not left to finish at the old target.
        probe.add(ProbeStep(
            name: "dropdown-race-placement-mid-slide", timeout: 6,
            action: { [self] in
                dropdown.probeSlideSeconds = nil
                dropdown.hide()
                dropdown.probeSlideSeconds = 0.3
                dropdown.show()
                applyConfigLive(dropdownConfig(edge: "top", width: 0.6, height: 0.4, align: "left",
                                               hideOnFocusLoss: false))
                raceDeadline = Date().addingTimeInterval(0.9)
            },
            condition: { Date() >= raceDeadline },
            assert: { [self] in
                let window = dropdown.panelHost?.window
                let target = dropdown.targetFrame(config)
                let atTarget = window.map { $0.frame.equalTo(target) } ?? false
                print("UIPROBE-DROPDOWN race_placement_mid_slide visible=\(window?.isVisible == true) at_new_target=\(atTarget) frame=\(window.map { frameString($0.frame) } ?? "nil") target=\(frameString(target))")
                applyConfigLive(dropdownConfig(hideOnFocusLoss: false))
                guard window?.isVisible == true, atTarget else {
                    throw ProbeFailure("a placement change during a slide did not end at the new placement")
                }
            }))
        probe.add(ProbeStep(
            name: "dropdown-race-hide-then-off", timeout: 6,
            action: { [self] in
                windowHost = dropdown.panelHost
                raceResting = windowHost?.restingFrame ?? .zero
                dropdown.hide()
                var off = originalConfig
                off.dropdownEnabled = false
                applyConfigLive(off)
                raceDeadline = Date().addingTimeInterval(0.9)
            },
            condition: { Date() >= raceDeadline },
            assert: { [self] in
                dropdown.probeSlideSeconds = nil
                let window = windowHost?.window
                let frameOK = window.map { frameString($0.frame) == frameString(raceResting) } ?? false
                print("UIPROBE-DROPDOWN race_hide_off visible=\(window?.isVisible == true) panel=\(windowHost?.isPanel == true) frame=\(window.map { frameString($0.frame) } ?? "nil") resting=\(frameString(raceResting))")
                guard window?.isVisible == true, windowHost?.isPanel == false, frameOK else {
                    throw ProbeFailure("turning quake style off mid-slide did not leave a normal window at its resting frame")
                }
                applyConfigLive(dropdownConfig())
            }))

        // Mode OFF (spec §7, "if you unselect it it should be the
        // opposite"): the panel goes back to a normal window — resizable,
        // closable, normal level, movable, traffic lights — at the frame it
        // had before, on screen.
        probe.add(ProbeStep(
            name: "dropdown-off-restores-window", timeout: 8,
            action: { [self] in
                dropdown.show()
                windowHost = dropdown.panelHost
                windowFrame = windowHost?.restingFrame ?? .zero
                var off = originalConfig
                off.dropdownEnabled = false
                applyConfigLive(off)
            },
            condition: { [self] in dropdown.panelHost == nil && windowHost?.window?.isVisible == true },
            assert: { [self] in
                guard let host = windowHost, let window = host.window else { throw ProbeFailure("window lost") }
                let mask = window.styleMask
                let lights = window.standardWindowButton(.closeButton)?.isHidden == false
                print("UIPROBE-DROPDOWN off_restores frame=\(frameString(window.frame)) resting=\(frameString(windowFrame)) resizable=\(mask.contains(.resizable)) closable=\(mask.contains(.closable)) level_normal=\(window.level == .normal) movable=\(window.isMovable) lights=\(lights) toggle_noop=\(!dropdown.isShowing)")
                guard frameString(window.frame) == frameString(windowFrame) else {
                    throw ProbeFailure("leaving quake style did not restore the window frame")
                }
                guard mask.contains(.resizable), mask.contains(.closable), window.level == .normal,
                      window.isMovable, lights else {
                    throw ProbeFailure("leaving quake style did not restore the normal window chrome")
                }
                dropdown.toggle()  // mode off: no panel appears
                guard dropdown.panelHost == nil else {
                    throw ProbeFailure("toggle conjured a panel with quake style off")
                }
                applyConfigLive(originalConfig)
            }))
    }

    /// Founder bug 2026-11-23: in the drop-down (and whenever the tab strip
    /// is the window's top row) tab clicks only sometimes landed, and a drag
    /// scrolled the strip. Checks the strip is not shifted or scrollable, then
    /// clicks two unselected tabs near their TOP edge — the part that missed —
    /// through the window's real event path (sendEvent; quiet runs are never
    /// the active app, so this also covers a click on an inactive window).
    /// Each point is hit-tested first: a miss must fail the step, never start
    /// a window-drag loop.
    /// Adds tabs through the real ⌘T path until `host` has `count`, bounded
    /// to the number missing; fails if a new tab lands anywhere else (a
    /// focus regression must not spawn tabs into a sibling forever).
    func ensureTabs(_ count: Int, in host: WindowHostController, label: String) throws {
        for _ in 0..<max(0, count - host.tabs.count) {
            let before = host.tabs.count
            host.focusWindow()
            newWindowForTab(nil)
            guard host.tabs.count == before + 1 else {
                throw ProbeFailure("\(label): ⌘T did not add a tab to the target window (\(before) → \(host.tabs.count))")
            }
        }
    }

    /// Quiet runs must click as an INACTIVE app (the founder's first-click
    /// case), but macOS sometimes hands activation to the offscreen probe app
    /// and NSApp.deactivate() only lands on a later run-loop turn. This step
    /// deactivates and waits for it, so the click step that follows starts
    /// inactive instead of racing the deactivation.
    /// queued-mouse-reports-dropped-at-prompt: a report's digits that the
    /// line editor TYPED (on screen without the tty's raw `^[[<` echo in
    /// front, or as the running command in the title), or run as a command.
    func probeQueuedMouseLeaked(_ pane: PaneView) -> Bool {
        let screen = String(decoding: pane.visibleScreenBytes().bytes, as: UTF8.self)
        let title = pane.window?.title ?? ""
        let typed = try! NSRegularExpression(pattern: "(?<!<)(35; ?1[01]; ?5M|0; ?12; ?5m)")
        return [screen, title].contains { text in
            typed.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        } || screen.contains("not found: 35")
    }

    func addQuietDeactivateStep(_ probe: ProbeRunner, before name: String) {
        probe.add(ProbeStep(
            name: "\(name)-deactivate", timeout: 5,
            action: { ProbeSupport.giveUpActivation() },
            condition: {
                guard ProbeSupport.quiet, NSApp.isActive else { return true }
                ProbeSupport.giveUpActivation()   // retried, throttled to 0.5 s
                return false
            },
            assert: {},
            onFailure: {
                let front = NSWorkspace.shared.frontmostApplication
                print("UIPROBE-ACTIVATION last_other=\(ProbeSupport.lastOtherActiveApp?.bundleIdentifier ?? "nil"):\(ProbeSupport.lastOtherActiveApp?.processIdentifier ?? -1) self_pid=\(ProcessInfo.processInfo.processIdentifier) self_bundle=\(Bundle.main.bundleIdentifier ?? "nil") front_pid=\(front?.processIdentifier ?? -1) front_bundle=\(front?.bundleIdentifier ?? "nil") is_active=\(NSApp.isActive) key_window=\(NSApp.keyWindow != nil)")
            }))
    }

    func assertTabStripClicks(_ host: WindowHostController, label: String) throws {
        guard let window = host.window, let frameView = window.contentView?.superview else {
            throw ProbeFailure("\(label): no window")
        }
        window.contentView?.layoutSubtreeIfNeeded()
        let strip = host.tabStrip!
        let before = strip.probeScrollState
        let tried = strip.probeTryScroll(to: NSPoint(x: 0, y: 24))
        print("UIPROBE-TABCLICK \(label) origin=\(Int(before.origin.x)),\(Int(before.origin.y)) inset_top=\(Int(before.insetTop)) after_scroll_try_y=\(Int(tried.y))")
        guard before.origin.y == 0, before.insetTop == 0, tried.y == 0 else {
            throw ProbeFailure("\(label): the tab strip is shifted or scrolls vertically (origin \(before.origin), inset \(before.insetTop), after try \(tried))")
        }
        // Quiet runs must exercise the INACTIVE-window first click (the
        // founder's case). macOS can hand activation to this offscreen app
        // when another app closes; give it back before clicking.
        if ProbeSupport.quiet, NSApp.isActive { NSApp.deactivate() }
        let ids = strip.probeVisibleTabIds()
        let targets = ids.filter { $0 != host.selectedTab?.tabId }.prefix(2)
        guard targets.count == 2 else { throw ProbeFailure("\(label): needs 3+ tabs (have \(ids.count))") }
        for id in targets {
            guard let frame = strip.probeItemFrameInWindow(of: id) else {
                throw ProbeFailure("\(label): tab \(id.prefix(8)) has no frame")
            }
            let point = NSPoint(x: frame.midX, y: frame.maxY - 3)
            guard let hit = frameView.hitTest(point),
                  hit is TabItemView || hit.superview is TabItemView else {
                throw ProbeFailure("\(label): the top of tab \(id.prefix(8)) hits \(frameView.hitTest(point).map { String(describing: type(of: $0)) } ?? "nothing"), not the tab")
            }
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil,
                                                  eventNumber: 0, clickCount: 1,
                                                  pressure: type == .leftMouseDown ? 1 : 0) {
                    window.sendEvent(event)
                }
            }
            let selected = host.selectedTab?.tabId == id
            print("UIPROBE-TABCLICK \(label) tab=\(id.prefix(8)) selected=\(selected) app_active=\(NSApp.isActive) key=\(window.isKeyWindow)")
            // Quiet runs are never the active app: there this click IS the
            // first click on an inactive window (the founder's case), and
            // the step must prove that, not just log it.
            if ProbeSupport.quiet, NSApp.isActive {
                throw ProbeFailure("\(label): quiet run unexpectedly active — the first-click path was not exercised")
            }
            guard selected else {
                throw ProbeFailure("\(label): a click on the top of tab \(id.prefix(8)) did not select it (app active=\(NSApp.isActive), key=\(window.isKeyWindow))")
            }
        }
        // Founder 2026-11-23 ("double clicking on a tab doesn't bring up the
        // rename"): a real double-click near the top edge opens the rename
        // sheet; cancelled again here.
        guard let id = targets.first, let frame = strip.probeItemFrameInWindow(of: id) else { return }
        let point = NSPoint(x: frame.midX, y: frame.maxY - 3)
        for count in [1, 2] {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil,
                                                  eventNumber: 0, clickCount: count,
                                                  pressure: type == .leftMouseDown ? 1 : 0) {
                    window.sendEvent(event)
                }
            }
        }
        let sheet = window.attachedSheet
        print("UIPROBE-TABCLICK \(label) double_click_rename_sheet=\(sheet != nil)")
        if let sheet { window.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
        guard sheet != nil else {
            throw ProbeFailure("\(label): double-clicking the top of a tab did not open Rename")
        }
        // Overflow still scrolls SIDEWAYS (only vertical is pinned): add
        // tabs until they cannot fit at the minimum tab width (bounded by
        // that arithmetic), scroll right, then close the extras again.
        let viewport = strip.probeWidths.viewport
        let needed = Int(viewport / CGFloat(TabStripLayout.minTabWidth)) + 2
        let tabsBefore = Set(host.tabs.map(\.tabId))
        try ensureTabs(needed, in: host, label: label)
        window.contentView?.layoutSubtreeIfNeeded()
        strip.layoutSubtreeIfNeeded()
        let widths = strip.probeWidths
        let moved = strip.probeTryScroll(to: NSPoint(x: 60, y: 24))
        let back = strip.probeTryScroll(to: NSPoint(x: 0, y: 0))
        for tab in host.tabs where !tabsBefore.contains(tab.tabId) {
            host.close(tab: tab, userInitiated: false)
        }
        print("UIPROBE-TABCLICK \(label) overflow_doc=\(Int(widths.document)) viewport=\(Int(widths.viewport)) overflow_scroll_x=\(Int(moved.x)) overflow_scroll_y=\(Int(moved.y)) back_x=\(Int(back.x))")
        guard widths.document > widths.viewport, moved.x > 0, moved.y == 0, back.x == 0 else {
            throw ProbeFailure("\(label): overflowing tabs must scroll sideways only (got \(moved), back \(back))")
        }
    }

    /// Spec 2026-10-02 §3/§7: the workspace bar as a sidebar. Left, then
    /// right: the tab strip stays a full-width top row, the bar becomes a
    /// column under it on that side, the terminal fills the rest, chips
    /// stack top-down and render, the gear moves into the strip; a short
    /// window overflows chips into the menu but never the active one; back
    /// on top, everything is where it was.
    private func addWorkspaceSidebarSteps(_ probe: ProbeRunner) {
        let originalConfig = config
        func check(_ side: WorkspaceBarPosition) throws {
            keyHost()?.window?.contentView?.layoutSubtreeIfNeeded()
            guard let host = keyHost(), let window = host.window, let bar = host.workspaceBar,
                  let barFrame = host.workspaceBarFrameInWindow(),
                  let strip = host.tabStripFrameInWindow() else {
                throw ProbeFailure("\(side): no bar/strip")
            }
            let content = host.contentFrameInWindow()
            let width = window.contentView?.bounds.width ?? 0
            let expectedWidth = CGFloat(WindowHostController.sidebarWidth(chromeMetrics))
            let chips = bar.probeChipFrames().sorted { $0.frame.maxY > $1.frame.maxY }
            let xs = Set(chips.map { Int($0.frame.minX) })
            let stacked = zip(chips, chips.dropFirst()).allSatisfy { $0.frame.minY >= $1.frame.maxY - 0.5 }
            let edgeOK = side == .left
                ? abs(barFrame.minX) <= 0.5 && abs(content.minX - barFrame.maxX) <= 0.5
                : abs(barFrame.maxX - width) <= 0.5 && abs(content.maxX - barFrame.minX) <= 0.5
            print("UIPROBE-SIDEBAR side=\(side.rawValue) bar=\(Int(barFrame.minX)),\(Int(barFrame.minY)),\(Int(barFrame.width))x\(Int(barFrame.height)) strip=\(Int(strip.minX))..\(Int(strip.maxX)) content=\(Int(content.minX))..\(Int(content.maxX)) chips=\(chips.count) columns=\(xs.count) stacked=\(stacked) gear_in_strip=\(host.gearFrameInWindow() == nil)")
            guard bar.position == side, edgeOK, abs(barFrame.width - expectedWidth) <= 0.5 else {
                throw ProbeFailure("\(side): sidebar not on its edge at \(expectedWidth) pt (bar \(barFrame), content \(content))")
            }
            guard abs(barFrame.maxY - strip.minY) <= 0.5, abs(strip.minX) <= 0.5, abs(strip.maxX - width) <= 0.5 else {
                throw ProbeFailure("\(side): the tab strip must stay a full-width row above the sidebar")
            }
            guard chips.count >= 3, xs.count == 1, stacked else {
                throw ProbeFailure("\(side): chips are not one top-down column")
            }
            // Each chip spans the column, and its name stays inside it (an
            // unsatisfiable width rule would break one of the two).
            let column = barFrame.width - 16
            let labels = Dictionary(bar.probeChipLabelFrames().map { ($0.id, $0.frame) },
                                    uniquingKeysWith: { a, _ in a })
            for (id, frame) in chips {
                let label = labels[id] ?? .zero
                guard abs(frame.width - column) <= 0.5,
                      label.minX >= frame.minX - 0.5, label.maxX <= frame.maxX + 0.5 else {
                    throw ProbeFailure("\(side): chip \(id.prefix(8)) is \(frame.width) wide (column \(column)), label \(label)")
                }
            }
            guard host.gearFrameInWindow() == nil, host.tabStrip.showsGear else {
                throw ProbeFailure("\(side): the Settings gear did not move into the tab strip")
            }
            // Rendered pixels, not frames: every chip and its name draw.
            bar.layoutSubtreeIfNeeded()
            guard let bmp = probeBitmap(bar) else { throw ProbeFailure("\(side): bar produced no bitmap") }
            for (id, frame) in bar.probeChipFrames() {
                try assertChipVisible(chipFrame: frame, in: bmp, what: "\(side) sidebar chip \(id.prefix(8))")
            }
            for (id, frame) in bar.probeChipLabelFrames() {
                try assertChipVisible(chipFrame: frame, in: bmp, what: "\(side) sidebar chip \(id.prefix(8)) label")
            }
        }
        // Two extra workspaces so the column has chips to stack (forgotten
        // again in workspace-sidebar-back-to-top).
        var stackFixtures: [String] = []
        for side in [WorkspaceBarPosition.left, .right] {
            probe.add(ProbeStep(
                name: "workspace-sidebar-\(side.rawValue)",
                assert: { [self] in
                    guard originalConfig.workspaceBar else {
                        probe.skipLine(step: "workspace-sidebar-\(side.rawValue)", reason: "workspace_bar=false")
                        return
                    }
                    if stackFixtures.isEmpty {
                        for name in ["Sidebar A", "Sidebar B"] {
                            if let id = createWorkspace(named: name) { stackFixtures.append(id) }
                        }
                        refreshWorkspaceChips()
                    }
                    // Through the real Settings popup (General ▸ Workspaces).
                    let settings = SettingsWindowController(app: self)
                    let chosen = settings.probeChooseWorkspaceBarPosition(side)
                    settings.window?.orderOut(nil)
                    guard chosen == side else {
                        throw ProbeFailure("Settings popup set \(chosen.rawValue), wanted \(side.rawValue)")
                    }
                    try check(side)
                }))
        }
        // FR-66 agent mailbox, end to end through the real CLI, socket and
        // pane environments (Codex review of 4bd64fb: measure the recipient's
        // actual pty input; FIFO waiters; a waiter gone before the send
        // consumes nothing; a deduped retry wakes nobody; multi-message
        // replies; pause/re-enable with a half-sent request).
        final class MailState {
            var tabs: [String: TerminalWindowController] = [:]   // a b c d legacy e
            var raw: [String: Int32] = [:]
            var replies: [String: Data] = [:]
            var inputBaseline = 0
            var paused = false
            var deadline = Date.distantFuture
            var results: [String: Bool] = [:]
        }
        let mail = MailState()
        func mailPane(_ key: String) -> PaneView? { mail.tabs[key]?.allPanes().first }
        func mailText(_ key: String) -> String { mailPane(key)?.scrollbackText(maxLines: 400) ?? "" }
        func mailType(_ key: String, _ line: String) { mailPane(key)?.send(txt: line + "\r") }
        func cli(_ args: String) -> String { "\"$MEMTERM_CLI\" agent \(args)" }
        func occurrences(_ needle: String, in haystack: String) -> Int {
            haystack.components(separatedBy: needle).count - 1
        }
        /// A raw nonblocking client connection holding a request (the probe
        /// runs on main, where the server handles requests: never block).
        func rawOpen(_ name: String, _ request: AgentWire.Request?, partial: Bool = false) {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(agentMail.socketURL.path.utf8)
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: bytes); raw[bytes.count] = 0 }
            let ok = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard ok == 0 else { close(fd); return }
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            var data = request.map(AgentWire.encode) ?? Data(#"{"op":"list","tok"#.utf8)
            if partial { data = Data(#"{"op":"list","tok"#.utf8) }
            _ = data.withUnsafeBytes { write(fd, $0.baseAddress, data.count) }
            mail.raw[name] = fd
        }
        /// Reads whatever arrived; true once the peer closed (reply complete).
        func rawPoll(_ name: String) -> Bool {
            guard let fd = mail.raw[name] else { return true }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = read(fd, &buffer, buffer.count)
                if n > 0 { mail.replies[name, default: Data()].append(buffer, count: n); continue }
                if n == 0 { return true }
                return !(errno == EAGAIN || errno == EWOULDBLOCK)
            }
        }
        func rawClose(_ name: String) {
            if let fd = mail.raw.removeValue(forKey: name) { close(fd) }
        }
        func waitRequest(_ key: String, peek: Bool) -> AgentWire.Request? {
            guard let pane = mailPane(key), let token = agentMail.mailbox.tokenForProbe(paneId: pane.paneId) else {
                return nil
            }
            return AgentWire.Request(op: .inbox, token: token, peek: peek, wait: 20)
        }
        func setMessaging(_ on: Bool) {
            var c = config
            c.agentsMessaging = on
            applyConfigLive(c)
        }
        func mailCleanUp() {
            for name in Array(mail.raw.keys) { rawClose(name) }
            setMessaging(false)
            for c in mail.tabs.values { c.close() }
            mail.tabs.removeAll()
        }
        func newMailTab(_ key: String) {
            guard let host = keyHost() else { return }
            host.focusWindow()
            newWindowForTab(nil)
            mail.tabs[key] = host.tabs.last
        }
        probe.add(ProbeStep(
            name: "agent-mail-setup", timeout: 20,
            action: { [self] in
                newMailTab("legacy")                 // spawned before messaging is on
                setMessaging(true)
                for key in ["a", "b", "c", "d"] { newMailTab(key) }
                _ = self
            },
            condition: {
                ["a", "b", "c", "d", "legacy"].allSatisfy { mailPane($0)?.process?.running == true }
            },
            assert: { [self] in
                guard let a = mailPane("a"), let b = mailPane("b"), let legacy = mailPane("legacy") else {
                    throw ProbeFailure("mail fixture tabs missing")
                }
                let socketThere = FileManager.default.fileExists(atPath: agentMail.socketURL.path)
                guard agentMail.isRunning, socketThere,
                      ["a", "b", "c", "d"].allSatisfy({ mailPane($0).map { agentMail.mailbox.isEnrolled(paneId: $0.paneId) } ?? false }),
                      !agentMail.mailbox.isEnrolled(paneId: legacy.paneId) else {
                    throw ProbeFailure("enrollment wrong (running=\(agentMail.isRunning) socket=\(socketThere))")
                }
                let attrs = try? FileManager.default.attributesOfItem(atPath: agentMail.socketURL.path)
                mail.results["socket_0600"] = (attrs?[.posixPermissions] as? NSNumber)?.intValue == 0o600
                // Codex review of b0a9d0f: an empty read first must not block
                // the pane's later reads.
                mailType("b", cli("inbox"))
                _ = a
            },
            onFailure: { mailCleanUp() }))
        probe.add(ProbeStep(
            name: "agent-mail-empty-inbox", timeout: 15,
            condition: { mailText("b").contains("(no messages)") },
            assert: {
                guard let b = mailPane("b") else { return }
                mail.inputBaseline = b.probeInputBytes
                mailType("a", cli("send \(b.paneId) hello-from-A --id probe-1"))
            },
            onFailure: { mailCleanUp() }))
        probe.add(ProbeStep(
            name: "agent-mail-send", timeout: 15,
            condition: { mailText("a").contains("queued m") },
            assert: {
                // Zero bytes reached B's pty between the send and its own read.
                mail.results["recipient_zero_input"] = mailPane("b")?.probeInputBytes == mail.inputBaseline
                mail.results["badge"] = mail.tabs["b"]?.displayTitle.contains("✉1") == true
                mailType("b", cli("inbox"))
            },
            onFailure: { mailCleanUp() }))
        probe.add(ProbeStep(
            name: "agent-mail-inbox", timeout: 15,
            condition: { mailText("b").contains("hello-from-A") },
            assert: {
                mail.results["read"] = true
                mail.results["badge_cleared"] = mail.tabs["b"]?.displayTitle.contains("✉") == false
                // The sender sees "read" for that message.
                if let range = mailText("a").range(of: #"queued (m[0-9]+-[0-9a-f]+)"#, options: .regularExpression) {
                    let id = String(mailText("a")[range].dropFirst("queued ".count))
                    mailType("a", cli("status \(id)"))
                }
                // Waiters on B, oldest first: one that leaves before the send,
                // a peeker, a consumer.
                rawOpen("gone", waitRequest("b", peek: false))
                rawOpen("peek", waitRequest("b", peek: true))
                rawOpen("take", waitRequest("b", peek: false))
            },
            onFailure: { mailCleanUp() }))
        probe.add(ProbeStep(
            name: "agent-mail-waiters-registered", timeout: 10,
            condition: { [self] in agentMail.probeWaiterCount == 3 && mailText("a").contains("\nread") },
            assert: {
                mail.results["sender_status_read"] = true
                rawClose("gone")
            },
            onFailure: { mailCleanUp() }))
        probe.add(ProbeStep(
            name: "agent-mail-gone-waiter-dropped", timeout: 10,
            condition: { [self] in agentMail.probeWaiterCount == 2 },
            assert: {
                guard let b = mailPane("b") else { return }
                mailType("c", cli("send \(b.paneId) m-one"))
            },
            onFailure: { mailCleanUp() }))
        probe.add(ProbeStep(
            name: "agent-mail-fifo-waiters", timeout: 15,
            condition: { [self] in
                rawPoll("peek") && rawPoll("take") && agentMail.mailbox.unreadCount(paneId: mailPane("b")?.paneId ?? "") == 0
            },
            assert: {
                let peek = String(decoding: mail.replies["peek"] ?? Data(), as: UTF8.self)
                let take = String(decoding: mail.replies["take"] ?? Data(), as: UTF8.self)
                mail.results["fifo_peek_and_take"] = peek.contains("m-one") && take.contains("m-one")
                rawClose("peek"); rawClose("take")
                rawOpen("retry", waitRequest("b", peek: false))
            },
            onFailure: { mailCleanUp() }))
        probe.add(ProbeStep(
            name: "agent-mail-retry-registered", timeout: 10,
            condition: { [self] in agentMail.probeWaiterCount == 1 },
            assert: {
                guard let b = mailPane("b") else { return }
                // The identical retry of A's first send: deduped, queues nothing.
                mailType("a", cli("send \(b.paneId) hello-from-A --id probe-1"))
            },
            onFailure: { mailCleanUp() }))
        probe.add(ProbeStep(
            name: "agent-mail-retry-wakes-nobody", timeout: 15,
            condition: { occurrences("queued m", in: mailText("a")) >= 2 },
            assert: { [self] in
                let stillWaiting = agentMail.probeWaiterCount == 1 && !rawPoll("retry")
                mail.results["retry_wakes_nobody"] = stillWaiting && (mail.replies["retry"]?.isEmpty ?? true)
                rawClose("retry")
                guard let b = mailPane("b") else { return }
                mailType("d", cli("send \(b.paneId) m-two"))
                mailType("c", cli("send \(b.paneId) m-three --id late"))   // C's pair interval may refuse; D's won't
                mail.deadline = Date().addingTimeInterval(1.5)
            },
            onFailure: { mailCleanUp() }))
        probe.add(ProbeStep(
            name: "agent-mail-multi-message", timeout: 20,
            condition: {
                guard Date() >= mail.deadline else { return false }
                if !mailText("b").contains("m-two") && mail.deadline != .distantPast {
                    mail.deadline = .distantPast
                    mailType("b", cli("inbox"))
                }
                return mailText("b").contains("m-two")
            },
            assert: {
                let text = mailText("b")
                // m-three arrives too unless C was rate limited (it sent m-one moments ago).
                let cRefused = mailText("c").contains("refused: rate limit")
                mail.results["multi_message"] = text.contains("m-two") && (text.contains("m-three") || cRefused)
                let cli = Bundle.main.executablePath ?? "memterm"
                mailType("legacy", "'\(cli)' agent list")
            },
            onFailure: { mailCleanUp() }))
        probe.add(ProbeStep(
            name: "agent-mail-unenrolled-refused", timeout: 15,
            condition: { mailText("legacy").contains("not inside an enrolled memterm pane") },
            assert: {
                mail.results["legacy_refused"] = true
                mailType("b", cli("inbox --wait 30"))
            },
            onFailure: { mailCleanUp() }))
        probe.add(ProbeStep(
            name: "agent-mail-pause-cancels-wait", timeout: 20,
            condition: { [self] in
                if !mail.paused, agentMail.probeWaiterCount == 1 {
                    rawOpen("half", nil, partial: true)         // a request that never finishes
                    mail.paused = true
                    setMessaging(false)
                }
                return mailText("b").contains("cancelled: messaging paused")
            },
            assert: { [self] in
                mail.results["pause_cancelled_wait"] = true
                mail.results["socket_gone_on_pause"] = !FileManager.default.fileExists(atPath: agentMail.socketURL.path)
                    && !agentMail.isRunning
                // Re-enable: a fresh shell works; the half-sent request's
                // connection was closed by the pause.
                setMessaging(true)
                newMailTab("e")
            },
            onFailure: { mailCleanUp() }))
        probe.add(ProbeStep(
            name: "agent-mail-reenable-healthy", timeout: 20,
            condition: { mailPane("e")?.process?.running == true },
            assert: {
                mail.results["half_request_closed"] = rawPoll("half")
                rawClose("half")
                mailType("e", cli("list"))
            },
            onFailure: { mailCleanUp() }))
        probe.add(ProbeStep(
            name: "agent-mail-summary", timeout: 15,
            condition: { mailPane("e").map { mailText("e").contains($0.paneId) } ?? false },
            assert: {
                mail.results["reenabled_healthy_client"] = true
                let r = mail.results
                let keys = ["socket_0600", "recipient_zero_input", "badge", "read", "badge_cleared", "sender_status_read",
                            "fifo_peek_and_take", "retry_wakes_nobody", "multi_message", "legacy_refused",
                            "pause_cancelled_wait", "socket_gone_on_pause", "half_request_closed",
                            "reenabled_healthy_client"]
                print("UIPROBE-AGENT-MAIL " + keys.map { "\($0)=\(r[$0] == true)" }.joined(separator: " "))
                mailCleanUp()
                let failed = keys.filter { r[$0] != true }
                guard failed.isEmpty else { throw ProbeFailure("agent mailbox checks failed: \(failed)") }
            },
            onFailure: { mailCleanUp() }))
        // Founder ask: drag a tab onto a workspace chip to move it there. Runs
        // with the bar as a sidebar (the vertical axis; the top bar's axis is
        // covered by WorkspaceBarDropTests). Real press/drag/release path.
        probe.add(ProbeStep(
            name: "tab-drag-to-chip",
            assert: { [self] in
                guard originalConfig.workspaceBar, let host = keyHost(),
                      let bar = host.workspaceBar, let strip = host.tabStrip else {
                    probe.skipLine(step: "tab-drag-to-chip", reason: "workspace_bar=false")
                    return
                }
                try ensureTabs(2, in: host, label: "tab-drag")
                guard let targetId = createWorkspace(named: "Drop Target") else {
                    throw ProbeFailure("could not create the drop-target workspace")
                }
                host.window?.contentView?.layoutSubtreeIfNeeded()
                guard let tab = host.tabs.last, let chip = bar.probeChipView(targetId),
                      let own = bar.probeChipView(tab.workspaceId) else {
                    throw ProbeFailure("drop-target chip or the tab's own chip missing")
                }
                let origin = tab.workspaceId
                func center(_ view: NSView) -> NSPoint {
                    view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
                }
                defer {
                    if tab.workspaceId != origin { moveTab(tab, toWorkspace: origin) }
                    forgetWorkspace(targetId)
                }
                // Its own workspace's chip: no highlight, no move.
                let ownDrag = strip.probeDragTab(tab.tabId, to: center(own))
                let ownNoop = ownDrag?.chips.isEmpty == true && tab.workspaceId == origin
                // Rendered half: the highlighted chip carries the accent outline.
                bar.showTabDropTarget(.workspace(id: targetId))
                let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? .systemBlue
                let accentPixels = probeLayerBitmap(chip).map { rep in
                    probeCountPixels(rep) { r, g, b in
                        abs(r - accent.redComponent) < 0.12 && abs(g - accent.greenComponent) < 0.12
                            && abs(b - accent.blueComponent) < 0.12
                    }
                } ?? 0
                bar.showTabDropTarget(nil)
                // Codex review: the drop is decided where the button comes up.
                // Over the target chip, then released back over the tab strip:
                // no move. Over the overflow / any bar control: never a target.
                let strayPoint = strip.convert(NSPoint(x: strip.bounds.midX, y: strip.bounds.midY), to: nil)
                let stray = strip.probeDragTab(tab.tabId, to: center(chip), releaseAt: strayPoint)
                let releaseRechecked = stray?.chips == [targetId] && tab.workspaceId == origin
                // Over the target chip, released over its own chip: no move.
                _ = strip.probeDragTab(tab.tabId, to: center(chip), releaseAt: center(own))
                let releaseOnOwn = tab.workspaceId == origin
                // Onto the other workspace's chip: highlighted mid-drag, moved on release.
                let drag = strip.probeDragTab(tab.tabId, to: center(chip))
                let highlighted = drag?.chips == [targetId]
                let moved = tab.workspaceId == targetId
                let cleared = bar.probeDropTargetChipIds().isEmpty && !bar.isNewWorkspaceDropTarget
                print("UIPROBE-TAB-DRAG-CHIP highlighted=\(highlighted) moved=\(moved) cleared=\(cleared) own_noop=\(ownNoop) release_rechecked=\(releaseRechecked && releaseOnOwn) accent_px=\(accentPixels) axis=\(bar.position.axis)")
                guard releaseRechecked, releaseOnOwn else {
                    throw ProbeFailure("a release away from the highlighted chip still moved the tab")
                }
                guard ownNoop else { throw ProbeFailure("dragging onto its own workspace's chip highlighted or moved the tab") }
                guard accentPixels >= 40 else { throw ProbeFailure("the drop-target chip shows no accent outline (\(accentPixels) px)") }
                guard highlighted else { throw ProbeFailure("the target chip was not highlighted mid-drag (\(drag?.chips ?? []))") }
                guard moved else { throw ProbeFailure("releasing on the chip did not move the tab") }
                guard cleared else { throw ProbeFailure("the drop highlight stayed on after release") }
            }))
        // Sidebar position: the tab strip is the window's TOP row.
        addQuietDeactivateStep(probe, before: "tab-strip-top-row-clicks")
        probe.add(ProbeStep(
            name: "tab-strip-top-row-clicks",
            assert: { [self] in
                guard originalConfig.workspaceBar, let host = keyHost() else {
                    probe.skipLine(step: "tab-strip-top-row-clicks", reason: "workspace_bar=false")
                    return
                }
                try ensureTabs(3, in: host, label: "sidebar")
                try assertTabStripClicks(host, label: "sidebar")
            }))
        // Large chrome (Appearance › Size follows the terminal font): at
        // font 26 the column is 320 pt and chip chrome doubles — the chip
        // must still span the column with its name inside (Codex review:
        // the top bar's 220 pt name cap made this unsatisfiable).
        probe.add(ProbeStep(
            name: "workspace-sidebar-large-font",
            assert: { [self] in
                guard originalConfig.workspaceBar else {
                    probe.skipLine(step: "workspace-sidebar-large-font", reason: "workspace_bar=false")
                    return
                }
                var c = originalConfig
                c.fontSize = 26
                c.workspaceBarPosition = .left
                applyConfigLive(c)
                defer {
                    var back = originalConfig
                    back.workspaceBarPosition = .right
                    applyConfigLive(back)
                }
                print("UIPROBE-SIDEBAR large_font=26 width=\(WindowHostController.sidebarWidth(chromeMetrics))")
                try check(.left)
            }))
        var extra: [String] = []
        probe.add(ProbeStep(
            name: "workspace-sidebar-overflow",
            assert: { [self] in
                guard originalConfig.workspaceBar else {
                    probe.skipLine(step: "workspace-sidebar-overflow", reason: "workspace_bar=false")
                    return
                }
                guard let host = keyHost(), let window = host.window, let bar = host.workspaceBar else {
                    throw ProbeFailure("no bar")
                }
                for n in 1...4 { if let id = createWorkspace(named: "Sidebar \(n)") { extra.append(id) } }
                refreshWorkspaceChips()
                let saved = window.frame
                var short = saved
                short.size.height = 150
                window.setFrame(short, display: true)
                window.contentView?.layoutSubtreeIfNeeded()
                bar.layoutSubtreeIfNeeded()
                let plan = bar.probeSidebarPlan()
                // Read while still short: cleanup below relayouts the chips.
                let activeVisible = bar.probeChipView(activeWorkspaceId)?.isHidden == false
                let hiddenChips = extra.filter { bar.probeChipView($0)?.isHidden == true }.count
                print("UIPROBE-SIDEBAR overflow=\(plan?.overflow.count ?? -1) hidden_chips=\(hiddenChips) title=\(plan?.showTitle ?? true) active_visible=\(activeVisible)")
                // Codex review: a tab dropped on the overflow button is not
                // the bare bar (that would open New Workspace).
                let overflowCenter = bar.probeOverflowButtonWindowCenter()
                let overflowDrop = overflowCenter.map {
                    bar.tabDropTarget(atWindowPoint: $0, ownWorkspaceId: "probe-none")
                }
                print("UIPROBE-SIDEBAR-OVERFLOW-DROP button=\(overflowCenter != nil) target_outside=\(overflowDrop == .outside)")
                window.setFrame(saved, display: true)
                for id in extra { forgetWorkspace(id) }
                extra = []
                guard let plan, !plan.overflow.isEmpty, !plan.showTitle, hiddenChips > 0 else {
                    throw ProbeFailure("a short sidebar did not overflow chips into the menu")
                }
                guard activeVisible, !plan.overflow.contains(activeWorkspaceId) else {
                    throw ProbeFailure("the active workspace's chip overflowed")
                }
                guard overflowCenter != nil, overflowDrop == .outside else {
                    throw ProbeFailure("a tab dropped on the overflow button would not be refused (\(String(describing: overflowDrop)))")
                }
            }))
        // Founder 2026-12-17: sidebar sections fold away by their chevron
        // (the active workspace stays visible), a section's workspaces sit
        // indented under the header, and the sidebar dots are small.
        probe.add(ProbeStep(
            name: "workspace-sidebar-sections-collapse",
            assert: { [self] in
                guard originalConfig.workspaceBar, let store = memory?.store else {
                    probe.skipLine(step: "workspace-sidebar-sections-collapse", reason: "workspace_bar=false")
                    return
                }
                let hostId = "probe-sections-host"
                store.upsertHostEnrollment(HostEnrollmentRow(
                    id: hostId, label: "sections.probe", user: "probe", hostname: "sections.invalid", port: 22,
                    sshAlias: nil, storeRoot: "~/.memterm", storeId: nil, reconnectPaused: true))
                var made: [String] = []
                for n in 1...2 { if let id = createWorkspace(named: "Fold \(n)") { made.append(id) } }
                var onHost: [String] = []
                for n in 1...2 { if let id = createWorkspace(named: "On host \(n)", hostEnrollmentId: hostId) { onHost.append(id) } }
                var c = originalConfig
                c.workspaceBarPosition = .left
                applyConfigLive(c)
                defer {
                    for id in made + onHost { forgetWorkspace(id) }
                    store.removeHostEnrollment(hostId)
                    applyConfigLive(originalConfig)
                }
                refreshWorkspaceChips()
                guard let host = keyHost(), let bar = host.workspaceBar else { throw ProbeFailure("no sidebar") }
                host.window?.contentView?.layoutSubtreeIfNeeded()
                bar.layoutSubtreeIfNeeded()
                guard let mac = bar.probeSectionHeader(WorkspaceSections.thisMacKey),
                      let hostHeader = bar.probeSectionHeader(hostId),
                      let chip = bar.probeChipView(made[0]) else {
                    throw ProbeFailure("the sidebar drew no section headers for a host")
                }
                let scale = CGFloat(chromeMetrics.scale)
                let dot = chip.probeDotFrame
                print("UIPROBE-SECTIONS dot_x=\(dot.minX) dot_w=\(dot.width) scale=\(scale)")
                guard dot.minX >= 7 + WorkspaceBarView.sectionIndent - 0.5 else {
                    throw ProbeFailure("a section's workspace is not indented under its header (dot at x=\(dot.minX))")
                }
                guard dot.width <= (6 * scale).rounded() + 0.5 else {
                    throw ProbeFailure("the sidebar dot is still large (\(dot.width) pt)")
                }
                // Fold the host's section: its workspaces go, This Mac's stay.
                hostHeader.probePressChevron()
                bar.layoutSubtreeIfNeeded()
                let folded = bar.probeSectionHeader(hostId)
                let hostHidden = onHost.allSatisfy { bar.probeChipView($0)?.isHidden == true }
                let macShown = made.allSatisfy { bar.probeChipView($0)?.isHidden == false }
                let saved = store.getMeta("sidebar.collapsed_sections") ?? ""
                print("UIPROBE-SECTIONS host_collapsed=\(folded?.isCollapsed == true) host_hidden=\(hostHidden) mac_shown=\(macShown) saved=\(saved.debugDescription)")
                guard folded?.isCollapsed == true, hostHidden, macShown, saved.contains(hostId) else {
                    throw ProbeFailure("folding the host section did not hide just its workspaces and remember it")
                }
                // Fold This Mac: everything in it goes except the active one.
                bar.probeSectionHeader(WorkspaceSections.thisMacKey)?.probePressChevron()
                bar.layoutSubtreeIfNeeded()
                let activeShown = bar.probeChipView(activeWorkspaceId)?.isHidden == false
                let macHidden = made.allSatisfy { bar.probeChipView($0)?.isHidden == true }
                print("UIPROBE-SECTIONS mac_hidden=\(macHidden) active_shown=\(activeShown)")
                guard macHidden, activeShown else {
                    throw ProbeFailure("folding This Mac hid the active workspace or kept the others")
                }
                // Unfold both: everything is back.
                bar.probeSectionHeader(WorkspaceSections.thisMacKey)?.probePressChevron()
                bar.probeSectionHeader(hostId)?.probePressChevron()
                bar.layoutSubtreeIfNeeded()
                let allBack = (made + onHost).allSatisfy { bar.probeChipView($0)?.isHidden == false }
                _ = mac
                print("UIPROBE-SECTIONS unfolded_all_back=\(allBack) saved_after=\((store.getMeta("sidebar.collapsed_sections") ?? "").debugDescription)")
                guard allBack else { throw ProbeFailure("unfolding did not bring the workspaces back") }
                // Codex review 2026-12-27: a host's status/headline/fold change
                // must reconfigure the SAME header and label objects (every
                // NSTextField made under the long-lived bar leaves AppKit
                // dependency records behind), and a refresh reads the host
                // enrollments once, not per bar per step. Objects are held
                // strongly so a freed-and-reused address can't pass.
                guard let heldHost = bar.probeSectionHeader(hostId), let heldMac = bar.probeSectionHeader(WorkspaceSections.thisMacKey) else {
                    throw ProbeFailure("headers vanished before the churn check")
                }
                let heldLabels = heldHost.probeLabels + heldMac.probeLabels
                let readsBefore = WorkspaceBarView.probeEnrollmentReads
                for status in [HostConnectCoordinator.Status.connecting, .idle, .connecting, .idle] {
                    HostConnectCoordinator.shared.set(hostId, status)  // onChange refreshes every bar
                }
                refreshWorkspaceChips()
                let sameHeaders = bar.probeSectionHeader(hostId) === heldHost && bar.probeSectionHeader(WorkspaceSections.thisMacKey) === heldMac
                let sameLabels = zip(heldLabels, bar.probeSectionHeader(hostId)!.probeLabels + bar.probeSectionHeader(WorkspaceSections.thisMacKey)!.probeLabels)
                    .allSatisfy { $0 === $1 }
                let barReads = WorkspaceBarView.probeEnrollmentReads - readsBefore
                print("UIPROBE-SECTIONS header_reuse same_headers=\(sameHeaders) same_labels=\(sameLabels) bar_enrollment_reads=\(barReads)")
                guard sameHeaders, sameLabels else {
                    throw ProbeFailure("a host status change remade the section headers or their labels")
                }
                guard barReads == 0 else {
                    throw ProbeFailure("the bars queried host enrollments \(barReads) times during refreshes instead of using the shared snapshot")
                }
                _ = heldLabels.count
            }))
        // Hosts: a tab waiting for another tab's login is told which tab that
        // is (HostLoginWait), and a login no tab owns (a phantom) can be
        // ended. A stand-in login: perl named "ssh" on this host's socket,
        // run under the real lock supervisor.
        final class LoginWaitProbe {
            var dir = ""
            var connection: HostConnection?
            var pane: PaneView?
            var supervisor: Process?
            func standIn() -> [String] {
                ["/bin/bash", "-c", "exec -a ssh /usr/bin/perl -e 'sleep 60' -- -o 'ControlPath=\(connection!.controlPath)-0a1b2c3d4e5f6a7b'"]
            }
            func childReady() -> HostsLockCommand.Identity? {
                guard let connection, case .record(_, let child?) = HostsLockCommand.readRecord(connection.controlPath + ".lock.attempt"),
                      ProcessInspector.argv(of: child.pid)?.first == "ssh" else { return nil }
                return child
            }
        }
        let loginWait = LoginWaitProbe()
        func loginWaitSetUp() {
            loginWait.dir = NSTemporaryDirectory() + "mtlw-" + UUID().uuidString.prefix(8)
            try? FileManager.default.createDirectory(atPath: loginWait.dir, withIntermediateDirectories: true)
            loginWait.connection = HostConnection(enrollment: HostEnrollmentRow(
                id: "probe-loginwait", label: "loginwait.probe", user: "probe", hostname: "loginwait.invalid", port: 22,
                sshAlias: nil, storeRoot: "~/.memterm", storeId: nil, reconnectPaused: true), controlPath: loginWait.dir + "/s")
        }
        probe.add(ProbeStep(
            name: "hosts-login-holder-names-the-tab", timeout: 15,
            action: { [self] in
                loginWaitSetUp()
                guard let pane = keyController()?.currentPane() ?? controllers.first?.allPanes().first else {
                    probeFail("hosts-login-holder: no pane to run the stand-in login in")
                }
                loginWait.pane = pane
                let me = Bundle.main.executablePath ?? CommandLine.arguments[0]
                let words = [me, "--hosts-lock", loginWait.connection!.controlPath + ".lock"] + loginWait.standIn()
                pane.send(txt: words.map { "'" + $0.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }.joined(separator: " ") + "\r")
            },
            condition: { loginWait.childReady() != nil },
            assert: { [self] in
                guard let connection = loginWait.connection, let pane = loginWait.pane else { throw ProbeFailure("no setup") }
                let holder = loginHolder(connection, shells: paneShells())
                print("UIPROBE-LOGINWAIT holder=\(holder.kind) pane=\(pane.paneId)")
                guard holder.kind == .tab(paneId: pane.paneId), holder.owner?.pane === pane else {
                    throw ProbeFailure("the login run in a tab was not traced to that tab: \(holder.kind)")
                }
                let text = HostLoginWait.describe(holder.kind, tabName: holder.owner?.tab.displayTitle, workspaceName: nil)
                guard text.hasPrefix("in the tab \u{201C}"), text.hasSuffix("Press Enter to go there.") else {
                    throw ProbeFailure("unexpected waiting text: \(text)")
                }
                pane.send(txt: "\u{03}")  // the stand-in takes Ctrl-C; its supervisor reaps it and exits
            },
            onFailure: { loginWait.pane?.send(txt: "\u{03}") }))
        probe.add(ProbeStep(
            name: "hosts-phantom-login-ends-on-request", timeout: 20,
            action: {
                loginWaitSetUp()
                let supervisor = Process()
                supervisor.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
                supervisor.arguments = ["--hosts-lock", loginWait.connection!.controlPath + ".lock"] + loginWait.standIn()
                supervisor.standardInput = FileHandle.nullDevice
                supervisor.standardOutput = FileHandle.nullDevice
                try? supervisor.run()
                loginWait.supervisor = supervisor
            },
            condition: { loginWait.childReady() != nil },
            assert: {
                guard let connection = loginWait.connection, let supervisor = loginWait.supervisor,
                      let child = loginWait.childReady() else { throw ProbeFailure("no setup") }
                defer { kill(child.pid, SIGKILL) }
                // Run by a live process that is no tab here: never ended from here.
                let other = HostLoginWait.classify(Self.lockState(connection), paneOwning: { _ in nil })
                Self.endOrphanLogin(connection)
                let survived = HostsLockCommand.liveness(child) == .live
                print("UIPROBE-LOGINWAIT other=\(other) survived=\(survived)")
                guard other == .otherCopy, survived else {
                    throw ProbeFailure("a login with a live owner was \(other), survived=\(survived)")
                }
                // Its supervisor dies; the ssh lingers with no tab: a phantom.
                kill(supervisor.processIdentifier, SIGKILL)
                supervisor.waitUntilExit()
                let phantom = HostLoginWait.classify(Self.lockState(connection), paneOwning: { _ in nil })
                Self.endOrphanLogin(connection)
                let ended = HostsLockCommand.liveness(child) == .gone
                // The lock is free again: a new attempt (waiting on its gate) starts.
                let next = Process()
                next.executableURL = supervisor.executableURL
                next.arguments = ["--hosts-lock", connection.controlPath + ".lock", "/bin/sh", "-c", "read go <&3"]
                try? next.run()
                next.waitUntilExit()
                print("UIPROBE-LOGINWAIT phantom=\(phantom) ended=\(ended) next=\(next.terminationStatus)")
                guard phantom == .orphan, ended, next.terminationStatus == 0 else {
                    throw ProbeFailure("phantom=\(phantom) ended=\(ended) next-attempt-exit=\(next.terminationStatus)")
                }
                try? FileManager.default.removeItem(atPath: loginWait.dir)
            },
            onFailure: {
                if let child = loginWait.childReady() { kill(child.pid, SIGKILL) }
                loginWait.supervisor.map { kill($0.processIdentifier, SIGKILL) }
            }))
        probe.add(ProbeStep(
            name: "workspace-sidebar-back-to-top",
            assert: { [self] in
                applyConfigLive(originalConfig)
                for id in stackFixtures { forgetWorkspace(id) }
                stackFixtures = []
                guard originalConfig.workspaceBar, originalConfig.workspaceBarPosition == .top else {
                    probe.skipLine(step: "workspace-sidebar-back-to-top", reason: "bar not on top in this config")
                    return
                }
                keyHost()?.window?.contentView?.layoutSubtreeIfNeeded()
                guard let host = keyHost(), let bar = host.workspaceBar,
                      let barFrame = host.workspaceBarFrameInWindow(),
                      let strip = host.tabStripFrameInWindow() else { throw ProbeFailure("no bar/strip") }
                host.window?.contentView?.layoutSubtreeIfNeeded()
                let content = host.contentFrameInWindow()
                let width = host.window?.contentView?.bounds.width ?? 0
                print("UIPROBE-SIDEBAR back_to_top bar_y=\(Int(barFrame.minY)) strip_top=\(Int(strip.maxY)) bar_width=\(Int(barFrame.width)) content=\(Int(content.minX))..\(Int(content.maxX)) gear=\(host.gearFrameInWindow() != nil)")
                guard bar.position == .top, abs(barFrame.minY - strip.maxY) <= 0.5,
                      abs(barFrame.width - width) <= 0.5, abs(content.minX) <= 0.5,
                      abs(content.maxX - width) <= 0.5, host.gearFrameInWindow() != nil else {
                    throw ProbeFailure("back on top, the bar/content/gear are not where they were")
                }
                // Codex review: the top row's gear sits over the bar as a
                // sibling; a tab dropped on it is refused, while nearby bare
                // bar still means New Workspace.
                if let gear = host.gearFrameInWindow() {
                    let gearDrop = bar.tabDropTarget(atWindowPoint: NSPoint(x: gear.midX, y: gear.midY),
                                                     ownWorkspaceId: "probe-none")
                    let rowMaxX = bar.convert(NSPoint(x: bar.probeRowMaxX(), y: 0), to: nil).x
                    let bare = NSPoint(x: (rowMaxX + gear.minX) / 2, y: barFrame.midY)
                    let bareDrop = bar.tabDropTarget(atWindowPoint: bare, ownWorkspaceId: "probe-none")
                    print("UIPROBE-TAB-DROP-GEAR gear_outside=\(gearDrop == .outside) bare_new=\(bareDrop == .newWorkspace)")
                    guard gearDrop == .outside, bareDrop == .newWorkspace else {
                        throw ProbeFailure("top-bar drop targets wrong: gear=\(gearDrop) bare=\(bareDrop)")
                    }
                }
            }))
    }

    /// Founder 2026-09-09: every tab closed (user closes), then the hotkey —
    /// a terminal must come back, in the Default workspace. Runs LAST: it
    /// empties the app (probe runs never auto-quit).
    private func addDropdownAfterCloseAllSteps(_ probe: ProbeRunner) {
        probe.addStateful(ProbeStep(
            name: "dropdown-after-close-all", timeout: 15,
            action: { [self] in
                var c = config
                c.dropdownEnabled = true
                c.dropdownAnimationMs = 0
                applyConfigLive(c)
                // Make a NON-default workspace active first, so the fallback
                // to Default is exercised (its last user close removes it).
                if let id = createWorkspace(named: "Close-all Probe") { switchToWorkspace(id) }
                for controller in controllers { controller.close() }
            },
            condition: { [self] in controllers.isEmpty && hosts.allSatisfy { $0.tabs.isEmpty } },
            assert: { [self] in
                let wsBefore = activeWorkspaceId
                dropdown.toggle()
                guard let host = dropdown.panelHost, let tab = host.selectedTab,
                      host.window?.isVisible == true else {
                    throw ProbeFailure("hotkey after closing everything produced no panel")
                }
                let list = memory?.store.listWorkspaces() ?? []
                let inDefault = host.workspaceId == StateStore.defaultWorkspaceId
                    && activeWorkspaceId == StateStore.defaultWorkspaceId
                    && list.contains { $0.id == StateStore.defaultWorkspaceId && !$0.isParked }
                let chips = keyHost()?.workspaceBar?.chipTitlesForProbe() ?? []
                print("UIPROBE-DROPDOWN close_all_then_hotkey=true active_before=\(wsBefore == StateStore.defaultWorkspaceId ? "default" : "other") panel_in_default=\(inDefault) tab_live=\(tab.allPanes().first != nil) workspaces=\(list.map(\.name)) chips=\(chips)")
                guard inDefault else {
                    throw ProbeFailure("panel after close-all is not in an active Default workspace (ws=\(host.workspaceId ?? "nil") active=\(activeWorkspaceId) list=\(list.map(\.name)))")
                }
                // Leave the mode off: the config file is the next run's.
                var off = config
                off.dropdownEnabled = false
                applyConfigLive(off)
            }))
    }

    private func addTabGestureSteps(_ probe: ProbeRunner) {
        // Hover-✕: the strip's close button through the REAL button action —
        // a USER close, so FR-56 forgets its rows at the gesture.
        // confirm_close_tab (founder 2026-09-09): with the default ON, the ✕
        // opens a confirmation SHEET on the host window carrying a "Don't
        // ask me again" box. The leg checks that box and presses Close Tab
        // through the sheet's real buttons; the tab must close AND the
        // setting must flip to false in memory and in config.toml.
        var confirmDoomed: TerminalWindowController?
        var confirmBefore = -1
        probe.addStateful(ProbeStep(
            name: "close-x-confirm-sheet", timeout: 10,
            action: { [self] in
                guard let host = keyHost(), let window = host.window else {
                    probeFail("no host (confirm-sheet leg)")
                }
                guard config.confirmCloseTab else {
                    probeFail("confirm_close_tab must default ON for this leg (config says off)")
                }
                newWindowForTab(nil)
                guard let doomed = host.selectedTab else { probeFail("confirm leg: no new tab") }
                confirmDoomed = doomed
                memory?.flushSync()
                confirmBefore = memory?.store.counts().tabs ?? -1
                let clicked = host.tabStrip.probeClickClose(of: doomed.tabId)
                guard clicked, let sheet = window.attachedSheet, let root = sheet.contentView else {
                    probeFail("✕ with confirm_close_tab on did not open the confirmation sheet")
                }
                // The tab must still be alive behind the sheet.
                guard controllers.contains(where: { $0 === doomed }) else {
                    probeFail("tab closed BEFORE the confirmation was answered")
                }
                func buttons(_ view: NSView) -> [NSButton] {
                    var out: [NSButton] = []
                    if let b = view as? NSButton { out.append(b) }
                    for sub in view.subviews { out += buttons(sub) }
                    return out
                }
                let all = buttons(root)
                guard let suppress = all.first(where: { $0.title == "Don't ask me again" }),
                      let closeButton = all.first(where: { $0.title == "Close Tab" }),
                      all.contains(where: { $0.title == "Cancel" }) else {
                    probeFail("confirmation sheet lacks its controls: \(all.map(\.title))")
                }
                suppress.state = .on
                print("UIPROBE-CLOSE-CONFIRM sheet=true buttons=\(all.map(\.title)) suppress_checked=true")
                closeButton.performClick(nil)
            },
            condition: { [self] in
                guard let doomed = confirmDoomed else { return false }
                return !controllers.contains { $0 === doomed }
                    && keyHost()?.window?.attachedSheet == nil
            },
            assert: { [self] in
                memory?.store.barrier()
                let afterTabs = memory?.store.counts().tabs ?? -1
                let onDisk = (try? String(contentsOf: Config.configURL, encoding: .utf8)) ?? ""
                let saved = onDisk.contains("confirm_close_tab = false")
                print("UIPROBE-CLOSE-CONFIRM closed=true rows_forgotten=\(afterTabs == confirmBefore - 1) setting_now=\(config.confirmCloseTab) saved_false=\(saved)")
                guard afterTabs == confirmBefore - 1 else {
                    throw ProbeFailure("confirmed close did not archive the tab's rows (FR-56)")
                }
                guard !config.confirmCloseTab, saved else {
                    throw ProbeFailure("\"Don't ask me again\" did not turn confirm_close_tab off (memory=\(config.confirmCloseTab) disk=\(saved))")
                }
            }))

        // Hover-✕ with the confirmation now suppressed: closes immediately,
        // no sheet — the "don't ask again" actually took.
        probe.addStateful(ProbeStep(
            name: "hover-x-close", timeout: 8,
            assert: { [self] in
                guard let host = keyHost() else { throw ProbeFailure("no host (close-x leg)") }
                guard !config.confirmCloseTab else {
                    throw ProbeFailure("close-x leg expects confirm_close_tab off after the sheet leg")
                }
                newWindowForTab(nil)
                guard let doomed = host.selectedTab else {
                    throw ProbeFailure("close-x leg: no new tab")
                }
                memory?.flushSync()
                let beforeTabs = memory?.store.counts().tabs ?? -1
                let clicked = host.tabStrip.probeClickClose(of: doomed.tabId)
                guard host.window?.attachedSheet == nil else {
                    throw ProbeFailure("a confirmation sheet appeared although confirm_close_tab is off")
                }
                memory?.store.barrier()
                let afterTabs = memory?.store.counts().tabs ?? -1
                let forgotten = afterTabs == beforeTabs - 1
                let gone = !controllers.contains { $0 === doomed }
                let stripGone = !host.tabStrip.probeTabIds().contains(doomed.tabId)
                let fr = host.window?.firstResponder as? PaneView
                let focusOK = fr != nil
                    && host.selectedTab?.allPanes().contains { $0 === fr } == true
                print("UIPROBE-CLOSEX clicked=\(clicked) rows_forgotten=\(forgotten) controller_gone=\(gone) strip_gone=\(stripGone) focus_in_pane=\(focusOK)")
                guard clicked, forgotten, gone, stripGone, focusOK else {
                    throw ProbeFailure("hover ✕ must close, forget (FR-56), and return focus to a pane")
                }
            }))

        // ⌘W on a single-pane tab is a TAB close, so it asks too (founder
        // 2026-09-09) — and this leg takes the CANCEL path the ✕ leg does
        // not: the tab must survive and the setting must stay untouched.
        // Then, with the setting off again, ⌘W closes the tab with no sheet.
        var cmdWTab: TerminalWindowController?
        probe.addStateful(ProbeStep(
            name: "cmd-w-tab-confirm-cancel", timeout: 10,
            action: { [self] in
                guard let host = keyHost(), let window = host.window else {
                    probeFail("no host (⌘W confirm leg)")
                }
                newWindowForTab(nil)
                guard let tab = host.selectedTab, tab.allPanes().count == 1 else {
                    probeFail("⌘W leg: no fresh single-pane tab")
                }
                cmdWTab = tab
                setConfirmCloseTab(true)
                closePane(nil)  // the Shell ▸ Close Tab / ⌘W action
                guard let sheet = window.attachedSheet, let root = sheet.contentView else {
                    probeFail("⌘W on a single-pane tab did not open the confirmation sheet")
                }
                guard controllers.contains(where: { $0 === tab }) else {
                    probeFail("⌘W closed the tab before the sheet was answered")
                }
                func buttons(_ view: NSView) -> [NSButton] {
                    var out: [NSButton] = []
                    if let b = view as? NSButton { out.append(b) }
                    for sub in view.subviews { out += buttons(sub) }
                    return out
                }
                let all = buttons(root)
                guard let suppress = all.first(where: { $0.title == "Don't ask me again" }),
                      let cancel = all.first(where: { $0.title == "Cancel" }) else {
                    probeFail("⌘W sheet lacks its controls: \(all.map(\.title))")
                }
                // Check the box, then CANCEL: the setting must NOT change.
                suppress.state = .on
                cancel.performClick(nil)
            },
            condition: { [self] in keyHost()?.window?.attachedSheet == nil },
            assert: { [self] in
                guard let tab = cmdWTab, let host = keyHost() else {
                    throw ProbeFailure("⌘W leg lost its tab")
                }
                let alive = controllers.contains { $0 === tab }
                let settingKept = config.confirmCloseTab
                print("UIPROBE-CMDW-CONFIRM sheet=true cancelled=true tab_alive=\(alive) setting_kept_on=\(settingKept)")
                guard alive, settingKept else {
                    throw ProbeFailure("Cancel on the ⌘W sheet: tab alive=\(alive), setting still on=\(settingKept)")
                }
                // Setting off → ⌘W closes the tab outright, no sheet.
                setConfirmCloseTab(false)
                closePane(nil)
                guard host.window?.attachedSheet == nil else {
                    throw ProbeFailure("⌘W showed a sheet although confirm_close_tab is off")
                }
            }))
        probe.addStateful(ProbeStep(
            name: "cmd-w-tab-closes-when-off", timeout: 8,
            condition: { [self] in
                guard let tab = cmdWTab else { return false }
                return !controllers.contains { $0 === tab }
            },
            assert: { [self] in
                print("UIPROBE-CMDW-CONFIRM off=true closed=true focus_in_pane=\(keyHost()?.window?.firstResponder is PaneView)")
                guard keyHost()?.window?.firstResponder is PaneView else {
                    throw ProbeFailure("⌘W tab close left focus outside a pane")
                }
            }))

        // Strip double-click rename through the sheet's own controls.
        var renamedTab: TerminalWindowController?
        probe.addStateful(ProbeStep(
            name: "tab-rename-sheet", timeout: 10,
            action: { [self] in
                guard let host = keyHost(), let window = host.window,
                      let tab = host.selectedTab else {
                    probeFail("no host (rename-tab leg)")
                }
                renamedTab = tab
                let doubled = host.tabStrip.probeDoubleClickTab(tab.tabId)
                guard doubled, let sheet = window.attachedSheet,
                      let sheetRoot = sheet.contentView else {
                    probeFail("double-click on the tab did not open the rename sheet")
                }
                func findField(_ view: NSView) -> NSTextField? {
                    if let field = view as? NSTextField, field.isEditable { return field }
                    for sub in view.subviews { if let f = findField(sub) { return f } }
                    return nil
                }
                func findButton(_ view: NSView, title: String) -> NSButton? {
                    if let button = view as? NSButton, button.title == title { return button }
                    for sub in view.subviews {
                        if let b = findButton(sub, title: title) { return b }
                    }
                    return nil
                }
                guard let field = findField(sheetRoot),
                      let rename = findButton(sheetRoot, title: "Rename") else {
                    probeFail("rename sheet lacks its field/button")
                }
                field.stringValue = "Probe-Renamed"
                rename.performClick(nil)
            },
            condition: { renamedTab?.displayTitle == "Probe-Renamed" },
            assert: { [self] in
                guard let tab = renamedTab else { throw ProbeFailure("rename-tab setup lost") }
                memory?.flushSync()
                let journaled = memory?.store
                    .loadState(workspaceId: activeWorkspaceId)
                    .flatMap(\.tabs).contains { $0.title == "Probe-Renamed" } ?? false
                print("UIPROBE-RENAMETAB title=true journaled=\(journaled) display=\(tab.displayTitle)")
                guard journaled else {
                    throw ProbeFailure("strip double-click rename did not pin/journal the title")
                }
                tab.customTitle = nil
            },
            onFailure: {
                print("UIPROBE-RENAMETAB title=false display=\(renamedTab?.displayTitle ?? "nil")")
            }))

        // Move Tab to New Window / Merge All Windows: identity-preserving
        // re-homing — same pane objects, same shell process (kill(pid,0)).
        probe.addStateful(ProbeStep(
            name: "move-merge-windows", timeout: 10,
            assert: { [self] in
                guard let host = hosts.first(where: { h in
                          h.workspaceId == activeWorkspaceId && h.tabs.count > 1
                              && h.tabs.contains {
                                  $0.allPanes().first?.process?.running == true
                              }
                      }),
                      let tab = host.tabs.first(where: {
                          $0.allPanes().first?.process?.running == true
                      }) else {
                    throw ProbeFailure("no multi-tab host with a shell tab (move-window leg)")
                }
                host.focusWindow()
                host.select(tab)
                let paneIds = Set(tab.allPanes().map(ObjectIdentifier.init))
                guard let pid = tab.allPanes().first?.process?.shellPid else {
                    throw ProbeFailure("move-window leg: no shell pid")
                }
                let hostsBefore = hosts.count
                moveTabToNewWindowAction(nil)
                let fresh = tab.host
                let moved = fresh !== host && hosts.count == hostsBefore + 1
                    && fresh?.tabs.count == 1
                let samePanesMoved = Set(tab.allPanes().map(ObjectIdentifier.init)) == paneIds
                mergeAllWindowsAction(nil)
                let mergedHosts = hosts.filter { $0.workspaceId == activeWorkspaceId }
                let merged = mergedHosts.count == 1
                    && (mergedHosts.first?.tabs.count ?? 0) >= 2
                let samePanes = samePanesMoved
                    && Set(tab.allPanes().map(ObjectIdentifier.init)) == paneIds
                let alive = kill(pid, 0) == 0
                print("UIPROBE-MOVEWIN moved=\(moved) merged=\(merged) same_panes=\(samePanes) pid_alive=\(alive)")
                guard moved, merged, samePanes, alive else {
                    throw ProbeFailure("move-to-new-window/merge must re-home the same panes with the process untouched")
                }
            }))
    }
}

// MARK: - Sheet-inspection helpers (council #1 legs)

/// First editable text field in a view tree (an NSAlert accessory field).
func probeFindPopUp(_ view: NSView) -> NSPopUpButton? {
    if let popup = view as? NSPopUpButton { return popup }
    for sub in view.subviews { if let found = probeFindPopUp(sub) { return found } }
    return nil
}

func probeFindField(_ view: NSView) -> NSTextField? {
    if let field = view as? NSTextField, field.isEditable { return field }
    for sub in view.subviews {
        if let found = probeFindField(sub) { return found }
    }
    return nil
}

/// Button with an exact title in a view tree.
func probeFindButton(_ view: NSView, title: String) -> NSButton? {
    if let button = view as? NSButton, button.title == title { return button }
    for sub in view.subviews {
        if let found = probeFindButton(sub, title: title) { return found }
    }
    return nil
}

/// Whether any (non-editable) text in the view tree contains `fragment` —
/// how the delete sheet's honest title is asserted without reaching into
/// NSAlert internals.
func probeFindTextInViews(_ view: NSView, containing fragment: String) -> Bool {
    if let field = view as? NSTextField, field.stringValue.contains(fragment) { return true }
    return view.subviews.contains { probeFindTextInViews($0, containing: fragment) }
}
