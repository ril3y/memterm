# Agents list grouped by host, collapsed by default (short design)

Founder request (2026-12-13): "the agents menu, i think it should be by host and a drop down to show them right now
its growing alot perhaps we can have agents shown to show all of them too but it should be minimized by default."
Mockup approved 2026-12-14 (`.superpowers/mockups/agents-by-host.html`, four states), with one correction: rows never
wrap.

## Intent

The sidebar's Agents section lists every agent pane in one flat list, and with many agents it crowds out the
workspace chips. Group it by host and start it folded, without hiding that an agent needs you.

## Approaches

- **Grouped, collapsed sidebar section with a Hosts | All switch. Chosen** (the mockup).
- Leave the sidebar flat and only group Window ▸ Agents. Rejected: the sidebar is what grows.
- Put the list in a popover off a sidebar button. Rejected: an extra click every time, and the needs-you signal moves
  off screen.

## Design

- **Section header** `▸ Agents  7 · ●1`: the agent count, plus an orange dot and count when any agent needs you.
  A click opens or folds the section. **Folded by default.**
- **Opened:** a `Hosts | All` switch (Hosts by default), then:
  - **Hosts:** one row per host (`▸ zeus  ●1 · 2`), each folded by default. "This Mac" first, then the other hosts
    alphabetically, so rows don't jump as states change. Opening a host lists its agents indented, needs-you first;
    a click jumps to the tab (unchanged).
  - **All:** the current flat list, needs-you first, with each agent's host at the right.
- **Nothing hides an alert:** a folded section or host shows its needs-you count in orange. It does not open by itself.
- **No wrapping:** every row is one line. A long name is cut with "…"; the count, state or host on the right always
  shows.
- **Remembered:** section open, mode, and which hosts are open are saved in the state database (`meta` key
  `agents_list_view`) and shared by all windows.
- **A pane's host:** a Hosts tab uses its host's label. A plain `ssh` tab uses the ssh destination (alias, else
  hostname). Anything else is This Mac.
- **Window ▸ Agents:** one section per host (a section header with the host name, then its agents), then the
  messaging items as today. Every agent stays one click away.
- **Unchanged:** agent detection and states, row click to reveal, the Dock badge, notifications, chip badges.

## Where it lives

- MemtermCore `AgentList`: `AgentListEntry.host`, `AgentListViewState` (Codable), and
  `AgentList.rows(_:state:) -> [AgentListRow]`, a pure function. L1 tests cover default folded, header counts,
  host order and counts, a folded host's needs-you count, the All mode, and state round-trip.
- App: `PaneView.agentHost` set in the 2 s poll; `AgentListView` renders the rows; the menu is grouped.
- Probe: the agent-list leg opens the section (All mode) for its existing row checks. It adds checks that the
  default is folded with the needs-you count on the header, that Hosts mode shows the host row with its orange
  count, and that a long name stays on one line.
