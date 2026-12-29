import AppKit
import Foundation
import MemtermCore
import MemtermRemoteKit

// Remote attach (decision doc 2026-09-19): the half of RemoteHost that knows
// about memterm's live model. Everything here runs on the MAIN thread —
// RemoteHost hops before calling in — because it reads the window/tab/pane
// graph and writes into SwiftTerm.
//
// Split out of RemoteHost.swift purely for size: the socket half is about
// bytes and keys, this half is about panes. Nothing here touches the wire.
//
// The doctrine the dispatcher enforces: a remote client can do exactly what a
// local keyboard can do to the same pane, and nothing else. Every case below
// ends in a call the local UI also makes — there is no side channel that
// bypasses the terminal, so the denylist and consent rules hold remotely by
// construction.

extension RemoteHost {

    /// Workspaces whose panes may not be attached. Always empty in this
    /// project: workspace locks are a separate follow-up, and the spec's
    /// `locked` field and refusal path exist here (and are exercised) so the
    /// protocol does not have to change when locks land.
    var lockedWorkspaceIds: Set<String> { [] }

    func dispatch(_ message: RemoteMessage, session: Session) {
        log("← \(message.tag) from \(session.deviceId)")
        switch message {
        case .list:
            send(.tree(buildTree()), to: session.deviceId)

        case .attach(let paneId, let includeHistory, let styled, let appScroll):
            attach(paneId: paneId, includeHistory: includeHistory, styled: styled, appScroll: appScroll,
                   session: session)

        case .scroll(let lines):
            // The person's own swipe, for the attached pane only; the pane
            // decides at delivery whether the program still wants the wheel.
            guard let id = session.attachedPaneId, let stream = streams[id] else { return }
            stream.scroll(lines: lines)

        case .detach:
            detach(session: session)

        case .input(let bytes):
            // Remote attach (final-review Important 1): a pane that was
            // pruned out from under this session (closed locally, then
            // pruneClosedPanes() cleared attachedPaneId on the next
            // broadcastTreeChanged()) must tell the device so, not just go
            // quiet — the client already saw tree-changed and a still-firing
            // input deserves an explicit answer rather than silence.
            guard let paneId = session.attachedPaneId else {
                send(.refused(reason: "unknown-pane"), to: session.deviceId)
                return
            }
            streams[paneId]?.input(bytes)

        case .resize:
            // Legacy viewers can ask for their viewport size. The desktop owns
            // the PTY. Report its actual grid so old clients remain in sync.
            guard let id = session.attachedPaneId, let stream = streams[id] else { return }
            let grid = stream.gridSize
            send(.resized(cols: grid.cols, rows: grid.rows), to: session.deviceId)

        case .newTab(let workspaceId):
            newTab(workspaceId: workspaceId, session: session)

        case .unlock(let workspaceId, _):
            unlock(workspaceId: workspaceId, session: session)

        case .historyRequest(let before):
            // Read-only: rows this pane already printed, for the attached pane only.
            guard let id = session.attachedPaneId, let stream = streams[id] else {
                send(.refused(reason: "unknown-pane"), to: session.deviceId)
                return
            }
            send(stream.historyPage(before: before), to: session.deviceId)

        case .imageChunk(let chunkPane, let id, let index, let count, let bytes):
            // Pasted from the phone: typed into the attached pane as a path
            // (never submitted), exactly like an image pasted on the Mac.
            guard let paneId = session.attachedPaneId, let stream = streams[paneId] else {
                send(.refused(reason: "unknown-pane"), to: session.deviceId)
                return
            }
            // Sent to another pane (a delayed transfer after a switch): dropped.
            guard chunkPane == paneId else { return }
            if let image = session.image.add(id: id, index: index, count: count, bytes: bytes) {
                stream.pasteImage(image.data, fileExtension: image.fileExtension)
            }

        case .tree, .screen, .output, .treeChanged, .refused, .resized, .historyPage, .scrollMode:
            // Host→client messages. A client sending one is confused or
            // hostile; either way there is nothing to do with it.
            break
        }
    }

