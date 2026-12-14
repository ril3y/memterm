# Tab Group Enclosure Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Each tab group is drawn as a tinted, bordered rounded box containing its name pill and visible tabs. This
replaces the pill plus underline.

**Architecture:** `TabStripSegments` (MemtermCore, pure) adds padding at group boundaries and exposes each group's
horizontal span. `TabStripView` draws one layer-backed `TabGroupBoxView` per group behind the items, framed from that
span. A probe leg checks the rendered border.

**Tech Stack:** Swift 6, AppKit (CALayer), XCTest, memterm UI probe (`ProbeLegs.swift`).

**Spec:** `docs/superpowers/specs/2026-12-13-tab-group-enclosure-design.md`

## Global Constraints

- A workspace with no groups lays out exactly as today: identical frames. The `tab-group-no-groups-parity` leg stays
  unchanged and must pass.
- The box: group color fill at about 16% opacity, a 1.5pt border in the group color, inner padding of about 3pt on
  left and right. Corner radius = tab corner radius + padding.
- The padding is a gap: a click there hits nothing, and a drop there resolves the way gaps do today.
- Collapsed: the box wraps the pill, plus the active tab if it stays visible (existing rule).
- Unchanged: the pill, the tab look, selection marking, dragging, collapse, menus and persistence.
- Verification per TESTING.md: L1 XCTest for the layout math, a probe step for presented UI, and
  `scripts/verify.sh` as the gate. No on-screen probes or verify.sh while the founder is working; ask first.

## Review Focus

1. **The strip overflows into scroll mode with groups.** `contentWidth` must include the padding, or the last
   group's box and tab are clipped. Test: `testPaddingCountsInContentWidthAndScroll` (Task 1).
2. **A collapsed group whose active tab stays visible.** The box must span the pill and that tab, not just the
   pill. Test: `testCollapsedSpanIncludesTheVisibleActiveTab` (Task 1).
3. **Two groups side by side.** Each needs its own padding, so the boxes don't touch or overlap. Test:
   `testAdjacentGroupsDoNotOverlap` (Task 1).
4. **Dragging a tab across a box edge.** The drop target in the padding must equal today's target for that
   position, with no new "between" slot. Test: `testPaddingIsAGapForHitsAndDrops` (Task 1).
5. **Light chrome.** The border must stay visible where the 16% tint is faint. The probe counts border-colored
   pixels on the box's outer column (Task 3). The founder also checks it by eye on a light theme.

---

### Task 1: Group padding and spans in `TabStripSegments`

