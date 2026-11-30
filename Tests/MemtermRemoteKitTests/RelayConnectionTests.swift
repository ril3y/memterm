import XCTest
@testable import MemtermRemoteKit
import MemtermRemoteKitTesting

final class RelayConnectionTests: XCTestCase {
    private var factory: FakeTransportFactory!
    private var scheduler: FakeScheduler!
    private var states: [RelayConnection.State] = []
    private var controls: [[String: Any]] = []
    private var envelopes: [RemoteEnvelope] = []
    private var identity: RemoteIdentity!

    override func setUp() {
        super.setUp()
        factory = FakeTransportFactory(); scheduler = FakeScheduler()
        states = []; controls = []; envelopes = []
        identity = RemoteIdentity.generate()   // fresh P-256 key
    }

    private func make(role: RelayConnection.Role = .client,
                      extra: @escaping () -> [String: Any] = { [:] }) -> RelayConnection {
        var events = RelayConnection.Events()
        events.onState = { [self] in states.append($0) }
        events.onControl = { [self] in controls.append($0) }
        events.onEnvelope = { [self] in envelopes.append($0) }
        return RelayConnection(base: URL(string: "wss://relay.example.test")!, role: role, signer: identity,
                               extraAuthFields: extra, events: events, transports: factory,
                               schedule: { [self] d, body in scheduler.schedule(d, body) })
    }

    /// The relay's first frame; the connection must answer `auth`.
    private func challenge(_ t: FakeWebSocketTransport) {
        t.push(["type": "challenge", "nonce": Data(repeating: 7, count: 32).base64EncodedString()])
    }

    /// I4: a Secure Enclave key fails to sign for ordinary reasons (locked
    /// device, cancelled biometric prompt, timeout) — this stands in for
    /// that, unconditionally.
    private struct ThrowingSigner: RemoteSigner {
        struct SigningError: Error {}
        let id = "throws"
        let publicKeySPKI = Data([1, 2, 3])
        func sign(_ data: Data) throws -> Data { throw SigningError() }
    }

    func testConnectsToRolePathAndAnswersChallenge() {
        let c = make(role: .host, extra: { ["allowed": ["abc"]] })
        c.start()
        let t = factory.current
        XCTAssertEqual(t.url.path, "/host")
        XCTAssertTrue(t.resumed)
        XCTAssertEqual(states, [.connecting])
        challenge(t)
        let auth = t.lastSent!
        XCTAssertEqual(auth["type"] as? String, "auth")
        XCTAssertEqual(auth["publicKey"] as? String, identity.publicKeySPKI.base64EncodedString())
        let sig = Data(base64Encoded: auth["signature"] as! String)!
        XCTAssertEqual(sig.count, 64, "raw r‖s P-256 signature")
        XCTAssertEqual(auth["allowed"] as? [String], ["abc"], "host auth carries its allow-list")
        XCTAssertEqual(controls.last?["type"] as? String, "challenge",
                       "the connection answers the challenge itself but still reports it, so a host can log the handshake it just took part in")
    }

    func testAuthCarriesExtraFieldsPerRole() {
        let c = make(role: .client)
        c.start(); challenge(factory.current)
        XCTAssertNil(factory.current.lastSent!["allowed"], "a client sends no allow-list")
    }

    func testAuthedSetsConnectedAndForwardsControl() {
        let c = make()
        c.start(); challenge(factory.current)
        factory.current.push(["type": "authed", "id": identity.id])
        XCTAssertEqual(states.last, .connected)
        XCTAssertEqual(controls.last?["type"] as? String, "authed")
    }

    func testEnvelopesAreDecodedAndForwarded() {
        let c = make()
        c.start(); challenge(factory.current)
        factory.current.push(["type": "authed", "id": identity.id])
        factory.current.push(["type": "env", "to": identity.id, "from": "abcdefghijklmnop", "payload": Data([1, 2, 3]).base64EncodedString()])
        XCTAssertEqual(envelopes.count, 1)
        XCTAssertEqual(envelopes.first?.from, "abcdefghijklmnop")
        XCTAssertEqual(envelopes.first?.payload, Data([1, 2, 3]))
        XCTAssertEqual(controls.filter { ($0["type"] as? String) == "env" }.count, 0, "envelopes never reach onControl")
    }