    // MARK: - Tree

    /// The same tree the timeline lists: workspaces → windows → tabs → panes.
    ///
    /// Windows come from the live hosts rather than the journal, because a
    /// remote viewer is attaching to what is RUNNING, not to what was saved.
    /// A window is named by its first tab's id — the journal's own convention
    /// — so the id is stable for as long as that window has tabs.
    func buildTree() -> RemoteTree {
        RemoteTree(workspaces: remoteWorkspaces().map { workspace in
            let windows = app.hosts
                .filter { $0.workspaceId == workspace.id }
                .compactMap { host -> RemoteWindow? in
                    guard let windowId = host.tabs.first?.tabId else { return nil }
                    return RemoteWindow(id: windowId, tabs: host.tabs.map { tab in
                        let group = tab.tabGroupId.flatMap { self.app.tabGroups[$0] }.map {
                            RemoteTabGroup(id: $0.id, name: $0.name, color: $0.color, collapsed: $0.collapsed)
                        }
                        return RemoteTab(id: tab.tabId, title: tab.displayTitle,
                                  panes: tab.allPanes().map(Self.remotePane), color: tab.tabColor, group: group)
                    }, selectedTabId: host.selectedTab?.tabId)
                }
            return RemoteWorkspace(
                id: workspace.id,
                name: workspace.name,
                color: workspace.color,
                locked: lockedWorkspaceIds.contains(workspace.id),
                parked: workspace.isParked,
                windows: windows)
        })
    }

    /// The workspaces a remote client sees: parked ones are left out. They
    /// have no running panes, and the phone never unparks one.
    private func remoteWorkspaces() -> [WorkspaceRow] {
        (app.memory?.store.listWorkspaces() ?? []).filter { !$0.isParked }
    }

    private static func remotePane(_ pane: PaneView) -> RemotePane {
        // The adapter kind tells a client what it is looking at; serial panes
        // are listed honestly even though they cannot be attached yet.
        RemotePane(id: pane.paneId,
                   adapter: pane is SerialPaneView ? "serial" : "shell",
                   cwd: pane.lastKnownCwd)
    }

    // MARK: - Attach / detach

    private func attach(paneId: String, includeHistory: Bool, styled: Bool, appScroll: Bool = false,
                        session: Session) {
        guard let pane = app.controllers.flatMap({ $0.allPanes() })
            .first(where: { $0.paneId == paneId })
        else {
            send(.refused(reason: "unknown-pane"), to: session.deviceId)
            return
        }
        // Locks are a later project; the branch exists so the wire contract
        // (and the client's handling of it) is settled now.
        if let workspaceId = workspaceId(ofPane: paneId), lockedWorkspaceIds.contains(workspaceId) {
            send(.refused(reason: "locked"), to: session.deviceId)
            return
        }
        // A serial pane's bytes come from the IOKit reader, not the pty taps
        // RemotePaneStream listens on, so attaching one would show a viewer a
        // frozen screen. Refusing is the honest answer.
        if pane is SerialPaneView {
            send(.refused(reason: "unsupported"), to: session.deviceId)
            return
        }

        // One pane at a time per device: attaching elsewhere detaches first.
        detach(session: session)

        let stream = streams[paneId] ?? RemotePaneStream(pane: pane)
        streams[paneId] = stream
        session.attachedPaneId = paneId
        // addViewer sends the current screen, then every chunk. The closure
        // is the ONLY thing that keeps this viewer alive, so it must not
        // retain the host: a dropped session must be able to free it.
        let palette = app.config.ansiColors?.map { UInt32($0.red) << 16 | UInt32($0.green) << 8 | UInt32($0.blue) }
        stream.addViewer(session.deviceId, includeHistory: includeHistory, styled: styled, palette: palette,
                         appScroll: appScroll) { [weak self] message, completion in
            guard let self else { completion(); return }
            self.send(message, to: session.deviceId, completion: completion)
        }
    }