**Files:**
- Modify: `Sources/MemtermCore/TabStripSegments.swift` (the init's origin loop, around lines 75–95; add a span API)
- Test: `Tests/MemtermCoreTests/TabStripSegmentsTests.swift`

**Interfaces:**
- Produces:
  - `public static let groupPadding: Double = 3` on `TabStripSegments`.
  - `public struct TabGroupSpan: Equatable, Sendable { public let x0: Double; public let x1: Double }`, the box's
    outer edges, padding included.
  - `public let groupSpans: [String: TabGroupSpan]`, with one entry per group that has a label.

- [ ] **Step 1: Write the failing tests** in `TabStripSegmentsTests`. Use the file's existing entry/group helpers.
  - `testNoGroupsMatchesTabStripLayout`: exists. Also assert `groupSpans.isEmpty`.
  - `testGroupSpanWrapsLabelAndMembersWithPadding`: one expanded group of 2 members after an ungrouped tab. Assert:
    - `span.x0 == xOrigin(label) - groupPadding`;
    - `span.x1 == xOrigin(lastMember) + width(lastMember) + groupPadding`;
    - `xOrigin(label) == xOrigin(prevTab) + tabWidth + tabGap + groupPadding`.
  - `testCollapsedSpanWrapsOnlyThePill`: collapsed group, active tab elsewhere. Assert `span.x1 == xOrigin(label) +
    width(label) + groupPadding`.
  - `testCollapsedSpanIncludesTheVisibleActiveTab`: collapsed group whose member is active. Assert `span.x1 ==
    xOrigin(activeTab) + tabWidth + groupPadding`.
  - `testAdjacentGroupsDoNotOverlap`: groups A then B, back to back. Assert `spanA.x1 + tabGap <= spanB.x0`.
  - `testPaddingCountsInContentWidthAndScroll`: one group, `available` set exactly to the old content width (no
    padding). Assert:
    - `contentWidth == oldContent + 2 * groupPadding` when tabs are at `minTabWidth`, and `needsScroll`;
    - otherwise `tabWidth` shrinks so `contentWidth <= available`.
  - `testPaddingIsAGapForHitsAndDrops`:
    - `hitTest(x: span.x0 + 1) == nil`;
    - `dropTarget(forDragCenterX: span.x0 + 1)` equals the target for `x` just left of the padding;
    - `dropTarget(forDragCenterX: span.x1 - 1)` equals the target for the last member.

- [ ] **Step 2: Run them and see them fail**
  Run: `swift test --filter TabStripSegmentsTests`
  Expected: FAIL with "value of type 'TabStripSegments' has no member 'groupSpans'".

- [ ] **Step 3: Implement**
  - Padding comes before each group's label and after its last visible segment, where the next segment isn't in the
    same group.
  - The total padding is subtracted from the space tabs share, like the gaps are.
  - Origins shift by the accumulated padding.
  - `contentWidth` includes a trailing padding.
  - Spans are computed from the final origins.
  - With no groups, no padding is added anywhere, so the frames are identical.

- [ ] **Step 4: Run the tests and see them pass**
  Run: `swift test --filter TabStripSegmentsTests`
  Expected: all pass, the existing ones included.

- [ ] **Step 5: Commit**
  `git commit -m "Tab strip: group padding and group spans in TabStripSegments"`

### Task 2: Draw the box in `TabStripView`

**Files:**
- Modify: `Sources/memterm/TabStripView.swift`. Replace `groupUnderlines` (property line 36, created at about
  184–188, framed at about 289–299) with box views. Add `probeGroupBoxFrame(of:)` next to the other `probe…`
  accessors.

**Interfaces:**
- Consumes: `TabStripSegments.groupSpans`, `TabStripSegments.groupPadding` (Task 1).
- Produces:
  - `final class TabGroupBoxView: NSView` (in TabStripView.swift), with `func configure(color: NSColor,
    scale: CGFloat)`.
  - `func probeGroupBoxFrame(of groupId: String) -> NSRect?` on `TabStripView`.

- [ ] **Step 1: Implement `TabGroupBoxView`.** It is layer-backed and never hit-tests (`hitTest` returns nil):
  - `backgroundColor` = the color at alpha 0.16;
  - `borderWidth` = 1.5;
  - `borderColor` = the color;
  - `cornerRadius = (6 * scale).rounded() + groupPadding * scale`.
- [ ] **Step 2: Wire it.**
  - In `syncGroupLabels`, create, configure and remove boxes exactly where the underlines are today. Add each box
    with `content.addSubview(box, positioned: .below, relativeTo: nil)` so it sits behind items and labels.
  - In the layout pass (the old underline loop), frame each box from `layoutModel.groupSpans[id]`:
    - y = `inset - 2`, height = item height + 4, clamped inside `content.bounds`;
    - hidden when there is no span.
  - Remove the underline code entirely.
- [ ] **Step 3: Build and run the unit suite**
  Run: `swift build && swift test --filter "TabStripSegmentsTests|TabGroup"`
  Expected: builds, and all pass.
- [ ] **Step 4: Commit**
  `git commit -m "Tab strip: groups drawn as a tinted box around their tabs (replaces the underline)"`

### Task 3: Probe the rendered box

**Files:**
- Modify: `Sources/memterm/ProbeLegs.swift`, inside the `tab-group-collapse-click` leg (about lines 714–781).

**Interfaces:**
- Consumes: `probeGroupBoxFrame(of:)` (Task 2), `probeBitmap(_:)` and `NSBitmapImageRep.colorAt` (existing).

- [ ] **Step 1: Add the assertions.**
  - Before the collapse click, with the group expanded:
    - take `box = strip.probeGroupBoxFrame(of: id)`;
    - assert it contains the pill frame and both members' item frames;
    - count orange pixels (the leg's existing orange test) on the column `box.minX + 0.75`, between
      `box.minY + 4` and `box.maxY - 4`.
  - After the collapse:
    - assert `box.maxX <= pill.maxX + groupPadding + 1`;
    - count orange pixels on its right border column the same way.
  - Print `UIPROBE-TABGROUP-BOX expanded_contains=… expanded_border_px=… collapsed_wraps_pill=…
    collapsed_border_px=…`.
  - Fail unless the containment checks hold and both pixel counts are > 0.
- [ ] **Step 2: Build the stamped app and run the probe, after asking the founder** (the probe takes the screen in
  visible mode; quiet mode is fine if they say so).
  Run: `bash scripts/make-app.sh` (needs a clean tree; commit first), then `scripts/verify.sh`.
  Expected: the report shows `UIPROBE-PASS steps=N/N`, the `UIPROBE-TABGROUP-BOX` line with all checks true,
  `UIPROBE-TABGROUP-PARITY ... worst_delta=0.0`, and the perf legs within thresholds.
- [ ] **Step 3: Commit**
  `git commit -m "Probe: tab group box encloses its tabs and its border renders"`
