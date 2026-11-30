// Relay socket for the web client (decision doc 2026-09-19): the `/client`
// WebSocket, its auth handshake, envelope send/receive, and reconnect with
// backoff. Matches `relay/src/server.ts` exactly -- see the comments there
// for the wire shapes this file produces and consumes.

import type { Identity } from "./crypto.js";
import { signNonce } from "./crypto.js";
import { envelope, parseEnvelope } from "./codec.js";

function toBase64(bytes: Uint8Array): string {
  let binary = "";
  for (const b of bytes) binary += String.fromCharCode(b);
  return btoa(binary);
}

function fromBase64(s: string): Uint8Array | undefined {
  try {
    const binary = atob(s);
    const out = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) out[i] = binary.charCodeAt(i);
    return out;
  } catch {
    return undefined;
  }
}

export interface RelayEvents {
  /** The relay accepted our auth signature; `id` is our own id (derived from our SPKI). */
  onAuthed?: (id: string) => void;
  onPaired?: (hostId: string, hostPublicKey: string) => void;
  onPairDenied?: (reason: string) => void;
  onOnline?: (hostId: string) => void;
  onOffline?: (hostId: string, lastSeenMs: number) => void;
  /** A relay-level routing failure for an envelope we sent. One reason,
   *  `not-allowed`, covers both "not connected" and "not permitted": the
   *  relay deliberately does not say which (security review L2). */
  onRefused?: (reason: string) => void;
  onEnvelope?: (from: string, payload: Uint8Array) => void;
  /** The socket dropped (initial connect failure or a later close); a reconnect is already scheduled. */
  onDisconnected?: () => void;
}

const MIN_BACKOFF_MS = 1000;
const MAX_BACKOFF_MS = 30_000;
/**
 * The only challenge size this client signs: what `relay/src/auth.ts` mints.
 * The same identity signs session Hellos (label + 65-byte key), so a fixed
 * 32-byte nonce keeps the two signing domains disjoint.
 */
export const CHALLENGE_LENGTH = 32;

/**
 * Where one socket is in the relay handshake; each socket signs at most one
 * challenge. `signing` covers the async signature: an `authed` then is early
 * (no auth has gone out) and is refused. `closed` means this socket was
 * refused; nothing more on it is acted on.
 */
type Handshake = "awaiting-challenge" | "signing" | "awaiting-authed" | "authed" | "closed";

/**
 * One logical connection to the relay's `/client` endpoint. Handles the
 * challenge/auth handshake on every (re)connect and reconnects on close with
 * exponential backoff, 1s -> 30s. `connect`/`close` are the only lifecycle
 * calls; everything else is fire-and-forget sends plus the `RelayEvents`
 * callbacks.
 */
export class RelayClient {
  private ws: WebSocket | undefined;
  private closedByCaller = false;
  private backoffMs = MIN_BACKOFF_MS;
  private reconnectTimer: ReturnType<typeof setTimeout> | undefined;
  private handshake: Handshake = "awaiting-challenge";

  constructor(
    private readonly relayWsUrl: string,
    private readonly identity: Identity,
    private readonly events: RelayEvents
  ) {}

  connect(): void {
    this.closedByCaller = false;
    this.open();
  }

