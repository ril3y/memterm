import SwiftUI
import MemtermRemoteApp
import MemtermRemoteKit

struct TreeView: View {
    @ObservedObject var session: HostSession
    let host: PairedHost

    /// The pane this screen has pushed `TerminalScreen` for. `nil` pops back
    /// here — set by a row tap, cleared by `TerminalScreen`'s own dismiss
    /// (Back, the Mac closing the pane, or a swipe-back).
    @State private var attachedPaneId: String?
    /// A brief notice shown after `TerminalScreen` auto-pops because the Mac
    /// closed the pane out from under the viewer — otherwise that return to
    /// the tree looks identical to pressing Back, which is confusing. Clears
    /// itself after a few seconds, or immediately on refresh.
    @State private var closedPaneNotice: String?

    var body: some View {
        List {
            if let banner = statusBanner {
                Section {
                    Label(banner.text, systemImage: banner.icon)
                        .foregroundStyle(.secondary)
                }
            }
            // `closedPaneNotice` is this screen's own inference (the pane left
            // the tree while its terminal was up); `session.notice` is the
            // Mac's own answer to something it would not do. Both CAN be
            // standing at once — `returnToTree(saying:)` sets the notice and
            // moves the phase to `.ready`, and that `.ready` is exactly what
            // makes `TerminalScreen` auto-pop and set the other one. So the
            // Mac's specific answer wins: told "that workspace is locked",
            // this screen must not overwrite it with its own guess that the
            // pane was closed, which in that case is not even true.
            if let notice = session.notice ?? closedPaneNotice {
                Section {
                    Text(notice)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(session.tree?.workspaces ?? [], id: \.id) { workspace in
                Section {
                    ForEach(Array(workspace.windows.enumerated()), id: \.element.id) { index, window in
                        if workspace.windows.count > 1 {
                            Text("Window \(index + 1)").font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(window.tabs, id: \.id) { tab in
                            if let group = tab.group {
                                if window.tabs.first(where: { $0.group?.id == group.id })?.id == tab.id {
                                    DisclosureGroup(isExpanded: Binding(
                                        get: { disclosures[group.id] ?? !group.collapsed },
                                        set: { disclosures[group.id] = $0 }
                                    )) {
                                        ForEach(window.tabs.filter { $0.group?.id == group.id }, id: \.id) { member in
                                            tabRows(member, locked: workspace.locked)
                                        }
                                    } label: {
                                        HStack {
                                            swatch(group.color)
                                            Text(group.name).font(.headline)
                                        }
                                    }
                                    if !(disclosures[group.id] ?? !group.collapsed),
                                       let active = window.tabs.first(where: { $0.id == window.selectedTabId && $0.group?.id == group.id }) {
                                        tabRows(active, locked: workspace.locked)
                                    }
                                }
                            } else {
                                tabRows(tab, locked: workspace.locked)
                            }
                        }
                    }
                    if workspace.windows.isEmpty {
                        Text(workspace.parked ? "Parked" : "No open windows").foregroundStyle(.secondary)
                    }
                } header: {
                    HStack { swatch(workspace.color); Text(workspace.name) }.textCase(nil)
                }
            }
            if session.tree?.workspaces.isEmpty != false {
                // "No windows are open" is a CLAIM ABOUT THE MAC, so it waits
                // until a tree has actually arrived to support it. While the
                // session is still connecting, handshaking, or waiting for its
                // first tree, the honest thing on screen is that work in
                // progress — the old emptiness test said the false thing for
                // the whole normal connect sequence, and permanently on a
                // phone with no signal.
                if let progress = progressLabel {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(progress)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if session.tree != nil {
                    Section {
                        Text("No windows are open on \(host.name) right now.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle(host.name)
        .navigationDestination(item: $attachedPaneId) { paneId in
            TerminalScreen(session: session, paneId: paneId,
                           title: session.tree?.workspaces.flatMap(\.windows).flatMap(\.tabs)
                               .first { $0.panes.contains { $0.id == paneId } }?.title ?? "Terminal",
                           onPaneClosedByHost: {
                closedPaneNotice = "That pane was closed on \(host.name)."
                Task {
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    if closedPaneNotice != nil { closedPaneNotice = nil }
                }
            })
        }
        .refreshable {
            closedPaneNotice = nil
            session.start()
        }
    }

    // MARK: - Rows

    @State private var disclosures: [String: Bool] = [:]

    @ViewBuilder
    private func tabRows(_ tab: RemoteTab, locked: Bool) -> some View {
        ForEach(Array(tab.panes.enumerated()), id: \.element.id) { index, pane in
            let disabled = locked || pane.adapter == "serial"
            Button {
                closedPaneNotice = nil
                attachedPaneId = pane.id
            } label: {
                HStack {
                    if let color = tab.color { swatch(color) }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(tab.title).foregroundStyle(.primary)
                        if tab.panes.count > 1 { Text("Pane \(index + 1)").font(.caption) }
                        if let cwd = pane.cwd { Text(cwd).font(.caption).foregroundStyle(.secondary) }
                        if disabled {
                            Text(locked ? "Workspace locked" : "Serial pane").font(.caption)
                        }
                    }
                }
            }
            .disabled(disabled)
        }
    }

    private func swatch(_ hex: String) -> some View {
        let value = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16)
        let color = value.map { Color(red: Double(($0 >> 16) & 255) / 255,
                                      green: Double(($0 >> 8) & 255) / 255,
                                      blue: Double($0 & 255) / 255) } ?? .secondary
        return Circle().fill(color).frame(width: 11, height: 11).accessibilityHidden(true)
    }

    /// What this screen is waiting for, when it has no tree to show yet.
    /// `nil` once there is nothing left to wait for — either a tree arrived or
    /// a banner above is already explaining why one will not.
    private var progressLabel: String? {
        switch session.phase {
        case .idle, .connecting:
            return "Connecting to \(host.name)…"
        case .handshaking:
            return "Checking this Mac's identity…"
        case .ready, .attached:
            return session.tree == nil ? "Asking \(host.name) what's open…" : nil
        case .offline, .unreachable, .failed:
            return nil
        }
    }

    /// The icon matters as much as the sentence: an orange "no Wi-Fi" symbol
    /// next to "This Mac no longer allows this device" sends the person to
    /// check their network for a permission problem.
    private var statusBanner: (text: String, icon: String)? {
        switch session.phase {
        case .offline(let since):
            if let since {
                return ("\(host.name) has been offline since \(since.formatted(date: .omitted, time: .shortened)).",
                        "moon.zzz")
            }
            return ("\(host.name) is offline.", "moon.zzz")
        case .unreachable:
            // The transport's own error text is deliberately not shown: it is
            // jargon at best, and a sentence the person can act on is the
            // whole point. The kit is already retrying.
            return ("Can't reach the relay for \(host.name). Still trying…", "wifi.slash")
        case .failed(let reason):
            return (reason, "exclamationmark.triangle")
        case .idle, .connecting, .handshaking, .ready, .attached:
            return nil
        }
    }
}
