import AppKit
import CryptoKit
import Foundation
import MemtermCore
import MemtermRemoteKit

// Remote attach (decision doc 2026-09-19): the host that lives inside the
// running app. It keeps ONE outbound WebSocket to the relay, pairs devices,
// runs an end-to-end-encrypted session per paired device, and hands the
// decrypted messages to the dispatcher (RemoteHost+Dispatch.swift), which
// drives real panes.
//
// Why outbound-only: the mini never opens a port, so remote attach works from
// behind NAT with nothing configured. The relay is blind — it routes
// envelopes by `to`/`from` and never holds a key — so "no cloud that can read
// your terminal" survives the feature.
//
// THREADING: every relay message is handled on the MAIN thread. The socket
// itself now lives in MemtermRemoteKit's `RelayConnection`, which already
// guarantees every one of its callbacks (`onState`, `onControl`,
// `onEnvelope`, and every `send` completion) lands on main, because dispatch
// touches panes and AppKit, and SwiftTerm asserts the main thread. Sends are
// made from main because `RelayConnection` REQUIRES it — `start`, `stop`,
// and both `send`s read and write its `transport` var without locking, so
// an off-main call is a real data race, not merely an unnecessary one. (The
// old comment here was true of `URLSessionWebSocketTask`, which genuinely is
// thread-safe; it stopped being true the day the socket moved into this
// class, and the debug-only `dispatchPrecondition` calls in `RelayConnection`
// now catch a violation instead of just documenting one.)

/// What a device needs to reach this host, encoded into the pairing QR.
/// The field names are a cross-language contract: the TypeScript web client
/// parses this exact JSON out of the URL fragment.
struct PairingPayload: Codable, Equatable {
    /// The relay's `wss://…` base URL (no path).
    var relay: String
    var hostId: String
    /// DER SubjectPublicKeyInfo, base64 — what the device pins as "the host".
    var hostPublicKey: String
    /// The ROUTING half of the pairing token: 16 random bytes, base64url
    /// (22 chars). Single-use, and the relay forgets it after 120 seconds.
    /// This is the only half the relay is ever told.
    var token: String
    /// The SECRET half, 16 random bytes, base64url. It never leaves this QR
    /// code: the device HMACs its own public key under it and sends only
    /// the MAC, which is what proves to this host that the key it is being
    /// asked to trust belongs to whoever actually scanned the code
    /// (security review C2).
    var secret: String
    /// Epoch MILLISECONDS, so the browser can compare it to `Date.now()`
    /// without a format negotiation.
    var expiresAt: Int
}

final class RemoteHost {

    /// Settings ▸ Remote's status line, and the probe's connection assertion.
    /// `off` means disabled or suppressed in an automated run — nothing is
    /// dialing. `offline` means enabled but not currently connected (the
    /// relay is down, or the Mac has no network); a retry is scheduled.
    private(set) var probeState = "off"
    /// The last thing that went wrong, for the status line and the probe.
    /// Cleared on a successful auth.
    private(set) var probeLastError: String?
    var probeSessionCount: Int { sessions.count }

    /// Settings shows "Allow ‹name›?" and calls back with the answer. The
    /// SPKI is passed through so the UI never has to trust a name or an id —
    /// the key is the identity, everything else is a label.
    var onPairRequest: ((_ name: String, _ deviceId: String, _ publicKeySPKI: Data,
                         _ accept: @escaping (Bool) -> Void) -> Void)?
    /// Fired after the device list or the connection state changes, so an
    /// open Settings window can refresh itself.
    var onStateChange: (() -> Void)?

    unowned let app: MemtermAppDelegate
    let store: RemoteDeviceStore

    // MARK: - Session state

    /// One live, key-agreed conversation with one device. A class so dispatch
    /// can mutate `attachedPaneId` in place.
    final class Session {
        let deviceId: String
        let keys: RemoteSessionKeys
        /// Any change of attachment (attach, detach, the pane closing, even
        /// re-attaching the same pane) drops a partly received image, so an
        /// image only ever lands in the attachment it was sent to.
        var attachedPaneId: String? {
            didSet { image = RemoteImageAssembler() }
        }
        /// An image this device is pasting, arriving in chunks.
        var image = RemoteImageAssembler()

