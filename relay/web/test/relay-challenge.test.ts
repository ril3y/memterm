// Challenge hardening (remote-local-network design, revision 1). The
// browser identity that answers the relay's challenge also signs session
// Hellos, so a relay -- or anything posing as one -- must not get it to sign
// arbitrary data. Each socket signs exactly one challenge, only before it
// has sent `auth`, and only if the nonce is exactly the 32 bytes
// `relay/src/auth.ts` mints. Anything else closes the socket unsigned.
import { test, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { RelayClient } from "../src/relay.js";
import { generateIdentity, HELLO_SIGNING_LABEL, type Identity } from "../src/crypto.js";

class FakeSocket {
  static CONNECTING = 0;
  static OPEN = 1;
  static CLOSING = 2;
  static CLOSED = 3;
  static made: FakeSocket[] = [];
  readyState = FakeSocket.OPEN;
  sent: Record<string, unknown>[] = [];
  closed = false;
  private listeners = new Map<string, ((ev: { data?: unknown }) => void)[]>();
  constructor(readonly url: string) {
    FakeSocket.made.push(this);
  }
  addEventListener(type: string, fn: (ev: { data?: unknown }) => void): void {
    this.listeners.set(type, [...(this.listeners.get(type) ?? []), fn]);
  }
  send(data: string): void {
    this.sent.push(JSON.parse(data) as Record<string, unknown>);
  }
  close(): void {
    if (this.closed) return;
    this.closed = true;
    this.readyState = FakeSocket.CLOSED;
    for (const fn of this.listeners.get("close") ?? []) fn({});
  }
  push(obj: unknown): void {
    for (const fn of this.listeners.get("message") ?? []) fn({ data: JSON.stringify(obj) });
  }
  auths(): number {
    return this.sent.filter((m) => m.type === "auth").length;
  }
}

const realWebSocket = globalThis.WebSocket;
let identity: Identity;
let authed: string[];
let appCallbacks: string[];
let client: RelayClient;
let rejections: unknown[];
const onRejection = (reason: unknown) => rejections.push(reason);

function b64(bytes: Uint8Array): string {
  return Buffer.from(bytes).toString("base64");
}
function nonce(count: number, fill = 7): string {
  return b64(new Uint8Array(count).fill(fill));
}
/** Lets the client's async signing finish. */
async function settle(): Promise<void> {
  for (let i = 0; i < 5; i++) await new Promise((r) => setTimeout(r, 0));
}
function current(): FakeSocket {
  return FakeSocket.made[FakeSocket.made.length - 1];
}

beforeEach(async () => {
  FakeSocket.made = [];
  (globalThis as { WebSocket: unknown }).WebSocket = FakeSocket;
  identity = await generateIdentity();
  authed = [];
  appCallbacks = [];
  rejections = [];
  process.on("unhandledRejection", onRejection);
  client = new RelayClient("wss://relay.example.test", identity, events());
  client.connect();
});

afterEach(() => {
  client.close();
  process.off("unhandledRejection", onRejection);
  assert.deepEqual(rejections, [], "no unhandled promise rejections");
  (globalThis as { WebSocket: unknown }).WebSocket = realWebSocket;
});

function events() {
  return {
    onAuthed: (id: string) => authed.push(id),
    onPaired: () => appCallbacks.push("paired"),
    onPairDenied: () => appCallbacks.push("pair-denied"),
    onOnline: () => appCallbacks.push("online"),
    onOffline: () => appCallbacks.push("offline"),
    onRefused: () => appCallbacks.push("refused"),
    onEnvelope: () => appCallbacks.push("env"),
  };
}

test("a 32-byte challenge is answered once, then authed connects", async () => {
  const ws = current();
  ws.push({ type: "challenge", nonce: nonce(32) });
  await settle();
  assert.equal(ws.auths(), 1);
  ws.push({ type: "authed", id: identity.id });
  assert.deepEqual(authed, [identity.id]);
  assert.equal(ws.closed, false);
});

test("a challenge of any other length is never signed", async () => {
  for (const count of [0, 16, 31, 33, 64, 65 + HELLO_SIGNING_LABEL.length]) {
    client.close();
    client = new RelayClient("wss://relay.example.test", identity, {});
    client.connect();
    const ws = current();
    ws.push({ type: "challenge", nonce: nonce(count) });
    await settle();
    assert.equal(ws.auths(), 0, `no auth for a ${count}-byte challenge`);
    assert.equal(ws.closed, true, `the socket is closed after a ${count}-byte challenge`);
  }
});

test("a second challenge on one socket is never signed, even mid-signing", async () => {
  const ws = current();
  ws.push({ type: "challenge", nonce: nonce(32, 1) });
  ws.push({ type: "challenge", nonce: nonce(32, 2) }); // before the first signature resolves
  await settle();
  assert.equal(ws.auths(), 0, "the socket was refused before its auth went out");
  assert.equal(ws.closed, true);
});

test("a challenge after authed is never signed", async () => {
  const ws = current();
  ws.push({ type: "challenge", nonce: nonce(32) });
  await settle();
  ws.push({ type: "authed", id: identity.id });
  ws.push({ type: "challenge", nonce: nonce(32, 9) });
  await settle();
  assert.equal(ws.auths(), 1, "exactly one auth per socket");
  assert.equal(ws.closed, true);
});

test("authed before any auth is a protocol error", async () => {
  const ws = current();
  ws.push({ type: "authed", id: identity.id });
  assert.deepEqual(authed, [], "not reported as authenticated");
  assert.equal(ws.closed, true);
});

test("each reconnect gets its own single challenge", async () => {
  const first = current();
  first.push({ type: "challenge", nonce: nonce(32) });
  await settle();
  first.push({ type: "authed", id: identity.id });
  first.close();
  await new Promise((r) => setTimeout(r, 1100)); // MIN_BACKOFF_MS
  const second = current();
  assert.notEqual(second, first, "a new socket was opened");
  second.push({ type: "challenge", nonce: nonce(32, 3) });
  await settle();
  assert.equal(second.auths(), 1);
  second.push({ type: "authed", id: identity.id });
  assert.deepEqual(authed, [identity.id, identity.id]);
});

test("frames from a replaced socket are ignored", async () => {
  const first = current();
  first.push({ type: "challenge", nonce: nonce(32) });
  first.close();
  await settle();
  assert.equal(first.auths(), 0, "a socket closed before signing finished gets no auth");
});

test("an authed that arrives while the signature is pending is refused", async () => {
  const ws = current();
  ws.push({ type: "challenge", nonce: nonce(32) });
  ws.push({ type: "authed", id: identity.id }); // before auth could have gone out
  await settle();
  assert.deepEqual(authed, [], "not reported as authenticated");
  assert.equal(ws.auths(), 0, "the pending signature is never sent");
  assert.equal(ws.closed, true);
});

test("a signing failure closes the socket without an unhandled rejection", async () => {
  client.close();
  // A public key cannot sign: crypto.subtle.sign rejects.
  const keyPair = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, false, ["sign", "verify"]);
  const broken: Identity = { ...identity, privateKey: keyPair.publicKey };
  client = new RelayClient("wss://relay.example.test", broken, events());
  client.connect();
  const ws = current();
  ws.push({ type: "challenge", nonce: nonce(32) });
  await settle();
  assert.equal(ws.auths(), 0);
  assert.equal(ws.closed, true);
});

