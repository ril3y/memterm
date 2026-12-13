# Tab groups: the group encloses its tabs (short design)

Founder request (2026-12-13): "the tabs were supposed to be inside of the group like encapsulating it."
Chosen from browser mockups: **option A, a tinted box with the name pill inside.**

## Intent

Grouping should read at a glance. Today a group is a colored name pill plus a thin line under its tabs, which reads
as a label next to some tabs, not as a container. The group should look like a box the tabs sit in.

## Approaches (from the mockups)

- **A. Tinted box, name pill inside. Chosen.** Fits the current strip height. Makes containment the clearest.
- B. Outline box with the name on its top border. Needs the strip about 8pt taller for the name. Rejected for the
  height cost.
- C. Tinted background, no border. Softest. Rejected because group edges get lost on dark themes.

## Design

- **The box.** One rounded rectangle per group, drawn behind the group's label and its visible tabs. It is filled
  with the group color at low opacity (about 16%) and has a 1.5pt border in the group color. Its corner radius is
  the tab corner radius plus the inner padding, so the corners nest. It replaces the underline.
- **Spacing.** The box has a small inner padding (about 3pt) on its left and right, and the layout leaves that
  room at each group boundary. The rule stays: a workspace with no groups lays out exactly as today. The padding is
  a gap for hit-testing: a click there selects nothing, and a drop there lands between segments as gaps do today.
- **Collapsed.** The box shrinks to wrap only the pill (`g2neo ▸ 2`). The active tab that stays visible in a
  collapsed group (existing rule) sits inside the box with the pill.
- **Unchanged.**
  - The pill, its colors and its agent pulse.
  - Tab look inside the box. The selected tab keeps its highlight and the selection set keeps its marking.
  - Dragging, collapse/expand, menus and persistence. This is purely visual plus the padding in the layout.
- **Dragging.** While a label or tab is dragged, the boxes follow the live layout each pass, like the underline
  does now. A tab dragged out of its group leaves the box when the group membership changes on drop.
- **Themes.** The same tint and border on light and dark chrome. The border keeps the edge visible where the tint
  is faint.

## Where it lives

- `TabStripSegments` (MemtermCore): add group-boundary padding to the segment origins and expose each group's span
  (x0, x1) for the box. Pure and L1-tested: span math, collapsed span, and no-groups parity (identical frames).
- `TabStripView`: replace `groupUnderlines` with one box view per group, layer-backed, behind the items.
- Probe: the existing group legs gain a rendered-bitmap check that the box's border color appears around an
  expanded group and a collapsed pill; the no-groups parity leg stays as is.

## Left to the builder

Exact opacity, border width and padding, within the values above, tuned by eye on light and dark themes.