    func testFailureGoesOfflineAndReconnectsWithDoublingBackoff() {
        let c = make()
        c.start()
        factory.current.fail("boom")
        XCTAssertEqual(states.last, .offline("boom"))
        XCTAssertEqual(scheduler.pendingDelays.last, 1)
        scheduler.fireNext()                              // reconnect #1
        XCTAssertEqual(factory.made.count, 2)
        factory.current.fail("boom")
        XCTAssertEqual(scheduler.pendingDelays.last, 2)
        scheduler.fireNext()
        factory.current.fail("boom")
        XCTAssertEqual(scheduler.pendingDelays.last, 4)
        for _ in 0..<6 { scheduler.fireNext(); factory.current.fail("boom") }
        XCTAssertEqual(scheduler.pendingDelays.last, 30, "capped at 30 s")
    }

    func testBackoffResetsOnlyOnAuthed() {
        let c = make()
        // Each failure SCHEDULES the current backoff, then doubles it: the
        // delays a caller observes are 1, 2, 4, … and the point of this test
        // is that a socket which opens, and even challenges, but never
        // authenticates does not send that sequence back to 1.
        c.start(); factory.current.fail("x"); scheduler.fireNext()   // scheduled 1, next is 2
        factory.current.fail("x"); scheduler.fireNext()              // scheduled 2, next is 4
        challenge(factory.current)
        factory.current.fail("x")
        XCTAssertEqual(scheduler.pendingDelays.last, 4, "a challenge without authed must not reset the backoff")
        scheduler.fireNext()
        challenge(factory.current)
        factory.current.push(["type": "authed", "id": identity.id])
        factory.current.fail("x")
        XCTAssertEqual(scheduler.pendingDelays.last, 1, "authed resets it")
    }

    func testStaleSocketFramesAreDropped() {
        let c = make()
        c.start()
        let first = factory.current
        c.stop()
        first.push(["type": "authed", "id": identity.id])                                   // arrives after stop
        XCTAssertFalse(states.contains(.connected))
        c.start()
        let second = factory.current
        first.push(["type": "env", "to": identity.id, "from": "abcdefghijklmnop", "payload": "AQID"])
        XCTAssertTrue(envelopes.isEmpty, "a frame from the replaced socket is ignored")
        challenge(second); second.push(["type": "authed", "id": identity.id])
        XCTAssertEqual(states.last, .connected)
    }

    /// I3: `start()` is a public entry point a caller (an iOS view model's
    /// `onAppear`, most plausibly) can call more than once. A second call
    /// must not orphan a live, already-authenticated socket.
    func testStartClosesThePreviousSocketRatherThanOrphaningIt() {
        let c = make()
        c.start()
        challenge(factory.current)
        factory.current.push(["type": "authed", "id": identity.id])
        let first = factory.current
        XCTAssertFalse(first.cancelled)
        c.start()
        XCTAssertTrue(first.cancelled, "the replaced socket is closed, not merely orphaned")
        XCTAssertEqual(factory.made.count, 2, "a second transport is made")
    }

    /// I4: a signing failure (the ordinary case for a Secure Enclave key —
    /// locked device, cancelled prompt, timeout) must not become an empty
    /// signature on the wire. It routes to the same path a dead socket
    /// takes: offline, with the normal reconnect backoff, since a locked
    /// phone may be unlocked by the time it fires.
    func testSigningFailureGoesOfflineWithoutSendingAuth() {
        var events = RelayConnection.Events()
        events.onState = { [self] in states.append($0) }
        let c = RelayConnection(base: URL(string: "wss://relay.example.test")!, role: .client,
                                signer: ThrowingSigner(), events: events, transports: factory,
                                schedule: { [self] d, body in scheduler.schedule(d, body) })
        c.start()
        challenge(factory.current)
        guard case .offline = states.last else {
            return XCTFail("expected .offline after a signing failure, got \(String(describing: states.last))")
        }
        XCTAssertNil(factory.current.lastSent, "no auth frame is ever sent when signing throws")
        XCTAssertEqual(scheduler.pendingDelays, [1], "a reconnect is scheduled with the normal backoff")
    }

