import AppKit
import Sparkle

// Self-update, iTerm2-style (founder ask 2026-09-09): Sparkle 2 checks the
// GitHub Releases appcast (SUFeedURL in Info.plist — scripts/make-app.sh),
// verifies each DMG's EdDSA signature against SUPublicEDKey, and swaps the
// bundle in place. Only a PACKAGED app can update: a bare `swift build`
// binary has no Info.plist feed, and automated runs (probe / smoke / bench)
// must never touch the network — both stay updater-less.
final class UpdaterHost {
    let controller: SPUStandardUpdaterController
    private let delegate: UpdaterDelegate

    static var isSupported: Bool {
        guard !ProbeSupport.isUIProbe, !ProbeSupport.isSmoke else { return false }
        return Bundle.main.infoDictionary?["SUFeedURL"] != nil
    }

    init(app: MemtermAppDelegate) {
        delegate = UpdaterDelegate(app: app)
        controller = SPUStandardUpdaterController(startingUpdater: true,
                                                  updaterDelegate: delegate,
                                                  userDriverDelegate: nil)
    }
}

/// Founder ask 2026-12-08: an update first takes a snapshot of everything
/// (the journal flushed, then a copy of the database), and the first launch
/// of the new version offers to restore all active sessions.
final class UpdaterDelegate: NSObject, SPUUpdaterDelegate {
    weak var app: MemtermAppDelegate?
    init(app: MemtermAppDelegate) { self.app = app }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        MainActor.assumeIsolated { app?.snapshotBeforeUpdate(to: item.displayVersionString) }
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        MainActor.assumeIsolated { app?.snapshotBeforeUpdate(to: item.displayVersionString, waitSeconds: 3) }
    }
}
