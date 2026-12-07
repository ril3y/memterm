# Hosts sidebar and first helper slice

Status: founder-directed (2026-12-07); extends `2026-12-04-hosts-design.md`.

## Intent

The founder works across this Mac and several SSH hosts (snowcrash, a QNAP NAS). They want hosts to sit beside
workspaces in the sidebar, and connecting to a host should bring back everything that was open there. The helper
(VS Code-style, already designed) is what eventually lets memterm know each remote tab's folder and agent session.

## Founder decisions

- The sidebar has a **This Mac** section listing local workspaces and one section per added host listing that
  host's workspaces.
- The **+** button offers New Workspace, New Workspace on a host, and Add Host.
- Clicking a host connects to it and reopens its sessions that were active (not parked).
- Each workspace belongs to exactly **one place**: this Mac or one host. This was Claude's call; the founder said
  they don't care.
- After Replace (Reopen as a Hosts tab), memterm asks whether to close the original session.
- Build the helper slice and the sidebar both.

## Approaches considered

1. **A workspace "home" column (chosen).** `workspaces.host_enrollment_id` is null for this Mac and set for a host.
   - Sections are a grouping of the existing workspace list.
   - Tabs in a host workspace are Hosts panes for that host.
   - Pros: reuses the workspace machinery (switching, parking, restore, chips).
   - Cons: a migration (schema v10).
2. **A separate host tree in the sidebar.** Rejected: it would duplicate workspace switching, parking and restore.
3. **Mixed workspaces.** Rejected: the host could only save part of a workspace, and sections would blur.

## Design

### Store

Schema v10 adds `workspaces.host_enrollment_id TEXT` (null = this Mac).
- `createWorkspace(…, hostEnrollmentId:)` sets it on creation.
- `WorkspaceRow.hostEnrollmentId` exposes it.
- `removeHostEnrollment` turns that host's workspaces back into this-Mac workspaces. Their panes then restore as
  ordinary shells, as the slot fallback already does.

### Tabs

- ⌘T and the strip's + in a host workspace open a Hosts tab on that host.
- Splitting a Hosts pane already opens another Hosts pane.
- A local tab cannot be created in a host workspace. Moving a tab into a workspace of the other kind is refused,
  with a short message.

### Sidebar

- Vertical bar position: section headers "This Mac" and each host's label, with workspace chips under each.
- Top bar position: host workspaces carry a small host badge, and there are no section headers (no room).
- A host header shows a connection state dot: connected when any Hosts pane on it has a live session (that pane's
  own ssh is running and `ssh -O check` succeeds).
- Clicking a host header connects it:
  - For every Hosts pane in that host's non-parked workspaces that is waiting at memterm's own "Press Enter to
    connect/reconnect" prompt, memterm sends that prompt its Enter. This only happens when that pane's foreground
    is memterm's wrapper and not ssh, so nothing is ever typed into a remote program. The click is the consent.
  - The first pane to connect authenticates (it is selected so the person can log in), and the others join its
    shared connection.
  - Parked host workspaces are not touched.
- Connect also restores, in the background, This Mac workspaces that hold a saved session on the host (from Reopen
  or Shell ▸ New Hosts Tab). This is a deliberate side effect: those workspaces' local tabs start too, hidden,
  exactly as switching to them later would.
- A missing transport never changes where a pane belongs. A Hosts pane whose connection can't be set up is an
  error pane that keeps its host and pane ID, and splitting it opens another pane on that host.
- Right-clicking a header offers New Workspace on this host, Connect, and Remove Host. Remove asks for confirmation
  and keeps the panes as local shells.

### +

The + button opens a menu with New Workspace, one New Workspace on ‹host› entry per added host, and Add Host…. Add
Host… uses the existing parse and enroll flow, then creates that host's first workspace with one Hosts tab.

### Helper slice 1 (Codex's recommendation, `hosts-helper-slice-codex.md`)

1. **Consent and preflight.** The first connection of an enrolled host whose helper isn't installed shows a sheet
   before anything is written. The sheet lists:
   - the account
   - the resolved store path and its filesystem
   - what will be installed
   - whether the Codex and Claude session folders look persistent

   The preflight is read-only and runs on a non-PTY channel over the shared connection.
2. **Install.** The helper bytes go to `<store>/helper/v1/<sha256>/helper.sh`, written exclusively in a verified
   private directory. The Mac reads the file back and compares it before use, and nothing is ever replaced. If two
   Macs install at once, the first finished copy is verified and reused.
3. **Hello and storage check on each new master.**
   - It reports the OS, UID, home, boot ID, store UUID (store-init once on approval, store-info read-only after)
     and storage classes.
   - The host section shows "Helper ready", plus a storage line such as "Codex sessions on RAM storage".
4. **Process discipline.**
   - stdout and stderr are drained concurrently, under one deadline.
   - A banner or trailing bytes on stdout is a failure.
   - Every field is validated before anything is stored.
5. **Master generation.** The prerequisite Codex flagged: each new master gets a fresh ControlPath, which helper
   jobs bind to. The pane wrapper reads the current path for its host from a private file that the app rewrites
   when it starts a new generation.

Deferred to the next slice: per-pane launch receipts, sampling, Adapters attribution, ⌘R offers after reconnect,
and the host-side workspace record and second-Mac import.

## Non-goals

- Keeping remote processes alive.
- Auto-running resume commands.
- Mixed local and host workspaces.
- Phone management of hosts.

## Verification

- L1 tests: the v10 migration and round trip; workspace home on create; host removal reverting workspaces; section
  grouping (pure `WorkspaceSections.group(rows:enrollments:)`); the + menu model; the connect selector (only panes
  at memterm's prompt).
- Helper slice: a fake ssh and sh fixtures per Codex's list.
- On-screen probes stay on hold while the founder works on this machine.