    // MARK: - Challenge hardening (remote-local-network design, revision 1)
    //
    // The identity that answers the relay's challenge also signs session
    // Hellos, so a relay (or anything posing as one) must not get it to
    // sign arbitrary data. Each connection signs exactly one challenge, only
    // before it has sent `auth`, and only if the nonce is exactly the 32
    // bytes `relay/src/auth.ts` mints — a Hello payload is the label plus a
    // 65-byte key, so the two can never collide. Anything else drops the
    // connection without signing.

    /// Records every payload it is asked to sign.
    private final class CountingSigner: RemoteSigner {
        let inner: RemoteIdentity
        var signed: [Data] = []
        init(_ inner: RemoteIdentity) { self.inner = inner }
        var id: String { inner.id }
        var publicKeySPKI: Data { inner.publicKeySPKI }
        func sign(_ data: Data) throws -> Data { signed.append(data); return try inner.sign(data) }
    }

    private func makeCounting() -> (RelayConnection, CountingSigner) {
        let signer = CountingSigner(identity)
        var events = RelayConnection.Events()
        events.onState = { [self] in states.append($0) }
        events.onControl = { [self] in controls.append($0) }
        events.onEnvelope = { [self] in envelopes.append($0) }
        let c = RelayConnection(base: URL(string: "wss://relay.example.test")!, role: .client, signer: signer,
                                events: events, transports: factory,
                                schedule: { [self] d, body in scheduler.schedule(d, body) })
        return (c, signer)
    }

    private func authFrames(_ t: FakeWebSocketTransport) -> Int {
        t.sent.filter { $0.contains("\"type\":\"auth\"") }.count
    }

    private func assertDropped(_ t: FakeWebSocketTransport, _ why: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(t.cancelled, "the socket is closed: \(why)", file: file, line: line)
        guard case .offline = states.last else {
            return XCTFail("expected .offline (\(why)), got \(String(describing: states.last))", file: file, line: line)
        }
        XCTAssertEqual(scheduler.pendingDelays.last, 1, "the normal reconnect backoff applies", file: file, line: line)
    }

    func testChallengeOfWrongLengthIsNeverSigned() {
        for count in [0, 16, 31, 33, 64, 65 + RemoteHandshake.helloSigningLabel.utf8.count] {
            setUp()
            let (c, signer) = makeCounting()
            c.start()
            let t = factory.current
            t.push(["type": "challenge", "nonce": Data(repeating: 9, count: count).base64EncodedString()])
            XCTAssertTrue(signer.signed.isEmpty, "a \(count)-byte challenge is not signed")
            XCTAssertEqual(authFrames(t), 0, "no auth for a \(count)-byte challenge")
            XCTAssertFalse(controls.contains { $0["type"] as? String == "challenge" },
                           "a refused challenge is not reported as a handshake step")
            assertDropped(t, "\(count)-byte challenge")
            c.stop()
        }
    }

    func testHelloShapedChallengeIsNeverSigned() {
        let (c, signer) = makeCounting()
        c.start()
        let t = factory.current
        let hello = RemoteHandshake.helloSigningPayload(ephemeralRaw: Data(repeating: 4, count: 65))
        t.push(["type": "challenge", "nonce": hello.base64EncodedString()])
        XCTAssertTrue(signer.signed.isEmpty, "a relay cannot get a Hello signed through the challenge")
        assertDropped(t, "Hello-shaped challenge")
    }

    func testSecondChallengeOnOneConnectionIsNeverSigned() {
        let (c, signer) = makeCounting()
        c.start()
        let t = factory.current
        challenge(t)
        XCTAssertEqual(signer.signed.count, 1)
        t.push(["type": "challenge", "nonce": Data(repeating: 8, count: 32).base64EncodedString()])
        XCTAssertEqual(signer.signed.count, 1, "only the first challenge is signed")
        XCTAssertEqual(authFrames(t), 1, "exactly one auth per connection")
        assertDropped(t, "second challenge")
    }

