import CryptoKit
import Foundation
import MemtermCore
import MemtermRemoteKit

// Task 12's headless DEVICE-side client: the relay/handshake/RemoteMessage
// protocol driven from a plain Swift object instead of a browser, so the
// remote-end-to-end probe leg exercises the REAL relay and the REAL
// RemoteHost — nothing here is mocked. This is the Swift twin of
// relay/web/src/relay.ts + app.ts (the reference device implementation);
// keep the two in lockstep if the wire protocol ever changes.
//
// THREADING: every inbound relay message is handled on the MAIN thread (the
// same rule RemoteHost.swift documents), because the probe's ProbeStep
// conditions poll this object's properties from main — without the hop,
// URLSession's delegate-queue callback and the poll would race on plain
// Swift vars.
final class RemoteProbeClient {
    let identity = RemoteIdentity.generate()
    var deviceId: String { identity.id }

    private var connection: RelayConnection?
    private var sessionKeys: RemoteSessionKeys?
    private var myEphemeral: P256.KeyAgreement.PrivateKey?
    private var hostId = ""
    private var hostPublicKeySPKI = Data()
    private var pendingPairToken: String?
    private var pendingPairName = "probe-client"
    /// The proof this client will send with its `pair` — normally computed
    /// from the payload's secret half, but overridable so the leg can send
    /// a deliberately wrong one and assert the host refuses to prompt.
    private var pendingPairProof: String?

    // Polled by the leg's ProbeStep conditions; written only on main.
    private(set) var authed = false
    /// `nil` while the pairing answer is still in flight, `false` on
    /// `pair-denied` — checked by the probe leg for a clear failure message
    /// instead of a generic handshake timeout.
    private(set) var paired: Bool?
    private(set) var handshakeComplete = false
    private(set) var lastTree: RemoteTree?
    private(set) var lastScreen: (cols: Int, rows: Int, bytes: Data)?
    private(set) var receivedOutput = Data()
    private(set) var lastResized: (cols: Int, rows: Int)?
    private(set) var lastRefusedReason: String?
    /// The last `scrollMode` the Mac sent (only after an appScroll attach).
    private(set) var lastScrollMode: Bool?
    /// Bumped on every `treeChanged` envelope; the remote-close-prunes probe
    /// step snapshots this before closing a pane and polls for it to move.
    private(set) var treeChangedCount = 0
    /// Bumped on every `screen` envelope (a fresh attach's initial frame) —
    /// a monotonic signal the remote-close-prunes leg can wait on instead of
    /// comparing screen dimensions, which a second pane could coincidentally
    /// share with the first.
    private(set) var screenCount = 0

    /// Clears a previously-observed refusal so a later step's `!= nil`
    /// condition can't be satisfied by a stale reason left over from an
    /// earlier one (e.g. remote-close-prunes's "unknown-pane" must not make
    /// remote-revoke's "not-allowed" wait a no-op).
    func resetLastRefusedReason() { lastRefusedReason = nil }

    // MARK: - Connection

    /// Opens (or re-opens, after a relay restart) the `/client` connection
    /// and runs its challenge/auth handshake. Pairing is NOT re-sent here: a
    /// reconnect only needs a fresh auth, since the host's own device store
    /// — not the relay's in-memory registry — is what remembers pairing.
    /// Replaces (and stops) any previous connection rather than leaving it
    /// running: `RelayConnection`, unlike the raw socket this used to hold,
    /// retries on its own, so an old one left alive after a relay restart
    /// would race this fresh one for the same identity.
    func connect(relay: URL) {
        authed = false
        connection?.stop()
        var events = RelayConnection.Events()
        events.onState = { [weak self] state in
            // The only transition this client ever acted on itself: a
            // dropped socket meant a fresh auth was needed before anything
            // else could be sent again.
            if case .offline = state { self?.authed = false }
        }
        events.onControl = { [weak self] object in self?.handleControl(object) }
        events.onEnvelope = { [weak self] envelope in self?.handleEnvelope(envelope) }
        let c = RelayConnection(base: relay, role: .client, signer: identity, events: events)
        connection = c
        c.start()
    }

    /// Every relay control message reaching this device — `authed`, pairing
    /// answers, refusals — after `RelayConnection` has already answered the
    /// challenge and updated its own state.
    private func handleControl(_ object: [String: Any]) {
        guard let type = object["type"] as? String else { return }
        switch type {
        case "authed":
            authed = true
            sendPairIfPending()
        case "paired":
            guard let hostIdValue = object["hostId"] as? String,
                  let hostKeyB64 = object["hostPublicKey"] as? String,
                  let spki = Data(base64Encoded: hostKeyB64)
            else { return }
            hostId = hostIdValue
            hostPublicKeySPKI = spki
            paired = true
            sendHello()
        case "pair-denied":
            paired = false
        case "refused":
            lastRefusedReason = (object["reason"] as? String) ?? "unknown"
        default:
            break
        }
    }

