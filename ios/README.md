# MemtermRemote (iOS/iPadOS)

The iPhone/iPad client for memterm's remote attach: pair with a Mac by
scanning the QR code it shows, then mirror and type into its terminal
sessions over the relay.

The Xcode project is **generated**, not committed. `ios/project.yml` is the
single source of truth for targets, settings, and dependencies — never hand
edit `MemtermRemote.xcodeproj`, and never commit it (it's gitignored).

## Building

```sh
brew install xcodegen          # once
xcodegen generate --spec ios/project.yml --project ios
open ios/MemtermRemote.xcodeproj

# or from the command line, from ios/ — `-scheme` is NOT optional: without it
# xcodebuild builds the target without building the SwiftPM packages it links,
# and the first build on a fresh machine fails on `unable to resolve module
# dependency: 'MemtermRemoteApp'`.
xcodebuild -scheme MemtermRemote -skipPackagePluginValidation \
    -destination 'generic/platform=iOS' build
```

Re-run `xcodegen generate` any time `project.yml` changes, or whenever Xcode
complains the project looks stale. If you want to change a build setting, a
dependency, or a target, edit `ios/project.yml` and regenerate — don't do it
in Xcode's project editor, since that only edits the generated (and
gitignored) `.xcodeproj`.

## Structure

- `MemtermRemote/` — the app target's sources (SwiftUI screens, storage).
- Links `MemtermRemoteKit` and `MemtermRemoteApp` from the root SwiftPM
  package (`../Package.swift`) — the handshake, crypto, protocol, session
  state machine, and storage contracts are all shared with (and unit-tested
  by) the Mac app's `swift test` suite, headlessly, with no iOS target
  involved.
- Uses SwiftTerm to interpret output at the Mac's grid size. A native iOS
  text view wraps the resulting lines and retained history to the phone's
  width. Swiping scrolls the phone. Open the keyboard to send input.
- The host supplies workspace, tab and group colors. Updating the Mac enables
  group metadata and history from before attachment on the phone.

## Opening a pairing QR from iPhone Camera

The default Mac QR uses `https://ril3y.github.io/memterm/#pair=…`. The iOS
target declares `applinks:ril3y.github.io`. Its incoming-link handler opens
the same confirmation screen as the in-app scanner. The pairing payload
stays in the URL fragment. The web client remains available on devices that
open the link in a browser.

Publish the file at `associated-domains/.well-known/apple-app-site-association`
from the **account site's root**, so it is available at
`https://ril3y.github.io/.well-known/apple-app-site-association` with HTTP
200 over HTTPS and no redirect. A copy beneath the memterm project site's
`/memterm/` directory is insufficient. With a branch-based GitHub Pages
site include an empty `.nojekyll` at the publish root to retain
`.well-known`. The association is limited to pairing fragments on
`/memterm/`.

Verify the served file and Apple's cached copy at
`https://app-site-association.cdn-apple.com/a/v1/ril3y.github.io`. Install
a development build whose signed entitlements include the associated domain,
then scan a fresh code in Camera and tap its banner. The app should show the
Mac identity for confirmation. A self-hosted pairing page can still be scanned
inside memterm.
