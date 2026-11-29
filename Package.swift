// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "memterm",
    platforms: [
        .macOS(.v14),
        // The iPhone client (spec 2026-09-28) imports MemtermRemoteKit only;
        // nothing else in this package is built for iOS.
        .iOS(.v17)
    ],
    products: [
        // The iPhone/iPad client links this from ios/MemtermRemote.xcodeproj
        // (spec 2026-09-28 §3.7); a bare target is not visible outside the package.
        .library(name: "MemtermRemoteKit", targets: ["MemtermRemoteKit"]),
        // Same reason, same shape: the app shell target in
        // ios/MemtermRemote.xcodeproj (task 3) links this directly.
        .library(name: "MemtermRemoteApp", targets: ["MemtermRemoteApp"])
    ],
    dependencies: [
        // ril3y/SwiftTerm = upstream 1.20.0 + translucentCellBackgrounds
        // (explicit cell backgrounds follow window opacity, iTerm2-style —
        // founder ask 2026-09-09) + display pacing (branch perf/redraw-cap:
        // continuousOutputFrameInterval / pausesDisplayWhenOccluded, founder
        // CPU report 2026-11-29). Upstream has both ideas since (#759, its
        // frame loop), but adopting it means reworking memterm's output path
        // (dataReceived is gone upstream); that migration is a separate task.
        //
        // By REVISION, not by the `feature/translucent-cell-backgrounds`
        // branch it is the tip of. The iOS app is a second, separately
        // resolved consumer of this package whose own resolution file lives
        // inside a gitignored `.xcodeproj`, so while this moved with a branch,
        // two people building the same commit could ship different SwiftTerm
        // in a signed client — and SwiftPM refuses outright to resolve one
        // package by branch here and by revision there. Pinning both ends to
        // the same revision is what makes "the Mac app and the iOS app build
        // the same code" a fact rather than a hope. Bump this and
        // `ios/project.yml` together.
        .package(url: "https://github.com/ril3y/SwiftTerm.git",
                 revision: "b98d29401119090e7dd89c50ba11fae982933f77"),
        // Self-update (iTerm2-style): Sparkle 2 via its SwiftPM binary
        // distribution. Feed URL + EdDSA public key live in the app's
        // Info.plist (scripts/make-app.sh); release.yml signs each DMG.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.9.6")
    ],
    targets: [
        // libproc has no Swift module; tiny C wrappers for kernel-truth capture.
        .target(
            name: "CProcShim",
            path: "Sources/CProcShim"
        ),
        // Remote attach, shared with the iPhone client: protocol, crypto,
        // relay client. Foundation + CryptoKit only — no AppKit/UIKit,
        // Security, libproc, SQLite. Both apps and MemtermCore depend on it.
        .target(
            name: "MemtermRemoteKit",
            path: "Sources/MemtermRemoteKit"
        ),
        // Fakes shared by the kit's tests and the app's tests: a transport
        // the test drives by hand and a scheduler that only fires when told.
        // A separate target rather than a Testing/ folder in the kit, so no
        // test double ever links into a shipping app.
        .target(
            name: "MemtermRemoteKitTesting",
            dependencies: ["MemtermRemoteKit"],
            path: "Sources/MemtermRemoteKitTesting"
        ),
        // The iPhone/iPad client's brain (spec 2026-09-28 §3.2): models, the
        // per-Mac session state machine, storage contracts. Foundation +
        // CryptoKit only (the phone speaks first in the handshake, and
        // building its own Hello needs an ephemeral ECDH key — see
        // HostSession's header comment) — the SwiftUI screens, Keychain and
        // SwiftTerm live in ios/, so all of this is unit-tested headlessly
        // with `swift test` on a Mac.
        .target(
            name: "MemtermRemoteApp",
            dependencies: ["MemtermRemoteKit"],
            path: "Sources/MemtermRemoteApp"
        ),
        // Pure logic (config, state store, adapters, restore helpers) —
        // AppKit-free so it is testable headlessly.
        .target(
            name: "MemtermCore",
            dependencies: ["CProcShim", "MemtermRemoteKit"],
            path: "Sources/MemtermCore"
        ),
        // Extension architecture (option B, decision doc 496a85fe): the ONLY
        // module in-tree extension targets may depend on. Pure protocols and
        // value types — NO app-side dependencies (system AppKit only); the
        // app target implements Host. Future extension targets
        // (MemtermClaudeBrowser, MemtermTimeline) declare dependencies:
        // ["MemtermExtensionKit"] and NOTHING else — that dependency list IS
        // the import firewall (compiler-enforced; re-checked in CI by
        // scripts/check-extension-firewall.sh).
        .target(
            name: "MemtermExtensionKit",
            path: "Sources/MemtermExtensionKit"
        ),
        // First kit consumer (stage 3): the Claude Sessions browser. Its
        // dependency list — the kit and NOTHING else — IS the import
        // firewall; scripts/check-extension-firewall.sh asserts it stays so.
        .target(
            name: "MemtermClaudeBrowser",
            dependencies: ["MemtermExtensionKit"],
            path: "Sources/MemtermClaudeBrowser"
        ),
        // Second kit consumer (the archive train, FR-43/54): the session
        // timeline. Same firewall: the kit and NOTHING else.
        .target(
            name: "MemtermTimeline",
            dependencies: ["MemtermExtensionKit"],
            path: "Sources/MemtermTimeline"
        ),
        .executableTarget(
            name: "memterm",
            dependencies: [
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                .product(name: "Sparkle", package: "Sparkle"),
                "CProcShim",
                "MemtermCore",
                "MemtermRemoteKit",
                "MemtermExtensionKit",
                "MemtermClaudeBrowser",
                "MemtermTimeline"
            ],
            path: "Sources/memterm"
        ),
        .testTarget(
            name: "MemtermCoreTests",
            // SwiftTerm is here for the SCROLL UX stage's headless
            // Terminal-layer tests (SelectionScrollAnchoringTests): selection
            // coordinates must stay anchored to buffer content across
            // feed-driven scroll/trim, which is a SwiftTerm truth the AppKit
            // probe legs build on.
            dependencies: [
                "MemtermCore",
                "MemtermRemoteKit",
                .product(name: "SwiftTerm", package: "SwiftTerm")
            ],
            path: "Tests/MemtermCoreTests"
        ),
        // Kit tests: the moved Remote* suites plus the relay connection
        // against a fake transport. Headless, no app, no relay process.
        .testTarget(
            name: "MemtermRemoteKitTests",
            dependencies: ["MemtermRemoteKit", "MemtermRemoteKitTesting"],
            path: "Tests/MemtermRemoteKitTests"
        ),
        .testTarget(
            name: "MemtermRemoteAppTests",
            dependencies: ["MemtermRemoteApp", "MemtermRemoteKitTesting"],
            path: "Tests/MemtermRemoteAppTests"
        ),
        // Kit contract tests: the Host surface against a mock implementation
        // (pins the API shape and the archive-stub contract).
        .testTarget(
            name: "MemtermExtensionKitTests",
            dependencies: ["MemtermExtensionKit"],
            path: "Tests/MemtermExtensionKitTests"
        ),
        // Claude-browser extension tests: pure model logic (grouping,
        // filtering, badge planning) + the extension's host-call traffic
        // against a recording mock — headless, no app involved.
        .testTarget(
            name: "MemtermClaudeBrowserTests",
            dependencies: ["MemtermClaudeBrowser", "MemtermExtensionKit"],
            path: "Tests/MemtermClaudeBrowserTests"
        ),
        // Timeline extension tests: pure model logic (day grouping, reboot
        // breaks, parked cards, search-mode rows) + host-call traffic
        // against a recording mock — headless, no app involved.
        .testTarget(
            name: "MemtermTimelineTests",
            dependencies: ["MemtermTimeline", "MemtermExtensionKit"],
            path: "Tests/MemtermTimelineTests"
        )
    ]
)