        init(deviceId: String, keys: RemoteSessionKeys) {
            self.deviceId = deviceId
            self.keys = keys
        }
    }

    /// deviceId → session. One session per device: a fresh Hello from a
    /// device REPLACES its old session (a phone that dropped and came back
    /// must not be locked out by the corpse of its previous connection).
    private(set) var sessions: [String: Session] = [:]
    /// paneId → the fan-out stream, shared by every device watching that
    /// pane. Dropped when its last viewer leaves, which removes the pane tap.
    var streams: [String: RemotePaneStream] = [:]
    /// Unlock attempts are throttled per device so a stolen phone cannot
    /// brute-force a workspace passphrase (no workspace is lockable yet).
    var unlockLimiter = UnlockRateLimiter()

    // MARK: - Connection state

    private var identityCache: RemoteIdentity?
    private var connection: RelayConnection?
    private var enabled = false
    private var relayBase: URL?
    /// A token minted while the socket was down, or before the relay had
    /// authed us, with the deadline the USER was shown counting down. It is
    /// sent when we next reach `connected`, and dropped once that deadline has
    /// passed — the relay's own 120 s starts when it RECEIVES the token, so
    /// without this a code the user watched expire would go live again, for a
    /// fresh two minutes, the moment the relay came back.
    private var pendingPair: (token: String, expiresAt: Date)?
    /// The deadline of the currently-shown QR sheet, if any (final-review
    /// Important 3). Set whenever a payload is published (`publishPairing`,
    /// and therefore `startPairing`) and cleared early by `endPairing()` —
    /// the sheet's dismissal, of any kind — so a `pair-request` arriving
    /// after the user has stopped looking at the code is auto-denied
    /// instead of still reaching the "Allow ?" prompt. Reading it against
    /// `now` (rather than scheduling a Timer) means the 120 s expiry closes
    /// the window on its own with no extra timer to keep in sync with the
    /// relay's.
    private var pairingWindowDeadline: Date?
    /// The secret half of the currently-shown QR code's token (security
    /// review C2). Set alongside `pairingWindowDeadline` and cleared with
    /// it, so a `pair-request` can only ever be checked against the code
    /// the user is looking at right now. Never sent anywhere, never logged.
    private var pairingSecret: Data?
    /// The last `web_url` complaint printed, so a live config apply does
    /// not repeat it on every keystroke in Settings.
    private var lastWebURLWarning: String?

    init(app: MemtermAppDelegate, store: RemoteDeviceStore = RemoteDeviceStore()) {
        self.app = app
        self.store = store
    }

    /// The long-lived signing key, resolved once per launch. Deliberately not
    /// touched in `init`: creating the host must not reach into the Keychain,
    /// so an install with remote off never prompts and never stores a key.
    var identity: RemoteIdentity {
        if let identityCache { return identityCache }
        let fresh = store.loadOrCreateIdentity()
        identityCache = fresh
        return fresh
    }

    var hostId: String { identity.id }

    // MARK: - Config