    func testChallengeAfterAuthedIsNeverSigned() {
        let (c, signer) = makeCounting()
        c.start()
        let t = factory.current
        challenge(t)
        t.push(["type": "authed", "id": identity.id])
        XCTAssertEqual(states.last, .connected)
        t.push(["type": "challenge", "nonce": Data(repeating: 8, count: 32).base64EncodedString()])
        XCTAssertEqual(signer.signed.count, 1, "a challenge after authed is not signed")
        assertDropped(t, "challenge after authed")
    }

    func testAuthedBeforeAuthIsAProtocolError() {
        let (c, signer) = makeCounting()
        c.start()
        let t = factory.current
        t.push(["type": "authed", "id": identity.id])
        XCTAssertFalse(states.contains(.connected), "authed with no auth sent is not a connection")
        XCTAssertFalse(controls.contains { $0["type"] as? String == "authed" }, "and is not reported as one")
        XCTAssertTrue(signer.signed.isEmpty)
        assertDropped(t, "authed before auth")
    }

    func testAuthedForAnotherIdentityIsAProtocolError() {
        let (c, _) = makeCounting()
        c.start()
        let t = factory.current
        challenge(t)
        t.push(["type": "authed", "id": RemoteIdentity.generate().id])
        XCTAssertFalse(states.contains(.connected), "an authed naming another key is not our connection")
        XCTAssertFalse(controls.contains { $0["type"] as? String == "authed" })
        assertDropped(t, "authed with a different id")
    }

    func testAuthedWithNoIdIsAProtocolError() {
        let (c, _) = makeCounting()
        c.start()
        let t = factory.current
        challenge(t)
        t.push(["type": "authed"])
        XCTAssertFalse(states.contains(.connected))
        assertDropped(t, "authed with no id")
    }

    func testApplicationFramesBeforeAuthedReachNoCallback() {
        let preAuth: [[String: Any]] = [
            ["type": "env", "to": identity.id, "from": "abcdefghijklmnop", "payload": "AQID"],
            ["type": "paired", "hostId": "abcdefghijklmnop", "hostPublicKey": "AQID"],
            ["type": "pair-denied", "reason": "token"],
            ["type": "online", "hostId": "abcdefghijklmnop"],
            ["type": "refused", "reason": "not-allowed"],
        ]
        for frame in preAuth {
            for afterChallenge in [false, true] {
                setUp()
                let (c, _) = makeCounting()
                c.start()
                let t = factory.current
                if afterChallenge { challenge(t) }
                controls = []
                t.push(frame)
                let what = "\(frame["type"]!) \(afterChallenge ? "after challenge" : "before challenge")"
                XCTAssertTrue(envelopes.isEmpty, "\(what): no envelope callback")
                XCTAssertTrue(controls.isEmpty, "\(what): no control callback")
                assertDropped(t, what)
                c.stop()
            }
        }
    }

    func testEachReconnectSignsItsOwnSingleChallenge() {
        let (c, signer) = makeCounting()
        c.start()
        challenge(factory.current)
        factory.current.push(["type": "authed", "id": identity.id])
        factory.current.fail("drop")
        scheduler.fireNext()                                            // reconnect
        let second = factory.current
        second.push(["type": "challenge", "nonce": Data(repeating: 3, count: 32).base64EncodedString()])
        XCTAssertEqual(signer.signed.count, 2, "a fresh connection gets a fresh handshake")
        XCTAssertEqual(signer.signed.last, Data(repeating: 3, count: 32))
        XCTAssertEqual(authFrames(second), 1)
        second.push(["type": "authed", "id": identity.id])
        XCTAssertEqual(states.last, .connected)
    }

    /// Recommendation 4: the ping's re-arm across a reconnect had no
    /// coverage — every other ping test stays within one generation.
    func testPingReArmsAndTargetsTheNewTransportAfterReconnect() {
        let c = make()
        c.start()
        factory.current.fail("boom")
        scheduler.fireNext()                                    // reconnect -> new transport
        XCTAssertEqual(scheduler.pendingDelays, [30], "ping re-armed after reconnect")
        let reconnected = factory.current
        scheduler.fireNext()                                    // fires the ping
        XCTAssertEqual(reconnected.pings, 1, "pings the NEW transport, not the replaced one")
    }