    private func detach(session: Session) {
        guard let paneId = session.attachedPaneId else { return }
        removeViewer(session.deviceId, from: paneId)
        session.attachedPaneId = nil
    }

    /// Drops one viewer and, when it was the last, the stream itself — which
    /// is what removes the pane's output tap, so an unwatched pane pays
    /// nothing per chunk.
    func removeViewer(_ deviceId: String, from paneId: String) {
        guard let stream = streams[paneId] else { return }
        stream.removeViewer(deviceId)
        if stream.viewerCount == 0 { streams[paneId] = nil }
    }

    /// Forgets streams whose pane is gone (its tab was closed locally) and
    /// clears the viewers that were watching it. Without this, closing a tab
    /// under an attached phone would leave the host holding the dead pane and
    /// the device believing it is still attached; the client learns the truth
    /// from the `tree-changed` that follows.
    func pruneClosedPanes() {
        guard !streams.isEmpty else { return }
        let live = Set(app.controllers.flatMap { $0.allPanes() }.map(\.paneId))
        for paneId in Array(streams.keys) where !live.contains(paneId) {
            streams[paneId] = nil
        }
        for session in sessions.values {
            if let paneId = session.attachedPaneId, !live.contains(paneId) {
                session.attachedPaneId = nil
            }
        }
    }

    private func workspaceId(ofPane paneId: String) -> String? {
        app.controllers
            .first { $0.allPanes().contains { $0.paneId == paneId } }?
            .workspaceId
    }

    // MARK: - New tab

    /// A plain shell tab in the named workspace — the same thing ⌘T does, and
    /// never a command: a remote client may open a terminal, not run one.
    ///
    /// This mirrors `ExtensionHost.openTab`: join the workspace's existing
    /// non-dropdown host, or give a workspace with no window a fresh host,
    /// and never yank the user to another workspace.
    private func newTab(workspaceId: String, session: Session) {
        // A parked workspace is unknown here: a new tab would unpark it.
        guard remoteWorkspaces().contains(where: { $0.id == workspaceId }) else {
            send(.refused(reason: "unknown-workspace"), to: session.deviceId)
            return
        }
        if lockedWorkspaceIds.contains(workspaceId) {
            send(.refused(reason: "locked"), to: session.deviceId)
            return
        }
        // A new tab there would start an SSH login; hosts are not managed
        // from the phone (Hosts spec v1).
        if app.hostEnrollment(forWorkspace: workspaceId) != nil {
            send(.refused(reason: "unsupported"), to: session.deviceId)
            return
        }
        let controller = TerminalWindowController(app: app, workspaceId: workspaceId,
                                                  initialCwd: nil)
        app.registerController(controller)
        let isActive = workspaceId == app.activeWorkspaceId
        if let host = app.hosts.first(where: { $0.workspaceId == workspaceId }) {
            host.attach(controller, select: isActive)
        } else {
            let fresh = app.makeHost(frame: nil)
            fresh.attach(controller, select: true)
            // Not the active workspace: the fresh host stays a hidden holder
            // that FR-59's switch machinery presents later.
            if isActive { fresh.showWindow(nil) }
        }
        app.materializedWorkspaceIds.insert(workspaceId)
        app.memory?.scheduleTopologySave()
        // refreshWorkspaceChips broadcasts tree-changed to every session,
        // including this one — the client re-lists and finds the new tab.
        app.refreshWorkspaceChips()
    }

    // MARK: - Unlock (hook)

    /// No workspace is lockable yet, so the honest answer is always a
    /// refusal. The rate limiter still runs, and still comes first: the whole
    /// point is that a device cannot learn anything by asking repeatedly, and
    /// that property has to hold from the day the protocol exists.
    private func unlock(workspaceId: String, session: Session) {
        guard unlockLimiter.allow(deviceId: session.deviceId,
                                  at: Date().timeIntervalSince1970)
        else {
            send(.refused(reason: "rate-limited"), to: session.deviceId)
            return
        }
        send(.refused(reason: "locked"), to: session.deviceId)
    }
}