  close(): void {
    this.closedByCaller = true;
    if (this.reconnectTimer !== undefined) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = undefined;
    }
    this.ws?.close();
    this.ws = undefined;
  }

  /**
   * `proof` is `HMAC(secret half of the QR token, label ‖ our SPKI)` --
   * see `crypto.ts`'s `pairProof`. The relay forwards it untouched; only
   * the host can check it, and it refuses to prompt without one (security
   * review C2).
   */
  pair(token: string, name: string, proof: string): void {
    this.send({ type: "pair", token, publicKey: toBase64(this.identity.publicKeySPKI), name, proof });
  }

  sendEnvelope(to: string, payload: Uint8Array): void {
    this.raw(envelope(to, this.identity.id, payload));
  }

  private open(): void {
    // Never let a stray reconnect stack a second live socket on top of one
    // that is still connecting/open.
    if (this.ws && this.ws.readyState !== WebSocket.CLOSED) return;
    const ws = new WebSocket(`${this.relayWsUrl.replace(/\/+$/, "")}/client`);
    this.ws = ws;
    this.handshake = "awaiting-challenge";
    ws.addEventListener("message", (ev) => {
      this.handleMessage(ws, String(ev.data));
    });
    ws.addEventListener("close", () => {
      if (this.ws === ws) this.ws = undefined;
      this.events.onDisconnected?.();
      if (!this.closedByCaller) this.scheduleReconnect();
    });
    ws.addEventListener("error", () => ws.close());
  }

  private scheduleReconnect(): void {
    if (this.reconnectTimer !== undefined) return;
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = undefined;
      this.open();
    }, this.backoffMs);
    this.backoffMs = Math.min(this.backoffMs * 2, MAX_BACKOFF_MS);
  }

  private handleMessage(ws: WebSocket, raw: string): void {
    // A frame from a socket this client has already replaced or refused is
    // ignored.
    if (ws !== this.ws || this.handshake === "closed") return;
    const env = parseEnvelope(raw);
    if (env) {
      // Routing only happens after the relay authenticated us.
      if (this.handshake !== "authed") return this.refuse(ws);
      this.events.onEnvelope?.(env.from, env.payload);
      return;
    }
    let value: unknown;
    try {
      value = JSON.parse(raw);
    } catch {
      return;
    }
    if (typeof value !== "object" || value === null) return;
    const msg = value as Record<string, unknown>;
    if (msg.type === "challenge") {
      // Exactly one challenge per socket, only before anything was signed,
      // and only of the size the relay mints. Anything else closes the
      // socket unsigned (the close handler reconnects with backoff).
      const nonce = typeof msg.nonce === "string" ? fromBase64(msg.nonce) : undefined;
      if (this.handshake !== "awaiting-challenge" || !nonce || nonce.length !== CHALLENGE_LENGTH) {
        return this.refuse(ws);
      }
      this.handshake = "signing";
      void this.answerChallenge(ws, nonce);
      return;
    }
    if (msg.type === "authed") {
      // Only once our auth is on the wire, and only naming our own key (the
      // relay derives the id from the key it verified).
      if (this.handshake !== "awaiting-authed" || msg.id !== this.identity.id) return this.refuse(ws);
      this.handshake = "authed";
      this.backoffMs = MIN_BACKOFF_MS;
      this.events.onAuthed?.(msg.id);
      return;
    }
    // The relay sends `authed` before any pairing or presence frame;
    // anything earlier never reaches the app.
    if (this.handshake !== "authed") return this.refuse(ws);
    switch (msg.type) {
      case "paired":
        if (typeof msg.hostId === "string" && typeof msg.hostPublicKey === "string") {
          this.events.onPaired?.(msg.hostId, msg.hostPublicKey);
        }
        return;
      case "pair-denied":
        this.events.onPairDenied?.(typeof msg.reason === "string" ? msg.reason : "denied");
        return;
      case "online":
        if (typeof msg.hostId === "string") this.events.onOnline?.(msg.hostId);
        return;
      case "offline":
        if (typeof msg.hostId === "string" && typeof msg.lastSeen === "number") {
          this.events.onOffline?.(msg.hostId, msg.lastSeen);
        }
        return;
      case "refused":
        this.events.onRefused?.(typeof msg.reason === "string" ? msg.reason : "refused");
        return;
    }
  }

  /** Signs the one challenge this socket gets; `auth` goes out only if the socket is still current and still waiting for it. */
  private async answerChallenge(ws: WebSocket, nonce: Uint8Array): Promise<void> {
    try {
      const signature = await signNonce(this.identity.privateKey, nonce);
      if (ws !== this.ws || this.handshake !== "signing" || ws.readyState !== WebSocket.OPEN) return;
      ws.send(JSON.stringify({ type: "auth", publicKey: toBase64(this.identity.publicKeySPKI), signature: toBase64(signature) }));
      this.handshake = "awaiting-authed";
    } catch {
      // A failed signature or send ends this socket; the close handler
      // reconnects with backoff.
      if (ws === this.ws) this.refuse(ws);
    }
  }

  /** Refuses the current socket: nothing more on it is signed or delivered. */
  private refuse(ws: WebSocket): void {
    this.handshake = "closed";
    ws.close();
  }

  private send(obj: unknown): void {
    this.raw(JSON.stringify(obj));
  }

  private raw(data: string): void {
    if (this.ws && this.ws.readyState === WebSocket.OPEN) this.ws.send(data);
  }
}