    func testStopCancelsTheLiveSocket() {
        let c = make()
        c.start()
        XCTAssertFalse(factory.current.cancelled)
        c.stop()
        XCTAssertTrue(factory.current.cancelled, "stop() cancels the socket it is holding")
        XCTAssertEqual(states.last, .off)
    }

    func testStopCancelsPendingWorkAndResetsBackoff() {
        let c = make()
        c.start(); factory.current.fail("x")            // schedules 1, next would be 2
        c.stop()
        XCTAssertTrue(scheduler.pendingDelays.isEmpty, "reconnect and ping work cancelled")
        c.start(); factory.current.fail("x")
        XCTAssertEqual(scheduler.pendingDelays.last, 1, "backoff reset by stop")
    }

    func testPingEveryThirtySecondsWhileConnected() {
        let c = make()
        c.start()
        XCTAssertEqual(scheduler.pendingDelays, [30])
        scheduler.fireNext()
        XCTAssertEqual(factory.current.pings, 1)
        XCTAssertEqual(scheduler.pendingDelays, [30], "re-armed")
        c.stop()
        XCTAssertTrue(scheduler.pendingDelays.isEmpty)
    }

    func testSendCompletionAlwaysFires() {
        let c = make()
        let env = RemoteEnvelope(to: "abcdefghijklmnop", from: identity.id, payload: Data([9]))
        var fired = 0
        c.send(envelope: env) { fired += 1 }                              // no socket yet
        let exp = expectation(description: "completion hops to main")
        DispatchQueue.main.async { exp.fulfill() }
        wait(for: [exp], timeout: 1)
        XCTAssertEqual(fired, 1)
        c.start()
        c.send(envelope: env) { fired += 1 }
        let exp2 = expectation(description: "sent completion")
        DispatchQueue.main.async { exp2.fulfill() }
        wait(for: [exp2], timeout: 1)
        XCTAssertEqual(fired, 2)
        XCTAssertEqual(factory.current.lastSent?["type"] as? String, "env")
    }

    func testSendControlIsNoOpWithoutSocket() {
        let c = make()
        c.send(control: ["type": "allowed", "devices": []])
        XCTAssertTrue(factory.made.isEmpty)
    }

    /// A base URL that cannot produce a `/host`-or-`/client` URL is a
    /// configuration error, not a transient one: `connect()` must not leave
    /// `running == true` with a reconnect that can never succeed (a live
    /// bug fixed alongside this test — the old code called
    /// `setState(.offline(...))` here and scheduled nothing, a dead end).
    /// `RelayConnection.connectURL` is exercised directly first to confirm
    /// no `URL` this suite could construct actually trips it — Foundation's
    /// `URLComponents` turned out to accept every malformed base tried,
    /// including `wss://` itself — so the failure is simulated through the
    /// injectable `makeConnectURL`, the same seam `transports` and
    /// `schedule` already use for deterministic tests.
    func testUnusableConnectURLGoesOffAndSchedulesNothing() {
        XCTAssertNotNil(RelayConnection.connectURL(URL(string: "wss://")!, .host),
                        "documents that this base does NOT trip the real builder")
        var events = RelayConnection.Events()
        events.onState = { [self] in states.append($0) }
        let c = RelayConnection(base: URL(string: "wss://relay.example.test")!, role: .host, signer: identity,
                                events: events, transports: factory,
                                schedule: { [self] d, body in scheduler.schedule(d, body) },
                                makeConnectURL: { _, _ in nil })
        c.start()
        XCTAssertEqual(c.state, .off, "off, not offline — a bad config, not a dropped connection")
        XCTAssertTrue(states.isEmpty, "off → off is not a transition; nothing new to tell a caller")
        XCTAssertTrue(factory.made.isEmpty, "no transport is made")
        XCTAssertTrue(scheduler.pendingDelays.isEmpty, "no reconnect or ping is scheduled")
    }
}