test("an authed naming another identity is refused", async () => {
  const other = await generateIdentity();
  const ws = current();
  ws.push({ type: "challenge", nonce: nonce(32) });
  await settle();
  ws.push({ type: "authed", id: other.id });
  assert.deepEqual(authed, []);
  assert.equal(ws.closed, true);
  ws.push({ type: "authed", id: identity.id }); // a closed socket's later frames do nothing
  assert.deepEqual(authed, []);
});

test("application frames before authed reach no callback", async () => {
  const frames = [
    { type: "env", to: "x", from: "abcdefghijklmnop", payload: "AQID" },
    { type: "paired", hostId: "abcdefghijklmnop", hostPublicKey: "AQID" },
    { type: "pair-denied", reason: "token" },
    { type: "online", hostId: "abcdefghijklmnop" },
    { type: "offline", hostId: "abcdefghijklmnop", lastSeen: 1 },
    { type: "refused", reason: "not-allowed" },
  ];
  for (const frame of frames) {
    for (const afterChallenge of [false, true]) {
      client.close();
      client = new RelayClient("wss://relay.example.test", identity, events());
      client.connect();
      const ws = current();
      if (afterChallenge) {
        ws.push({ type: "challenge", nonce: nonce(32) });
        await settle();
      }
      ws.push(frame);
      await settle();
      const what = `${frame.type} ${afterChallenge ? "after" : "before"} challenge`;
      assert.deepEqual(appCallbacks, [], `${what}: no app callback`);
      assert.equal(ws.closed, true, `${what}: socket closed`);
    }
  }
});

test("application frames after authed are delivered", async () => {
  const ws = current();
  ws.push({ type: "challenge", nonce: nonce(32) });
  await settle();
  ws.push({ type: "authed", id: identity.id });
  ws.push({ type: "online", hostId: "abcdefghijklmnop" });
  assert.deepEqual(appCallbacks, ["online"]);
  assert.equal(ws.closed, false);
});
