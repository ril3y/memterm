import SwiftUI
import MemtermRemoteApp
import MemtermRemoteKit

/// The app's home screen: every Mac this device has been allowed into.
/// Tapping a row starts that Mac's `HostSession` and pushes `TreeView`.
struct MacsView: View {
    @ObservedObject var model: AppModel

    @State private var navigationID = UUID()
    @State private var isPresentingPair = false
    /// The host a swipe-to-delete is confirming removal of. A sheet/alert
    /// keyed by an optional id, rather than a bare `Bool`, so the
    /// confirmation always names the right row even if the list reorders
    /// while it is up.
    @State private var pendingRemoval: PairedHost?

    var body: some View {
        NavigationStack {
            Group {
                if model.hosts.isEmpty {
                    ContentUnavailableView(
                        "No Paired Macs",
                        systemImage: "desktopcomputer",
                        description: Text("Tap + and scan the pairing code memterm shows on your Mac.")
                    )
                } else {
                    List {
                        // The one thing this app can detect but not fix: the
                        // identity key every Mac below was paired against is
                        // gone, so they will all refuse this device until it is
                        // paired again. Without this the person sees only
                        // handshakes that fail for no stated reason.
                        if let notice = model.identityNotice {
                            Section {
                                Label(notice, systemImage: "key.slash")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        ForEach(model.hosts) { host in
                            NavigationLink {
                                MacSessionHost(model: model, host: host)
                            } label: {
                                MacRow(host: host)
                            }
                            .swipeActions {
                                Button(role: .destructive) {
                                    pendingRemoval = host
                                } label: {
                                    Label("Remove", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .onAppear {
                model.stopSession()
                model.reloadHosts()
            }
            .navigationTitle("Macs")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { AppearanceMenu() }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        isPresentingPair = true
                    } label: {
                        Label("Pair a Mac", systemImage: "plus")
                    }
                }
            }
            .confirmationDialog(
                "Remove \(pendingRemoval?.name ?? "this Mac")?",
                isPresented: Binding(
                    get: { pendingRemoval != nil },
                    set: { if !$0 { pendingRemoval = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Remove", role: .destructive) {
                    if let id = pendingRemoval?.id { model.remove(id: id) }
                    pendingRemoval = nil
                }
                Button("Cancel", role: .cancel) { pendingRemoval = nil }
            } message: {
                Text("Removing it here does not revoke it on the Mac. The Mac will still list this device until you remove it there too.")
            }
        }
        .id(navigationID)
        .sheet(isPresented: $isPresentingPair, onDismiss: { model.pairingFlow()?.cancel() }) {
            PairView(model: model)
        }
        .onOpenURL { url in
            guard RemotePairingPage.isUniversalPairingLink(url) else { return }
            if !isPresentingPair {
                pendingRemoval = nil
                navigationID = UUID()
            }
            model.pairingFlow()?.scanned(url)
            isPresentingPair = true
        }
    }
}

private struct MacRow: View {
    let host: PairedHost

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(host.name)
                .font(.headline)
            Text(host.relay.host ?? host.relay.absoluteString)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("Paired \(host.pairedAt.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
    }
}

/// Shares one session across the host tree and its terminal destinations.
/// Returning to the Macs list tears it down. Hands the session to
/// `TreeView` once it exists. Connecting/handshaking show a spinner rather
/// than an empty tree — `TreeView` itself only has something to group once
/// `session.tree` has arrived.
private struct MacSessionHost: View {
    @ObservedObject var model: AppModel
    let host: PairedHost

    var body: some View {
        Group {
            if let session = model.session {
                TreeView(session: session, host: host)
            } else {
                ProgressView()
                    .navigationTitle(host.name)
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
        .onAppear { model.startSession(for: host) }
    }
}

/// Light / Dark / Auto for the whole app (founder 2026-12-31: dark is hard to
/// read in sunlight). Auto follows the phone's own setting.
enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark
    static let key = "appearance"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: return "Auto"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }
    var symbol: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// The toolbar button that switches it.
struct AppearanceMenu: View {
    @AppStorage(AppAppearance.key) private var appearance = AppAppearance.system.rawValue

    var body: some View {
        let current = AppAppearance(rawValue: appearance) ?? .system
        Menu {
            Picker("Appearance", selection: $appearance) {
                ForEach(AppAppearance.allCases) { option in
                    Label(option.title, systemImage: option.symbol).tag(option.rawValue)
                }
            }
        } label: {
            Label("Appearance: \(current.title)", systemImage: current.symbol)
        }
    }
}