    /// Connect or disconnect to match Settings ▸ Remote.
    ///
    /// Automated runs (UI probe, smoke) never dial a real relay: a probe that
    /// opened a socket to the founder's Fly app would make the test suite
    /// depend on the internet and announce the machine to a public service.
    /// The exception is a loopback relay, which is exactly what Task 12's
    /// end-to-end leg starts on 127.0.0.1 — so the probe drives the real
    /// code path without leaving the machine.
    func applyConfig(_ config: Config) {
        // Security re-review N1: a `web_url` the parser refused is not a
        // typo the user should have to discover by watching a phone open
        // the wrong page. Logged once per distinct reason, since this runs
        // on every live config apply.
        if let warning = config.remoteWebURLWarning, warning != lastWebURLWarning {
            lastWebURLWarning = warning
            log(warning)
        }
        let url = URL(string: config.remoteRelayURL)
        let relayHost = url?.host ?? ""
        let loopback = relayHost == "127.0.0.1" || relayHost == "localhost"
        let automated = ProbeSupport.isUIProbe || ProbeSupport.isSmoke
        guard config.remoteEnabled, !automated || loopback else {
            disconnect(state: "off")
            return
        }
        guard let url, !relayHost.isEmpty else {
            // The switch is on but the address is not usable. Say so, rather
            // than showing a silent "Off" that looks like the switch failed.
            disconnect(state: "off")
            setState("off", error: "relay URL is not usable")
            return
        }
        // Nothing changed: same on/off switch, same relay URL — deliberately
        // not forcing a reconnect here even mid-offline-gap, since the
        // backoff recovers within 30 s regardless — AND a connection that
        // still has some chance of using that URL. That second half matters
        // because `connection != nil` no longer implies "we have a socket":
        // the kit's unusable-URL branch sets `.off` permanently without
        // clearing `connection`, so without it, one unusable URL would make
        // every later apply return here and leave remote stuck off until the
        // user toggles it manually.
        if enabled, relayBase == url, let connection, connection.state != .off { return }
        disconnect(state: "off")
        enabled = true
        relayBase = url
        connection = makeConnection(base: url)
        connection?.start()
    }

    /// Builds the shared relay client for this host: the socket, challenge,
    /// auth (with the device allow-list attached), envelope framing, ping,
    /// and reconnect are all `RelayConnection`'s; only the mapping from its
    /// states to `probeState` and its control/envelope callbacks are ours.
    private func makeConnection(base: URL) -> RelayConnection {
        var events = RelayConnection.Events()
        events.onState = { [weak self] state in
            guard let self else { return }
            switch state {
            case .off: self.setState("off", error: nil)
            case .connecting: self.setState("connecting", error: self.probeLastError)
            case .connected: self.setState("connected", error: nil)
            case .offline(let message):
                // Every session's keys are bound to this connection's
                // handshake, so a dropped socket ends them all; the device
                // re-Hellos on reconnect.
                self.tearDownAllSessions()
                self.setState("offline", error: message)
            }
        }
        events.onControl = { [weak self] object in self?.handleControl(object) }
        events.onEnvelope = { [weak self] envelope in self?.handleEnvelope(envelope) }
        // The kit sends its own `auth` frame directly (challenge response);
        // this is the only way that send's failure can reach the host's log,
        // matching the wording `sendControl` already uses for every frame
        // the host sends itself.
        events.onSendFailure = { [weak self] error in
            self?.log("send failed: \(error.localizedDescription)")
        }
        return RelayConnection(base: base, role: .host, signer: identity,
                               extraAuthFields: { [weak self] in ["allowed": self?.store.allowedIds ?? []] },
                               events: events)
    }

    // MARK: - Pairing