    // MARK: - Pairing + handshake

    /// Queues a pairing request; sent immediately if already authed, or on
    /// the next "authed" otherwise — the relay only accepts a peer's first
    /// message as its auth reply, so "pair" can never be sent ahead of it.
    /// `proof` defaults to the real one: HMAC over our own SPKI under the
    /// secret half of the scanned payload, exactly as the web client
    /// computes it (security review C2). Passing a different one is how the
    /// bad-proof leg proves the host refuses to prompt.
    func pair(_ payload: PairingPayload, name: String = "probe-client", proof: String? = nil) {
        pendingPairToken = payload.token
        pendingPairName = name
        pendingPairProof = proof ?? Self.proof(for: payload, deviceSPKI: identity.publicKeySPKI)
        sendPairIfPending()
    }

    /// The proof a device holding this payload would send.
    static func proof(for payload: PairingPayload, deviceSPKI: Data) -> String {
        guard let secret = RemotePairing.data(fromBase64url: payload.secret) else { return "" }
        return RemotePairing.proof(secret: secret, deviceSPKI: deviceSPKI).base64EncodedString()
    }

    private func sendPairIfPending() {
        guard authed, let token = pendingPairToken else { return }
        connection?.send(control: ["type": "pair", "token": token,
                                   "publicKey": identity.publicKeySPKI.base64EncodedString(),
                                   "name": pendingPairName,
                                   "proof": pendingPairProof ?? ""])
        pendingPairToken = nil
        pendingPairProof = nil
    }

    /// The client speaks first (mirrors RemoteHost.startSession): a fresh
    /// ephemeral, signed and sent in the clear inside an envelope, kept
    /// around until the host's own Hello comes back.
    private func sendHello() {
        let hello: RemoteHandshake.Hello
        let ephemeral: P256.KeyAgreement.PrivateKey
        do {
            (hello, ephemeral) = try RemoteHandshake.makeHello(signer: identity)
        } catch {
            // `RemoteHost` logs the same condition (`RemoteHost.swift`'s
            // startSession). The silent one was in the tool used to DIAGNOSE
            // this protocol, where a handshake that simply never starts is the
            // worst possible thing to have no line about. stderr, so it cannot
            // land in the middle of the UIPROBE output the probe legs parse.
            FileHandle.standardError.write(
                Data("memterm probe-client: could not build a Hello: \(error)\n".utf8))
            return
        }
        myEphemeral = ephemeral
        sendEnvelope(to: hostId, payload: HelloWire.encode(hello))
    }

    private func handleEnvelope(_ envelope: RemoteEnvelope) {
        guard envelope.to == deviceId else { return }
        if let hello = HelloWire.decode(envelope.payload) {
            guard RemoteHandshake.verifyHello(hello, peerSPKI: hostPublicKeySPKI),
                  let ephemeral = myEphemeral,
                  let keys = try? RemoteHandshake.deriveKeys(
                      myEphemeral: ephemeral, peerEphemeralRaw: hello.ephemeralRaw,
                      hostId: hostId, deviceId: deviceId, iAmHost: false)
            else { return }
            sessionKeys = keys
            handshakeComplete = true
            return
        }
        guard let keys = sessionKeys,
              let plaintext = try? keys.open(envelope.payload),
              let message = RemoteMessage.decode(plaintext)
        else { return }
        switch message {
        case .tree(let tree): lastTree = tree
        case .screen(let cols, let rows, let bytes, _, _, _):
            lastScreen = (cols, rows, bytes)
            screenCount += 1
        case .output(let bytes): receivedOutput.append(bytes)
        case .resized(let cols, let rows): lastResized = (cols, rows)
        case .refused(let reason): lastRefusedReason = reason
        case .treeChanged: treeChangedCount += 1
        case .scrollMode(let app): lastScrollMode = app
        default: break
        }
    }

    // MARK: - Outbound RemoteMessages

    /// Sealed with whatever session key this client currently holds. Safe to
    /// call even with a stale key (e.g. right after a revoke, before any
    /// fresh handshake): the relay's allow-list check runs before the
    /// envelope is ever handed to the host, so a rejected send never needs a
    /// valid seal to prove the point.
    func send(_ message: RemoteMessage) {
        guard let keys = sessionKeys, let record = try? keys.seal(message.encode()) else { return }
        sendEnvelope(to: hostId, payload: record)
    }

    func disconnect() {
        // No longer resets `authed = false` here: `stop()` bumps the
        // connection's own generation before any in-flight receive failure
        // can land, so the old reset was guarding a race that can't happen
        // anymore.
        connection?.stop()
        connection = nil
    }

    private func sendEnvelope(to: String, payload: Data) {
        let envelope = RemoteEnvelope(to: to, from: deviceId, payload: payload)
        connection?.send(envelope: envelope, completion: nil)
    }
}
