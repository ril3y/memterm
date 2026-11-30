# Tab Groups Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Named, colored tab groups inside a workspace's tab strip: multi-select, add via the right-click menu, collapse/expand one or all, survive restore, and keep a needs-you agent visible on a collapsed group.

**Architecture:**
- Membership lives on each tab (`TerminalWindowController.tabGroupId`). Group metadata lives in an app-level table (`MemtermApp.tabGroups`).
- The pure ordering, layout, selection and badge logic lives in MemtermCore and is L1-tested.
- `TabStripView` renders segments (a group label, then tabs) from that logic.
- Persistence adds a `tab_groups` table and a `tabs.group_id` column (schema v8), written in the same scoped topology transaction as tabs.

**Tech Stack:** Swift 6, SwiftPM, AppKit, SQLite (StateStore), XCTest, ProbeKit (UI probe), SmokeV2.

**Spec:** `docs/superpowers/specs/2026-11-30-tab-groups-design.md` (founder-approved 2026-11-30). Read it before any task.

## Global Constraints

- **macOS 14+, Swift 6.** MemtermCore stays AppKit-free.
- **No groups = today.** With no group in a workspace, tab frames are identical to today's `TabStripLayout` output, and a probe asserts this.
- **Collapsing is visual only.** No pty, process or view is created, destroyed, restarted or detached by collapse or expand.
- **The active tab is never hidden.** A tab is hidden iff its group is collapsed AND it is not the host's selected tab.
- **⌘-click toggles selection.** ⌃-click stays the system right-click.
- **Reuse the colors.** Group colors come from the existing tab color presets (`makeTabContextMenu`'s `Color ▸`).
- **Requirement:** add FR-67 to REQUIREMENTS.md and cite it in code comments.
- **Test rules (TESTING.md, binding):**
  - Pure logic goes in MemtermCore with L1 tests.
  - Every user-visible behavior gets a probe step in `Sources/memterm/ProbeLegs.swift`. Stateful steps use `runner.addStateful`.
  - Persisted state gets a smoke assertion. Anything visual gets a rendered-bitmap assertion.
- **`forget-everything-empties-archive` stays the LAST probe leg.**
- **Evidence:** only `scripts/verify.sh` against a clean, stamped `dist/memterm.app` counts.
- **Commits:** no attribution lines in commit messages.

## Review Focus

1. **A selected tab inside a collapsed group gets closed.** The next selection must not land on a hidden tab without expanding (or showing) it. Test owner: Task 6, which also covers the reveal path.
2. **Collapse All while a drag is in flight, or a tab is dropped onto a collapsed label.** Expected: the drop adds the tab to the end of that group and the group stays collapsed. Test owner: Task 7.
3. **A group whose tabs end up split across two windows after restore or merge,** for example from an old journal. Expected: the tabs in each window become their own group, or the extras are ungrouped, never one group drawn twice. Test owner: Task 1's `normalized` plus Task 5.
4. **A very long group name, or an empty name in New Group….** Expected: an empty name falls back to "Group N", and the label truncates at its cap without pushing tabs off. Test owner: Task 2 (width cap) and Task 7 (empty-name fallback).
5. **Forget Tab Memory or Close on a multi-selection that includes the active tab.** Expected: a single confirm, every target handled, no crash on the now-empty selection. Test owner: Task 7.

---

### Task 1: Group model and ordering rules (MemtermCore)

**Files:**
- Create: `Sources/MemtermCore/TabGroups.swift`
- Create: `Tests/MemtermCoreTests/TabGroupOrderTests.swift`
- Modify: `REQUIREMENTS.md` (add FR-67 after FR-66)

**Interfaces:**
- Produces:
  - `public struct TabGroup: Equatable { public var id: String; public var workspaceId: String; public var name: String; public var color: String; public var collapsed: Bool }`, plus `public static let nameLimit = 40`.
  - `public struct TabGroupEntry: Equatable { public var tabId: String; public var groupId: String? }`. This is one tab in strip order.
  - `public enum TabGroupOrder` with:
    - `static func normalized(_ e: [TabGroupEntry], known: Set<String>) -> [TabGroupEntry]`. Ungroups any id not in `known`, then gathers each group's members to the position of its first member, keeping relative order.
    - `static func adding(_ tabIds: [String], to groupId: String, in e: [TabGroupEntry]) -> [TabGroupEntry]`. If the group already has members, the tabs move to the end of the group's run. If not, a new group forms at the position of the first listed tab. Relative order is preserved.
    - `static func removing(_ tabIds: [String], in e: [TabGroupEntry]) -> [TabGroupEntry]`. The tabs are ungrouped and placed immediately after their former group's run.
    - `static func afterDrop(_ moved: [String], in e: [TabGroupEntry]) -> [TabGroupEntry]`. Called after a reorder has placed `moved` contiguously. If the entries immediately before and after the run share a group, the moved tabs join it. Otherwise they become ungrouped, unless all of them already share one group whose other members are adjacent to the run.
    - `static func liveGroupIds(_ e: [TabGroupEntry]) -> Set<String>`.
    - `static func isContiguous(_ e: [TabGroupEntry]) -> Bool`.

- [ ] **Step 1: Write failing tests** in `TabGroupOrderTests`. Use entries written as `"a:g1"` (tab a, group g1) or `"b"` (ungrouped), with a small helper.
  - `testNormalizedUngroupsUnknownIds`: `[a:g9, b]` with `known=[]` gives `[a, b]`.
  - `testNormalizedGathersSplitMembersToFirstPosition`: `[a:g1, b, c:g1]` gives `[a:g1, c:g1, b]`.
  - `testAddingToExistingGroupAppendsToItsRun`: `[a:g1, b, c]`, adding `[c]` to g1, gives `[a:g1, c:g1, b]`.
  - `testAddingToNewGroupFormsAtFirstSelected`: `[a, b, c, d]`, adding `[d, b]` to g2, gives `[a, b:g2, d:g2, c]`. Order follows strip order, not argument order.
  - `testRemovingPlacesTabAfterTheGroup`: `[a:g1, b:g1, c]`, removing `[a]`, gives `[b:g1, a, c]`.
  - `testDropBetweenTwoMembersJoins`: `[a:g1, x, b:g1]` with `afterDrop([x])` gives x:g1.
  - `testDropOutsideLeaves`: `[x:g1, a, b]` with `afterDrop([x])` gives x ungrouped.
  - `testDropAtTheEdgeOfItsOwnGroupStays`: `[a:g1, x:g1, b]` with `afterDrop([x])` keeps x:g1.
  - `testEveryMutationStaysContiguous`: run the four mutations over 200 seeded random strips (`SystemRandomNumberGenerator` replaced by a fixed-seed LCG in the test) and assert `isContiguous` on each result.
  - `testEmptyGroupsVanishFromLiveIds`: after removing a group's only member, its id is not in `liveGroupIds`.

- [ ] **Step 2: Run the tests and confirm they fail.** Run `swift test --filter TabGroupOrderTests`. Expected: compile failure, `TabGroupOrder` not found.

- [ ] **Step 3: Implement** `TabGroups.swift` with the signatures above. Write FR-67 in REQUIREMENTS.md, summarizing the spec's Goals, the active-tab rule and no-groups parity, with "founder-approved 2026-11-30".

- [ ] **Step 4: Run the tests and confirm they pass.** Run `swift test --filter TabGroupOrderTests`. Expected: all pass.

- [ ] **Step 5: Commit.** `git commit -m "tab groups: model and contiguity rules (FR-67)"`

### Task 2: Segment layout and label badge (MemtermCore)

**Files:**
- Create: `Sources/MemtermCore/TabStripSegments.swift`
- Create: `Tests/MemtermCoreTests/TabStripSegmentsTests.swift`

**Interfaces:**
- Consumes: `TabGroup`, `TabGroupEntry` (Task 1); `TabStripLayout.minTabWidth/maxTabWidth/tabGap`; `AgentBadge.strongest`.
- Produces:
  - `public enum TabStripSegment: Equatable { case label(groupId: String), tab(tabId: String) }`
  - `public struct TabStripSegments`:
    - `init(entries: [TabGroupEntry], groups: [String: TabGroup], activeTabId: String?, labelWidth: (String) -> Double, available: Double)`.
    - Properties: `segments: [TabStripSegment]`, `tabWidth: Double`, `needsScroll: Bool`, `contentWidth: Double`.
    - Methods: `xOrigin(of segmentIndex: Int) -> Double`, `width(of segmentIndex: Int) -> Double`, `hitTest(x: Double) -> Int?` (a segment index), `dropEntryIndex(forDragCenterX: Double) -> Int` (an index into `entries`).
  - `public static func isHidden(_ e: TabGroupEntry, groups: [String: TabGroup], activeTabId: String?) -> Bool`
  - `public static let labelMaxWidth: Double = 160`, `public static let labelMinWidth: Double = 28`
  - `public static func collapsedBadge(_ memberBadges: [AgentBadge]) -> AgentBadge`. The rule is `AgentBadge.strongest`. It exists so the label and the tests share one call.
- Layout rule:
  - Each group's label comes first, with width `clamp(labelWidth(id), labelMinWidth, labelMaxWidth)`.
  - Visible tabs share the remaining width the way `TabStripLayout` does: equal width, capped at max, with scrolling below min.
  - Every pair of adjacent segments is separated by `tabGap`.

- [ ] **Step 1: Write failing tests:**
  - `testNoGroupsMatchesTabStripLayout`: for counts 1, 3, 12 and 40 at available widths 600, 1200 and 2400, `segments` are all tabs, and `tabWidth`, `needsScroll`, `contentWidth` and every `xOrigin` equal `TabStripLayout`'s.
  - `testCollapsedGroupShowsOnlyItsLabel`: `[a:g1, b:g1, c]` with g1 collapsed and active c gives `[.label(g1), .tab(c)]`.
  - `testActiveTabInCollapsedGroupStaysVisible`: same input with active a gives `[.label(g1), .tab(a), .tab(c)]`.
  - `testExpandedGroupLabelPrecedesItsTabs`.
  - `testLabelWidthIsClamped`: `labelWidth` returning 999 gives a label width of 160, and returning 0 gives 28.
  - `testHitTestFindsLabelsAndTabsAndGaps`.
  - `testDropIndexMapsBackToEntriesSkippingHiddenTabs`: dragging over the slot after a collapsed label returns the entry index just after that group's last member.
  - `testCollapsedBadgeIsStrongest`: `[.working, .blocked, .done]` gives `.blocked`.

- [ ] **Step 2: Run the tests and confirm they fail.** Run `swift test --filter TabStripSegmentsTests`. Expected: compile failure.

- [ ] **Step 3: Implement** `TabStripSegments.swift` to the rule above.

- [ ] **Step 4: Run the tests and confirm they pass.** Run `swift test --filter 'TabStripSegmentsTests|TabStripLayout'`. Expected: all pass.

- [ ] **Step 5: Commit.** `git commit -m "tab groups: segment layout with no-groups parity (FR-67)"`

### Task 3: Selection rules (MemtermCore)

**Files:**
- Create: `Sources/MemtermCore/TabSelection.swift`
- Create: `Tests/MemtermCoreTests/TabSelectionTests.swift`

**Interfaces:**
- Produces:
  - `public struct TabSelection: Equatable { public private(set) var ids: [String]; public init() }`. `ids` is kept in strip order.
  - `public enum TabPress { case plain, command, shift }`
  - `public mutating func press(_ tabId: String, kind: TabPress, activeTabId: String?, visibleOrder: [String]) -> Bool`. It returns true when the clear must wait for mouse-up, which happens on a plain press on a tab already in a multi-selection.
  - `public mutating func mouseUpWithoutDrag(_ tabId: String)`. This completes a deferred plain press (`ids = []`).
  - `public mutating func prune(keeping liveVisible: Set<String>)`
  - `public mutating func clear()`
  - `public func targets(forContextClickOn tabId: String) -> [String]`. It returns `ids` if `tabId` is in them, else `[tabId]`.
- Rules:
  - Plain click clears the set. It is deferred if the pressed tab is in a selection of 2 or more.
  - ⌘ toggles. The first ⌘-click also adds the active tab.
  - ⇧ selects the `visibleOrder` range between the active tab and the clicked one, inclusive.

- [ ] **Step 1: Write failing tests:** `testPlainClickClears`, `testCommandTogglesAndSeedsActive`, `testShiftRangeUsesVisibleOrderOnly`, `testPlainPressInsideMultiDefersClear`, `testContextTargetsFollowFinderRule`, `testPruneDropsClosedAndHidden`.

- [ ] **Step 2: Run the tests and confirm they fail.** Run `swift test --filter TabSelectionTests`. Expected: compile failure.

- [ ] **Step 3: Implement** `TabSelection.swift`.

- [ ] **Step 4: Run the tests and confirm they pass.** Run `swift test --filter TabSelectionTests`. Expected: all pass.

- [ ] **Step 5: Commit.** `git commit -m "tab groups: multi-select rules (FR-67)"`

### Task 4: Persistence, schema v8 (MemtermCore)

**Files:**
- Modify: `Sources/MemtermCore/StateStore.swift`. Touch points:
  - `TabSnap` and `TabRestore`: add a `groupId` field.
  - The migration block after `ALTER TABLE windows ADD COLUMN role`: add the v8 steps.
  - `saveTopology(_:forWorkspaces:)`.
  - `loadState(workspaceId:)`.
  - `forgetWorkspace`, `forgetTabs` and forget-everything: delete group rows.
- Test: `Tests/MemtermCoreTests/TabGroupPersistenceTests.swift`

**Interfaces:**
- Consumes: `TabGroup` (Task 1).
- Produces:
  - `TabSnap.groupId: String?` and `TabRestore.groupId: String?`, both init params defaulting to nil.
  - `saveTopology(_ windows: [WindowSnap], groups: [TabGroup] = [], forWorkspaces scope: Set<String>?)`. The existing two-argument overload forwards with `groups: []`.
  - Inside the same transaction:
    - Delete `tab_groups` rows for `scope` (all rows when scope is nil).
    - Insert each group whose id appears in some saved tab's `groupId`. Groups with no tabs are dropped at capture time.
  - `public func loadTabGroups(workspaceId: String? = nil) -> [TabGroup]`
  - `meta.schema_version` becomes `'8'`.
  - Migration:
    ```sql
    CREATE TABLE IF NOT EXISTS tab_groups (id TEXT PRIMARY KEY, workspace_id TEXT, name TEXT, color TEXT, collapsed INTEGER, updated_at INTEGER);
    ALTER TABLE tabs ADD COLUMN group_id TEXT;
    ```

- [ ] **Step 1: Write failing tests:**
  - `testGroupsRoundTripWithMembershipAndCollapsed`.
  - `testScopedSaveLeavesOtherWorkspacesGroups`.
  - `testGroupWithNoSavedTabsIsDropped`.
  - `testV7DatabaseMigratesAndRestoresUngrouped`. Build a v7 file with the pre-change schema SQL copied into the test, open it with StateStore, and assert that tabs load with `groupId == nil` and that `schema_version == 8`.
  - `testForgetWorkspaceDeletesItsGroups`.
  - `testForgetEverythingEmptiesTabGroups`.

- [ ] **Step 2: Run the tests and confirm they fail.** Run `swift test --filter TabGroupPersistenceTests`. Expected: compile failure.

- [ ] **Step 3: Implement** the changes in `StateStore.swift`.

- [ ] **Step 4: Run the tests and confirm they pass.** Run `swift test --filter 'TabGroupPersistenceTests|StateStore|PreMigrationRestore'`. Expected: all pass.

- [ ] **Step 5: Commit.** `git commit -m "tab groups: schema v8 persistence (FR-67)"`

### Task 5: App model, capture, restore and moves

**Files:**
- Modify: `Sources/memterm/TerminalWindowController.swift`:
  - Add `var tabGroupId: String?`. Its `didSet` calls `host?.tabChanged(self)` and `app.memory?.scheduleTopologySave()`, like `tabColor`.
  - `snapshotTab()` passes `groupId`.
  - `init(app:workspaceId:restoredTab:)` sets it from `TabRestore.groupId`.
- Modify: `Sources/memterm/MemtermApp.swift`:
  - Add `var tabGroups: [String: TabGroup] = [:]` and `func tabGroupsChanged(in host: WindowHostController?)`. That function normalizes the host's order via `TabGroupOrder.normalized`, applies the result through `host.applyGroupOrder(_:)`, prunes dead groups, refreshes the strip and schedules a save.
  - `restoreWindows` loads `store.loadTabGroups(workspaceId:)` into `tabGroups` before attaching tabs, then normalizes each restored host.
- Modify: `Sources/memterm/MemoryEngine.swift`. `snapshotTopology()` callers pass `groups: Array(app.tabGroups.values)` to `saveTopology`.
- Modify: `Sources/memterm/WindowHost.swift`:
  - `func applyGroupOrder(_ entries: [TabGroupEntry])` reorders `tabs` to match and sets each tab's `tabGroupId`, then calls `strip.reload()`.
  - `func entries() -> [TabGroupEntry]`.
  - `select(_:)` expands a collapsed group holding the newly selected tab when the selection came from a user path, and only then. Add a parameter `revealing: Bool = true`. `setTabs` workspace swaps pass `false`, per the spec rule that a workspace switch never changes collapsed state.
  - `cycleTab(by:)` skips hidden tabs (`TabStripSegments.isHidden`).
- Modify: `Sources/memterm/Workspaces.swift`, at `moveTab(_:toWorkspace:)`, and `MemtermApp.moveTabToNewWindowAction` / `mergeAllWindowsAction`: a moved tab gets `tabGroupId = nil` before attaching. Merge keeps each source host's groups as they are, with ids unchanged; a group never spans hosts.
- Modify: `Sources/memterm/SmokeV2.swift`:
  - Save steps: create a group of 2 tabs, collapsed, and print `SMOKE-TABGROUP saved=1 members=2 collapsed=true`.
  - Verify steps: assert the same group and collapsed flag, and print `SMOKE-TABGROUP restored=1 members=2 collapsed=true`.
- Modify: `Sources/memterm/ProbeLegs.swift`. Add a stateful leg `tab-group-survives` that sets up a group via the model API in fresh mode and asserts membership, order and collapsed state in restored mode.

**Interfaces:**
- Consumes: Tasks 1, 2 and 4.
- Produces: `TerminalWindowController.tabGroupId`, `MemtermApp.tabGroups`, `MemtermApp.tabGroupsChanged(in:)`, `WindowHostController.applyGroupOrder(_:)`, `WindowHostController.entries()`, `WindowHostController.select(_:revealing:)`.

- [ ] **Step 1: Write the probe leg and smoke steps first,** using the model API: set `tabGroups[id]`, set `tabGroupId` on 2 tabs, call `tabGroupsChanged(in:)`.

- [ ] **Step 2: Build a dirty app and run both smoke runs, confirming they fail.**
  Run: `MEMTERM_ALLOW_DIRTY=1 bash scripts/make-app.sh`, then `--smoke=save` and `--smoke=verify` with a fresh `MEMTERM_STATE_DIR` and config, as CLAUDE.md describes.
  Expected: `SMOKE-FAIL` at the tab-group step, because nothing persists yet.

- [ ] **Step 3: Implement** the app changes above. Add the Review Focus #1 test as probe step `tab-group-close-selected-hidden`: collapse a group, close the active tab next to it, and assert that the new selection is visible.

- [ ] **Step 4: Run smoke save/verify and a quiet fresh plus restored probe, confirming they pass.**
  Expected: `SMOKE-TABGROUP restored=1 members=2 collapsed=true`, `SMOKE-PASS run=verify`, and `UIPROBE-PASS` in both modes.

- [ ] **Step 5: Commit.** `git commit -m "tab groups: app model, capture/restore, moves leave groups (FR-67)"`

### Task 6: Strip rendering, label clicks and reveal

**Files:**
- Modify: `Sources/memterm/TabStripView.swift`:
  - Replace `layoutModel: TabStripLayout` with `TabStripSegments`, built from `host.entries()`, `app.tabGroups`, the selected tab id, and label widths measured from the label views.
  - `reload()` creates a `TabGroupLabelView` per visible group label and reuses item views.
  - Hidden tabs' item views are hidden and removed from hit-testing. They are not destroyed.
  - Probe helpers:
    - `probeSegments() -> [TabStripSegment]`
    - `probeLabelFrameInWindow(of groupId: String) -> NSRect?`
    - `probeClickLabel(_ groupId: String)` through the real `mouseDown`/`mouseUp`.
- Create: `Sources/memterm/TabGroupLabelView.swift`:
  - A pill filled with the group color, the name middle-truncated, and `▸ N` when collapsed.
  - A thin underline in the group color under the expanded group's tabs, drawn by the strip.
  - Click toggles `collapsed` through `app.setGroupCollapsed(_ id: String, _ collapsed: Bool)`.
- Modify: `Sources/memterm/MemtermApp.swift`. Add `func setGroupCollapsed(_ id: String, _ collapsed: Bool)` and `func setAllGroupsCollapsed(_ collapsed: Bool, in host: WindowHostController)`.
- Modify: `Sources/memterm/ProbeLegs.swift`, new legs:
  - `tab-group-no-groups-parity`: for the default world with no groups, every tab frame equals the frame `TabStripLayout` predicts.
  - `tab-group-collapse-click`: click the label, then assert the hidden tabs are not in `probeSegments`, their panes' pids are unchanged, and the label reads `▸ 2`. Add a rendered-bitmap check of the label pill color.
  - `tab-group-reveal`: `selectTab(at:)` to a hidden tab expands its group.
  - `tab-group-active-stays`: collapse the group holding the selected tab, assert that tab is still in `probeSegments`, then select another tab and assert it folds.
  - `tab-group-cycle-skips`: ⌃Tab skips hidden tabs.

**Interfaces:**
- Consumes: Tasks 2 and 5.
- Produces: `TabGroupLabelView`, `MemtermApp.setGroupCollapsed(_:_:)`, `MemtermApp.setAllGroupsCollapsed(_:in:)`, and the strip probe helpers above.

- [ ] **Step 1: Add the probe legs.**

- [ ] **Step 2: Run a quiet fresh probe and confirm it fails.** Run `MEMTERM_ALLOW_DIRTY=1 bash scripts/make-app.sh` and then a quiet fresh probe with a fresh state dir and config. Expected: `UIPROBE-FAIL step=tab-group-collapse-click`, because there are no labels yet.

- [ ] **Step 3: Implement** the rendering and click handling.

- [ ] **Step 4: Run the quiet fresh and restored probes and confirm they pass.** Expected: `UIPROBE-PASS steps=N/N` in both modes, and the parity leg prints identical frames.

- [ ] **Step 5: Commit.** `git commit -m "tab groups: strip segments, collapsible labels, reveal on select (FR-67)"`

### Task 7: Multi-select, menus, drag and View menu

**Files:**
- Modify: `Sources/memterm/TabStripView.swift`:
  - Keep a `TabSelection`.
  - `itemPressed` maps modifier flags to a `TabPress`: `.command` from ⌘, `.shift` from ⇧, `.plain` otherwise. It calls `press`, and only calls `host.select` for `.plain`.
  - `itemMouseUp` calls `mouseUpWithoutDrag` when no drag happened.
  - Dragging a selected tab moves every selected tab. Reorder them contiguously at the drop index, then apply `TabGroupOrder.afterDrop`.
  - A drop onto a label adds the tabs to that group (Review Focus #2). A collapsed group stays collapsed.
  - Draw the selection highlight in `TabItemView.configure`.
  - Esc in the strip and workspace switches call `clear()`.
- Modify: `Sources/memterm/MemtermApp.swift`, `makeTabContextMenu(for:)`:
  - Change the signature to `makeTabContextMenu(for targets: [TerminalWindowController])`.
  - Header: `Tab “title”` for one target, `N Tabs` for more.
  - Add `Add to Group ▸` (`New Group…`, a separator, then the host's groups in strip order) and `Remove from Group`.
  - Color, Move to Workspace and Close apply to all targets. Close uses one confirm covering all of them through the existing close-confirm path, extended to a list.
  - Rename, New Workspace from Tab, Forget Tab Memory and extension items are disabled when there is more than one target.
- Create: `Sources/memterm/TabGroupSheet.swift`. `New Group…` and `Rename…` use the same sheet: a name field, with empty input falling back to `Group N` (the lowest unused N in the workspace) and the name capped at `TabGroup.nameLimit`, plus the color presets.
- Label right-click menu, built in `TabGroupLabelView`: Rename…, Color ▸, Ungroup, Close Group, Collapse All Groups, Expand All Groups.
- Modify: `Sources/memterm/MainMenu.swift`. In the View menu, add `Collapse All Tab Groups` and `Expand All Tab Groups` with unused shortcuts, and list the chosen keys in the commit message.
- Modify: `Sources/memterm/ProbeLegs.swift`, new legs:
  - `tab-group-multiselect`: ⌘-click and ⇧-click through synthesized events on the real `mouseDown` path.
  - `tab-group-menu-new-group`: invoke the real menu item's action, then assert contiguity and the label. Default name "Group 1".
  - `tab-group-menu-multi-close`: one confirm, all targets closed, including the active tab (Review Focus #5).
  - `tab-group-drag-selection`: dragging a selected tab via `probeDragTab` moves the whole selection.
  - `tab-group-drop-on-label`.
  - `tab-group-collapse-all-menu`.

**Interfaces:**
- Consumes: Tasks 3, 5 and 6.
- Produces: `makeTabContextMenu(for: [TerminalWindowController])`, `TabGroupSheet`, the View menu selectors `collapseAllTabGroups(_:)` and `expandAllTabGroups(_:)` on `MemtermAppDelegate`.

- [ ] **Step 1: Add the probe legs.**

- [ ] **Step 2: Build and run a quiet fresh probe, confirming it fails.** Expected: `UIPROBE-FAIL step=tab-group-multiselect`.

- [ ] **Step 3: Implement** the changes above.

- [ ] **Step 4: Run the quiet fresh and restored probes, confirming they pass.** Expected: `UIPROBE-PASS steps=N/N` in both modes.

- [ ] **Step 5: Commit.** `git commit -m "tab groups: multi-select, group menus, drag, View menu (FR-67)"`

### Task 8: Agent status on a collapsed label

**Files:**
- Modify: `Sources/memterm/TabGroupLabelView.swift`. When collapsed, show `TabStripSegments.collapsedBadge` of the members' badges, read from the same source the tab items use (`AgentStatusController` / `TabItemView` badge):
  - **Blocked:** an orange dot plus a pulse. The pulse alpha comes from `var pulsePhase: Double`, driven by a timer at 2 Hz. When `NSWorkspace.shared.accessibilityDisplayShouldReduceMotion` is set, it shows a steady dot.
  - **Done:** a green dot.
  - **Working:** the existing spinner view.
  - Probe helper: `probePinPulse(_ phase: Double)`.
- Modify: `Sources/memterm/AgentStatusController.swift`. When a tab's badge changes, refresh the label of its group.
- Modify: `Sources/memterm/ProbeLegs.swift`. Add leg `tab-group-agent-blocked-visible`, reusing the fake-agent fixture from `agent-status-blocked`:
  - Put the fake agent's tab in a group, collapse it, and drive the agent blocked.
  - Pin the phase to 1.0, then assert orange pixels in the label bitmap and that the probe alert sink recorded the alert.
  - Assert that clicking the notification path (`revealAgentItem`) expands the group.

**Interfaces:**
- Consumes: Tasks 2 and 6, and the existing agent status plumbing.
- Produces: the label badge and `probePinPulse(_:)`.

- [ ] **Step 1: Add the probe leg.**

- [ ] **Step 2: Build and run a quiet fresh probe, confirming it fails.** Expected: `UIPROBE-FAIL step=tab-group-agent-blocked-visible`.

- [ ] **Step 3: Implement** the badge.

- [ ] **Step 4: Run the quiet fresh and restored probes, confirming they pass.** Expected: `UIPROBE-PASS`, and the bitmap line reports orange pixels above 0.

- [ ] **Step 5: Commit.** `git commit -m "tab groups: needs-you agents stay visible on a collapsed group (FR-61/67)"`

### Task 9: Gate

- [ ] **Step 1: Run the full unit suite.** Run `swift test`. Expected: 0 failures.

- [ ] **Step 2: Run the gate.** Run `caffeinate -dimsu scripts/verify.sh` on a clean tree. Expected: `verify.sh: GREEN`, and `forget-everything-empties-archive` is still the last leg.

- [ ] **Step 3: Update the README.** Add a short "Tab groups" paragraph next to the workspace docs, then commit with `git commit -m "docs: tab groups"`.