    /// Mints a single-use pairing payload WITHOUT registering it. Nothing has
    /// been promised to anyone until `publishPairing` is called, so a caller
    /// that fails to produce a QR (no Core Image filter, an unusable relay
    /// URL) leaves no live token behind at the relay.
    func makePairingPayload(now: Date = Date()) -> PairingPayload {
        // A pairing token is the only thing standing between a stranger and a
        // pair REQUEST reaching the user, so it comes from the system CSPRNG
        // rather than a UUID.
        var bytes = Data(count: RemotePairing.tokenBytes)
        bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            _ = SecRandomCopyBytes(kSecRandomDefault, buffer.count, base)
        }
        // Split, so the relay routes on one half and can never compute the
        // proof that the other half authenticates (security review C2).
        // `split` only returns nil for a wrong byte count, which a fixed
        // `Data(count:)` cannot produce; the empty fallback fails closed
        // (no secret means no proof can ever verify) rather than pairing
        // on predictable material.
        let split = RemotePairing.split(bytes)
        let expiry = now.addingTimeInterval(120)
        return PairingPayload(
            relay: relayBase?.absoluteString ?? app.config.remoteRelayURL,
            hostId: hostId,
            hostPublicKey: identity.publicKeySPKI.base64EncodedString(),
            token: split?.routingToken ?? "",
            secret: RemotePairing.base64url(split?.secret ?? Data()),
            expiresAt: Int(expiry.timeIntervalSince1970 * 1000))
    }

    /// Registers a minted payload's token with the relay — now if we are
    /// connected, otherwise on the next auth, and never after the deadline
    /// the user was shown. Also opens the pairing window (final-review
    /// Important 3): a `pair-request` is only ever entertained between here
    /// and `endPairing()`/the same deadline.
    func publishPairing(_ payload: PairingPayload) {
        let expiresAt = Date(timeIntervalSince1970: Double(payload.expiresAt) / 1000)
        pendingPair = (token: payload.token, expiresAt: expiresAt)
        pairingSecret = RemotePairing.data(fromBase64url: payload.secret)
        pairingWindowDeadline = expiresAt
        sendPairTokenIfPossible()
    }

    /// Mint and register in one step. The probe hook (ruling 9) and the
    /// simplest thing a caller that does not render a QR can do.
    @discardableResult
    func startPairing(now: Date = Date()) -> PairingPayload {
        let payload = makePairingPayload(now: now)
        publishPairing(payload)
        return payload
    }

    /// Closes the pairing window right now, regardless of the deadline —
    /// the QR sheet's completion handler calls this on every dismissal
    /// (Done, Cancel, or the window simply closing), so a token that is
    /// still technically live at the relay for up to 120 s stops being able
    /// to reach the "Allow ?" prompt the moment nobody is looking at the
    /// code anymore. Also drops a not-yet-published token outright, so it
    /// can never go live later. Idempotent; safe to call with no pairing in
    /// progress.
    func endPairing() {
        pairingWindowDeadline = nil
        pairingSecret = nil
        pendingPair = nil
    }

    /// Whether a `pair-request` may currently reach the user. `now` is
    /// injectable for tests; production callers use the default.
    func isPairingWindowOpen(now: Date = Date()) -> Bool {
        guard let pairingWindowDeadline else { return false }
        return now < pairingWindowDeadline
    }

    /// The URL the QR encodes: the browser page, with the payload in the
    /// FRAGMENT so it is never sent to whichever HTTP server is serving
    /// that page — the browser keeps it client-side, which is the point of
    /// a blind relay.
    ///
    /// `webBase` is `[remote] web_url`, whose default is this repository's
    /// GitHub Pages site. Blank means "the relay serves the page", which is
    /// now the self-hosted case rather than the default: whoever serves the
    /// page chooses the JavaScript that encrypts for a browser device, so
    /// keeping the page off the relay is what stops the relay from being
    /// able to type into the Mac (security review C1). The payload itself
    /// is identical either way.
    ///
    /// The building is in `RemotePairingPage` (MemtermCore) so it is under
    /// unit test; this is the app-side seam that encodes the payload.
    static func pairingURL(for payload: PairingPayload, webBase: String = "") -> URL? {
        // sortedKeys: Darwin's JSONEncoder does not promise the same key
        // order across two encodes of one value (the probe caught two
        // fragments of the same payload differing, 2026-09-21). A QR minted
        // twice must be byte-identical.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let json = try? encoder.encode(payload) else { return nil }
        return RemotePairingPage.url(relay: payload.relay,
                                     webBase: webBase,
                                     fragment: "pair=" + base64url(json))
    }

    /// Drops a device: it leaves the store, the relay's allow-list is
    /// replaced (so its very next envelope is refused), and any live session
    /// and pane viewers it owns are torn down immediately.
    func revoke(deviceId: String) {
        store.remove(id: deviceId)
        endSession(deviceId: deviceId)
        sendAllowed()
        onStateChange?()
    }

    // MARK: - Connection

    private func disconnect(state: String) {
        enabled = false
        // Sessions come down BEFORE the connection stops: `connection?.stop()`
        // synchronously drives `onState(.off)` -> `setState("off", nil)` ->
        // `onStateChange?()`, so an observer notified of that must never see
        // `probeState == "off"` while `sessions` is still populated.
        //
        // The trailing `setState` below still fires `onStateChange` a second
        // time — only the log line dedups — which is harmless because the one
        // consumer, RemoteSettingsSection.loadValues(), is an idempotent read.
        tearDownAllSessions()
        connection?.stop()
        connection = nil
        relayBase = nil
        setState(state, error: nil)
    }

    private func setState(_ state: String, error: String?) {
        if state != probeState || error != probeLastError {
            // One line per transition (2026-09-21 field debugging: a host
            // that silently dropped off the relay looked like a bad token).
            log("relay \(state)\(error.map { " — \($0)" } ?? "")")
        }
        probeState = state
        probeLastError = error
        onStateChange?()
    }

    // MARK: - Relay protocol

    /// The relay's own control messages (everything that is not an envelope).
    /// `challenge` reaches here too — `RelayConnection` answers it itself,
    /// but still reports it, purely so the log line below fires; there is no
    /// `case` for it since nothing further needs doing. All of it is
    /// untrusted input: a field that is missing or the wrong type just ends
    /// the handler, never a force-unwrap.
    private func handleControl(_ object: [String: Any]) {
        guard let type = object["type"] as? String else { return }
        // Control traffic only (types, never payloads): envelopes are sealed
        // and frequent, everything else is rare and worth a line.
        log("relay → \(type)")
        switch type {
        case "authed":
            // The connection has already reset its own backoff and moved
            // `state` to `.connected` — reflected in `probeState` by
            // `makeConnection`'s `onState` before this callback runs — so
            // `sendPairTokenIfPossible`'s `probeState == "connected"` guard
            // below already passes.
            sendAllowed()
            sendPairTokenIfPossible()
        case "pair-request":
            handlePairRequest(object)
        case "refused":
            // `not-allowed` after a revoke is the expected outcome, not a
            // failure worth alarming the user about; surface it as the last
            // error and let the status line stay "connected".
            probeLastError = "relay refused: \((object["reason"] as? String) ?? "unknown")"
            onStateChange?()
        default:
            break
        }
    }

    /// Replaces the relay's allow-list with the store's. The host's device
    /// list is the truth; the relay only caches it for the current
    /// connection, which is why this is re-sent on every auth and after every
    /// pair or revoke.
    private func sendAllowed() {
        sendControl(["type": "allowed", "devices": store.allowedIds])
    }

    /// `connection?.send(control:)`, plus the "send failed" log line the
    /// socket-owning code used to produce on a transport-reported error
    /// (`sendJSON`, before this host rode a shared `RelayConnection`).
    private func sendControl(_ object: [String: Any]) {
        connection?.send(control: object) { [weak self] error in
            self?.log("send failed: \(error.localizedDescription)")
        }
    }

    private func sendPairTokenIfPossible(now: Date = Date()) {
        guard let pending = pendingPair else { return }
        guard pending.expiresAt > now else {
            // The code the user watched expire must not come back to life on
            // the next reconnect: the relay's own window would start fresh.
            pendingPair = nil
            return
        }
        guard probeState == "connected" else { return }
        sendControl(["type": "pair-token", "token": pending.token])
        log("published a pairing token to the relay")
        // Single use at the relay; a second QR mints a second token.
        pendingPair = nil
    }

    private func handlePairRequest(_ object: [String: Any]) {
        guard let publicKeyB64 = object["publicKey"] as? String,
              let spki = Data(base64Encoded: publicKeyB64),
              RemoteDeviceStore.isValidSPKI(spki)
        else { return }
        // The relay tells us a deviceId, but we never store it: the id is
        // whatever the KEY hashes to. If those disagree, the relay is lying
        // or broken, and trusting its id would pin the wrong identity.
        let deviceId = RemoteIdentity.peerId(forSPKI: spki)
        // Security review L1: the name is chosen by whoever is asking to be
        // trusted and lands inside the "Allow ‹name›?" alert, so it is
        // stripped of anything that could forge extra lines of dialog.
        let safeName = RemotePairing.sanitizedDeviceName((object["name"] as? String) ?? "Device")

        let accept: (Bool) -> Void = { [weak self] allowed in
            Self.onMain {
                guard let self else { return }
                if allowed {
                    self.store.add(PairedDevice(id: deviceId, name: safeName,
                                                publicKeySPKI: spki, pairedAt: Date(),
                                                lastSeen: nil))
                    self.sendAllowed()
                    self.onStateChange?()
                }
                self.sendControl(["type": "pair-answer", "deviceId": deviceId, "accept": allowed])
            }
        }
        guard isPairingWindowOpen() else {
            // Final-review Important 3: the QR sheet is closed (or its 120 s
            // deadline has passed) — a request against a token from an
            // earlier, dismissed pairing must not still be able to reach the
            // user.
            accept(false)
            return
        }
        // Security review C2, and the reason this check sits BEFORE any
        // prompt: the relay chose `publicKey`, and nothing used to tie it
        // to whoever consumed the token. A hostile relay could forward a
        // genuine request with its own key substituted, or invent a request
        // outright while the QR sheet was open — either way the user saw
        // exactly the prompt they were expecting and one click handed over
        // a shell.
        //
        // The MAC is recomputed over the SPKI we were actually sent, under
        // the secret half of the code currently on screen, and compared in
        // constant time. A relay holds only the routing half, so it can
        // neither compute a MAC for a key of its own nor mint a request.
        // A failure is denied without a prompt: there is no version of
        // this the user could usefully adjudicate.
        guard let secret = pairingSecret,
              let proofB64 = object["proof"] as? String,
              let proof = Data(base64Encoded: proofB64),
              RemotePairing.isValidProof(proof, secret: secret, deviceSPKI: spki)
        else {
            // The device id only — never the proof, the secret, or the key.
            log("pair proof invalid for \(deviceId)")
            accept(false)
            return
        }
        guard let onPairRequest else {
            // Nobody is watching (Settings is closed): deny rather than let a
            // pairing complete without the user ever seeing the prompt.
            accept(false)
            return
        }
        onPairRequest(safeName, deviceId, spki, accept)
    }

    // MARK: - Envelopes

    private func handleEnvelope(_ envelope: RemoteEnvelope) {
        // `from` is relay-attested (the relay closes any socket whose `from`
        // is not its authenticated id) and is used ONLY as a lookup key. The
        // identity we bind the session to is always re-derived from the SPKI
        // we stored at pairing time — see `startSession`.
        guard let device = store.device(id: envelope.from) else { return }
        store.touch(id: device.id)

        if let hello = HelloWire.decode(envelope.payload) {
            startSession(with: device, hello: hello)
            return
        }
        guard let session = sessions[device.id] else { return }
        do {
            let plaintext = try session.keys.open(envelope.payload)
            guard let message = RemoteMessage.decode(plaintext) else {
                throw RemoteCryptoError.malformed
            }
            dispatch(message, session: session)
        } catch {
            // A record that will not open is a replay, a forgery, or a
            // desynced counter. None of them are recoverable and none of them
            // may be acted on: the session dies and the device re-handshakes.
            log("session with \(device.id) torn down: \(error)")
            endSession(deviceId: device.id)
        }
    }

    /// The client speaks first. Its Hello rides in the clear inside the
    /// envelope (there is no key yet), authenticated by a signature over a
    /// domain-separated payload that we check against the SPKI stored when
    /// the user accepted this device.
    private func startSession(with device: PairedDevice, hello: RemoteHandshake.Hello) {
        guard RemoteHandshake.verifyHello(hello, peerSPKI: device.publicKeySPKI) else {
            log("rejected Hello from \(device.id): bad signature")
            return
        }
        // Replace any previous session for this device before deriving new
        // keys, so its pane viewers do not leak.
        endSession(deviceId: device.id)

        guard let (mine, ephemeral) = try? RemoteHandshake.makeHello(signer: identity) else {
            log("could not build a Hello for \(device.id): signing failed")
            return
        }
        // Both ids come from verified keys, never from a wire field: that
        // binding is what stops an unknown-key-share attack.
        let deviceId = RemoteIdentity.peerId(forSPKI: device.publicKeySPKI)
        guard let keys = try? RemoteHandshake.deriveKeys(
            myEphemeral: ephemeral,
            peerEphemeralRaw: hello.ephemeralRaw,
            hostId: identity.id,
            deviceId: deviceId,
            iAmHost: true)
        else {
            log("rejected Hello from \(deviceId): unusable ephemeral key")
            return
        }
        sendEnvelope(to: deviceId, payload: HelloWire.encode(mine))
        sessions[deviceId] = Session(deviceId: deviceId, keys: keys)
        onStateChange?()
    }

    /// Ends one device's session: its pane viewers go first, so a torn-down
    /// session never leaves a tap fanning bytes at a dead socket.
    func endSession(deviceId: String) {
        guard let session = sessions.removeValue(forKey: deviceId) else { return }
        if let paneId = session.attachedPaneId { removeViewer(deviceId, from: paneId) }
        onStateChange?()
    }

    private func tearDownAllSessions() {
        // Snapshot the ids: endSession mutates `sessions`.
        for deviceId in Array(sessions.keys) { endSession(deviceId: deviceId) }
    }

    // MARK: - Sending

    /// One sealed inner message to one device. Sealing bumps that direction's
    /// counter, so this is the only path host→device messages take.
    ///
    /// `completion`, when given, fires once the underlying socket send
    /// completes (success or failure alike — a viewer's backpressure pump
    /// needs to keep draining either way) — always hopped to main, since
    /// `URLSessionWebSocketTask`'s own completion lands on its delegate
    /// queue and this touches state (RemotePaneStream's per-viewer in-flight
    /// counters) that is main-thread only. Never called synchronously: a
    /// dropped `session` or seal failure still schedules it, so a caller
    /// counting in-flight bytes never waits forever on a message that was
    /// never actually sent.
    func send(_ message: RemoteMessage, to deviceId: String, completion: (() -> Void)? = nil) {
        guard let session = sessions[deviceId] else {
            log("send \(message.tag) to \(deviceId): no session")
            if let completion { DispatchQueue.main.async(execute: completion) }
            return
        }
        let record: Data
        do {
            record = try session.keys.seal(message.encode())
        } catch {
            log("send \(message.tag) to \(deviceId): seal failed: \(error)")
            if let completion { DispatchQueue.main.async(execute: completion) }
            return
        }
        sendEnvelope(to: deviceId, payload: record, completion: completion)
    }

    /// Pushes `tree-changed` to every attached device. Called from
    /// `refreshWorkspaceChips()`, which already runs on every topology change
    /// the UI cares about — so a phone's tree follows the Mac's for free.
    /// A tab's title changed (an OSC title, a cwd, a rename). The phone's
    /// tree carries titles, so it hears about it, at most once per
    /// `titleCoalesce` (agents animate spinners in their titles). Plain
    /// output with an unchanged title sends nothing (founder report
    /// 2026-12-16: output used to repaint every chip and broadcast).
    func tabTitleChanged() {
        guard !sessions.isEmpty, titleWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.titleWork = nil
            self?.broadcastTreeChanged()
        }
        titleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.titleCoalesce, execute: work)
    }
    static let titleCoalesce: TimeInterval = 1
    private var titleWork: DispatchWorkItem?

    func broadcastTreeChanged() {
        guard !sessions.isEmpty else { return }
        pruneClosedPanes()
        for deviceId in Array(sessions.keys) { send(.treeChanged, to: deviceId) }
    }

    private func sendEnvelope(to deviceId: String, payload: Data, completion: (() -> Void)? = nil) {
        guard let connection else {
            if let completion { DispatchQueue.main.async(execute: completion) }
            return
        }
        let envelope = RemoteEnvelope(to: deviceId, from: identity.id, payload: payload)
        connection.send(envelope: envelope, completion: completion)
    }

    // MARK: - Helpers

    /// One encoder for the QR payload's own base64url (the pairing URL's
    /// fragment) and for the token halves, so they cannot drift apart.
    static func base64url(_ data: Data) -> String {
        RemotePairing.base64url(data)
    }

    /// Hops to main unless already there. Re-entering `DispatchQueue.main.async`
    /// from the main thread would defer dispatch by a turn, which would let a
    /// later message overtake an earlier one.
    static func onMain(_ body: @escaping () -> Void) {
        if Thread.isMainThread { body() } else { DispatchQueue.main.async(execute: body) }
    }

    func log(_ message: String) {
        // Automated runs assert on exact probe output; remote chatter would
        // be noise there.
        guard !ProbeSupport.quiet else { return }
        print("memterm remote: \(message)")
    }
}
