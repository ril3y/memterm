# Tab groups inside a workspace

**Status:** design for founder approval, 2026-11-30. Approach A chosen by the
founder ("a yes").

## Why

The founder's workspaces have outgrown one tab row. The Synthetos workspace
holds 12 tabs (TinyG firmware, several codex sessions, shopify, CNCJS, xboot,
switchboard, forumbot, solidcraft, two sc-g2neo), and titles already truncate
("codex2…cdcounts"). The founder wants to gather related tabs into a named
group and fold groups away, one at a time or all at once, without leaving the
workspace.

Workspaces stay what they are (FR-49..52): a whole tab set, swapped in place.
A group is lighter: it only folds some of the current workspace's tabs behind
a label.

## What the founder asked for

- Select several tabs: click, ⌘-click, ⇧-click.
  - The founder said "ctrl click". On macOS ⌃-click is the system right-click,
    so ⌘-click is used instead (my call, stated to the founder).
- Right-click → **Add to Group ▸ New Group… / ‹existing group›**.
- Click a group's label to collapse or expand it.
- Collapse or expand every group at once.
- A collapsed group whose agent needs you shows it with animation ("the
  animation, the blink or something").

## Goals

1. Groups of tabs inside one workspace, each with a name and a color.
2. Multi-select in the tab strip, plus grouping from the tab context menu.
3. Collapse/expand per group, and Collapse All / Expand All.
4. Groups, membership, order and collapsed state survive quit, crash and
   relaunch, and parking/reopening a workspace (same restore pipeline, FR-56).
5. Agent status (FR-61/62) stays visible when a group is collapsed.

## Non-goals (v1)

- Groups that span workspaces or windows.
- Nested groups.
- Showing groups on the phone or browser remote client. The remote tree stays
  a flat tab list (RemoteTree is unchanged), so a remote viewer simply sees all
  tabs.
- Saving groups as templates or reopening a closed group from the Timeline.

## Anti-goals (a failure even if it technically works)

- Hiding a tab whose agent needs the founder. A collapsed group must never
  swallow a needs-you signal.
- Anything that re-executes, restarts or detaches a tab's processes when its
  group collapses. Collapsing is purely visual: tabs, ptys and processes stay
  alive, exactly like an unselected tab today.
- Making plain tab use slower or busier. A workspace with no groups must look
  and behave exactly as today.

## Approaches considered

- **A. Groups inside the existing tab strip (Chrome style). Chosen.**
  - A group is metadata: id, name, color, collapsed flag. Tabs carry a group
    id.
  - The strip renders a label before each group's tabs. Collapsing hides
    those tabs behind the label.
  - Reuses the strip, drag, colors and agent indicators. Persistence is one
    table plus one column.
- **B. A second row for the open group.** It costs vertical space whenever a
  group is open, and stacks a third horizontal bar under the workspace bar.
- **C. Groups as nested workspaces.** It reuses workspace code, but blurs the
  difference between swapping the whole tab set and folding some tabs away.

## Design

### Model (MemtermCore, L1-tested)

- `TabGroup { id: String, name: String, color: String, collapsed: Bool }`.
  - Colors come from the existing tab color presets (`Color ▸` in the tab
    menu), so groups and tabs share one palette.
  - Name length is capped like tab titles.
- Each tab has an optional `groupId`. A group lives in exactly one window
  (one `WindowHostController`'s strip) of one workspace (my call: tab order,
  the strip and contiguity are all per window today).
- Membership is stored on the tab (`TerminalWindowController.tabGroupId`)
  and group metadata lives in one app-level table keyed by group id
  (correction found while planning: a workspace switch swaps a host's whole
  tab set, so per-host group state would be wrong; on the tab, groups travel
  wherever their tabs go). A group's window is the window holding its tabs.
- **Contiguity invariant:** a group's tabs are always adjacent in tab order,
  and the group's label sits immediately before its first tab. A pure
  `TabGroupOrder` function enforces this after every mutation (add to group,
  remove, drag reorder, tab close, tab moved to another workspace). L1 tests
  cover each mutation.
- Membership rules:
  - **Add to group:** the selected tabs move, preserving their relative
    order, to the end of the target group (or form a new group at the
    position of the first selected tab).
  - **Drag reorder:**
    - Dropping a tab between two tabs of a group joins that group.
    - Dropping it outside any group leaves its group.
    - Dragging a group's label moves the whole group.
  - **A tab moved to another window or workspace** leaves its group. That
    covers Move to Workspace, the drag onto a workspace chip, Move Tab to New
    Window and Merge All Windows. Merging windows never joins groups: each
    merged window's groups come along as separate groups, even if names
    match (my call).
  - **Empty groups are removed.** When a group's last tab closes or leaves,
    the group goes too.
  - **New tab (⌘T):** opens ungrouped at the end of the strip, as today (my
    call; predictable, and it avoids silently growing a group).

### Tab strip

- **Layout:** `TabStripLayout` today gives every tab equal width. It becomes a
  segment list: a group label segment (fixed width, fitted to the name with a
  cap), then that group's tab segments, or no tab segments when collapsed.
  The equal-width logic applies to the visible tabs; labels take their own
  width first. Hit-testing and drop-index logic move to the segment model.
  This is the main refactor, and it is pure and L1-tested.
- **Group label:** a rounded pill in the group's color with its name.
  - Collapsed, it adds the tab count (`g2neo ▸ 2`).
  - Expanded, a thin line in the group color runs under the group's tabs, so
    membership is visible.
- **No groups = today's strip.** With no groups in the workspace, the segment
  list is exactly today's tab list (a probe asserts identical tab frames).
- **Selection** (my calls on the details):
  - The strip keeps a selection set alongside the selected (active) tab.
  - Plain click selects one tab and clears the set. When the pressed tab is
    already in a multi-selection, the clear waits for mouse-up, so the press
    can start a drag of the whole selection.
  - ⌘-click toggles a tab in the set.
  - ⇧-click selects the range of visible tabs from the active tab to the
    clicked one. It may cross group labels; hidden tabs are not included.
  - **Dragging a selected tab moves the whole selection** (as in browsers),
    keeping its order. The usual drop rules apply: inside a group joins it,
    outside leaves.
  - Selected tabs show a highlight distinct from the active tab.
  - Esc, a plain click, a workspace switch, or collapsing a group that holds
    selected tabs clears the set. A closed tab drops out of it.
- **Right-click on a tab:**
  - On a tab inside the selection, the menu acts on every selected tab.
  - On a tab outside it, the menu acts on that tab only (Finder's rule).
  - With several tabs targeted, the header reads "3 Tabs". Only these items
    act on all of them: Add to Group, Remove from Group, Color, Move to
    Workspace, Close Tabs (one confirm covering every running process, via
    the existing close-confirm path). Rename, New Workspace from Tab, Forget
    Tab Memory and extension items are disabled for a multi-selection (my
    call: Forget is destructive and the others are inherently single).
  - New items: **Add to Group ▸** (`New Group…`, then existing groups in strip
    order) and **Remove from Group** (when any target is grouped).
  - `New Group…` opens a small sheet: a name field (default "Group N") and the
    color presets.
- **Click a label** to toggle collapsed. **Right-click a label** for:
  Rename…, Color ▸, Ungroup (tabs stay, group removed), Close Group (closes
  its tabs through the existing close-confirm path), and Collapse All Groups /
  Expand All Groups.
- **View menu:** Collapse All Tab Groups / Expand All Tab Groups, each with a
  shortcut. The builder picks keys that don't collide with existing bindings
  and lists them.
- **Hidden tabs are revealed when targeted:**
  - Selecting a tab that is inside a collapsed group expands that group. All
    user-driven selection goes through one reveal point (the strip's
    select path). That covers ⌘1–9, the Agents list click, a notification
    click and remote attach focus.
  - ⌘1–9 index all tabs in strip order, hidden ones included (my call,
    matching browsers).
  - ⌃Tab / ⌃⇧Tab cycling skips collapsed tabs (my call, matching browsers).
  - A workspace switch restoring its selection never changes any group's
    collapsed state (the display rule below keeps the active tab visible).
- **The active tab is never hidden** (my call). Visibility is a display rule,
  not stored state: a tab is hidden when its group is collapsed AND it is not
  the active tab. So:
  - Collapsing the group you are working in (label click or Collapse All)
    keeps your current tab showing beside the label, and the rest fold.
  - `collapsed` stays true in storage. When you select a tab outside the
    group, the previously active one folds away too.
  - The pill count is the group's total tab count.

### Agent status on a collapsed group (FR-61/62)

- A collapsed label shows the strongest state among its tabs, with the same
  precedence as tabs today: blocked > done > working.
  - **Blocked (needs you):** the label pulses in orange (an animated
    glow/blink, which is the founder's ask) and shows the orange dot.
  - **Done, unseen:** a green dot.
  - **Working:** the existing spinner.
- **Reduce Motion:** when the system setting is on, the pulse becomes a
  steady orange dot.
- The pulse is driven by a phase value the probe can pin, so the bitmap check
  samples a deterministic frame (my call; a free-running CAAnimation makes
  the check timing-dependent).
- Notifications, the Dock badge and the workspace chip are unchanged; they
  already count per tab. Clicking a needs-you notification for a tab in a
  collapsed group expands the group (see above).

### Persistence (schema v8)

- New table: `tab_groups (id TEXT PRIMARY KEY, workspace_id TEXT, name TEXT,
  color TEXT, collapsed INTEGER, updated_at INTEGER)`. A group has no stored
  position or window: its label sits before its first tab, tab `ord` carries
  the order, and its tabs' `window_id` says which window (journaled window ids
  are the first tab's id, so they are not stable enough to key a group on).
- New column: `tabs.group_id TEXT`.
- Migration v7 → v8 follows the existing `ALTER TABLE` pattern. Rows without a
  group id are ungrouped tabs, so old databases restore exactly as before.
- **Journaled through `StateStore`'s writer queue** with the topology
  capture. The topology snapshot gains the host's groups and each tab's group
  id, and `saveTopology(scope:)` deletes and rewrites `tab_groups` for the
  same scope in the same transaction as `tabs`. Groups with no tabs are
  dropped at capture time. Parking a workspace keeps its groups; reopening it
  restores them.
- **On restore**, a tab whose `group_id` names no existing group is
  ungrouped. If a group's tabs come back split, its members are gathered to
  the position of its first member in `ord` order. Then the contiguity
  invariant holds.
- **Archive:** closing a tab archives it as today. Group membership is not
  archived (my call). Forget-everything deletes `tab_groups` rows with the
  rest.

### Requirements

New FR-67 in REQUIREMENTS.md (tab groups: model, selection, menus, collapse,
persistence, agent visibility, no-groups parity). Code comments cite it.

## Testing

- **L1:**
  - `TabGroupOrder`: every mutation keeps groups contiguous; empty groups are
    removed; dangling ids are ungrouped.
  - Segment layout: widths, collapsed segments, hit-test and drop index,
    no-groups parity with today's numbers.
  - Selection set rules.
  - Collapsed-label status precedence.
  - `StateStore` round trip and the v7 → v8 migration.
- **Probe legs** (stateful ones via `runner.addStateful`, so they run in both
  fresh and restored worlds):
  - **Grouping:** select three tabs (⌘-click through the real mouse path),
    choose Add to Group ▸ New Group through the real menu action, and assert
    contiguity and the label.
  - **Collapse/expand:** click the label, then assert the tabs are hidden and
    the label shows the count. Add a rendered-bitmap check of the pill.
  - **All groups:** Collapse All / Expand All through the menu.
  - **Reveal:** selecting a hidden tab via ⌘-number expands its group.
  - **Survives:** groups, order and collapsed state come back in the restored
    world.
  - **Agent:** a fake blocked agent in a collapsed group. With the pulse
    phase pinned, the label shows orange (bitmap), and the notification probe
    sink still records the alert.
  - **Active tab stays:** collapsing the group that holds the active tab
    leaves that tab visible; selecting another tab folds it.
  - **Multi-select:** ⌘-click and ⇧-click build the set, a multi-tab Close
    asks once, and dragging a selected tab moves the whole selection.
  - **No-groups parity:** tab frames are identical to the pre-feature layout.
  - `forget-everything-empties-archive` stays the last leg.
- **L3 smoke:** a persisted group with collapsed state survives `--smoke=save`
  → `--smoke=verify`.
- **Gate:** `scripts/verify.sh` against a clean stamped app; perf legs unchanged.

## Left to the builder

- Exact pill metrics, label width cap, the selection highlight look and the
  pulse timing, within the existing tab strip styling. Confirm with a
  rendered check.
- Shortcut keys for Collapse/Expand All (unused combinations, listed in the
  plan).
- Whether the segment refactor lives in `TabStripLayout` or a new type, as
  long as the no-groups parity probe holds.
