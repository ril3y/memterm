# Agent-to-agent messaging — design v2 (mailbox)

Founder ask (2026-11-29): agents running in memterm panes can talk to each other. v1 revised after Codex review: a **workspace mailbox**. memterm never writes a message into any pane's terminal.

## Trust unit

An **enrolled pane and the tools running in it**. memterm cannot tell which executable makes a request (an environment secret is inherited by every subprocess), so it does not try: permissions attach to the pane, not to "the agent".

## Commands

`memterm agent …` (dispatched before AppKit starts; the CLI reads its credential from the environment, never from argv):

| Command | Does |
|---|---|
| `list` | Enrolled panes in the caller's workspace: stable pane handle, sanitized label (tab name), agent kind if any, FR-61 state. |
| `send <handle> <message>` | Appends to the recipient's inbox. Returns a message id and `queued`. Idempotent per caller-supplied `--id` (retry dedupe). |
| `inbox [--wait S] [--peek]` | The caller's own messages, oldest first; reading marks them read unless `--peek`. `--wait` blocks up to S (max 600) for the next message. |
| `status <id>` | For a message the caller sent: `queued`, `read`, `expired` or `cancelled`. |
| `cancel <id>` | Cancels a queued message the caller sent. |

No screen or scrollback access in v1 (deferred; if added later it is a separate, per-target user enrollment with byte limits and current-session bounds).

## Enrollment and credentials

- Off by default: `[agents] messaging = false` (Settings › Agents). When off, the socket does not exist.
- When on, a pane is enrolled when its shell is **spawned** (new tab/split, restore, reopen): memterm injects `MEMTERM_AGENT_HANDLE` and `MEMTERM_AGENT_TOKEN` (128-bit random) into that shell's environment. Panes spawned before messaging was enabled are not enrolled; the Agents menu offers "New tab here with messaging" rather than mutating a running shell.
- Each token is bound to `(pane id, session generation)`. The generation changes on restore, reopen, process replacement (the pane's shell exits), workspace move and disable/re-enable; old tokens are revoked at once and their waits cancelled.
- Tokens never appear in argv, responses, logs, diagnostics or the journal.

## Transport

Unix socket `<state dir>/agent.sock`, mode 0600. One request per connection line; request size capped at 16 KB before JSON parsing; at most 32 concurrent connections and 16 concurrent waiters, beyond which requests are refused.

## Messages

- Body: UTF-8, max 4 KB, control characters other than newline/tab stripped.
- Sender is shown by a host-assigned handle plus a sanitized label; senders cannot set their own display name.
- Inbox per recipient: max 32 unread; messages expire after 1 hour.
- Scope: same workspace only (v1). Every dequeue re-checks that sender and recipient are still enrolled, in the same workspace and in their current generation.

## Notification (in memterm chrome only)

A mail badge with the unread count on the recipient's tab and workspace chip, and on the Agents list row. No PTY writes, no notification text containing message bodies. The recipient's agent learns of mail by calling `inbox --wait` (or the user tells it to check).

## Limits and kill switch

- Per sender→recipient pair: 1 message per 5 s and 60 per hour; global 300 per hour; a refusal names the limit.
- Agents menu › Pause Agent Messaging: closes the socket and existing connections, cancels waits, drops queued messages; no request is served after pause is acknowledged.

## Logging

A per-session activity log of message ids, handles, sizes and outcomes (never bodies or tokens), for the Timeline extension later.

## Acceptance cases (probe legs, each asserting the observable boundary)

- Send to a pane whose screen is an unrecognized dialog classified idle: **zero PTY bytes** written to it; message sits in its inbox.
- Recipient with a half-typed draft: draft untouched (zero PTY bytes).
- Recipient process replaced (shell exits, new shell in the same pane): old token refused; queued messages for the old generation cancelled.
- Credential inherited by a child process in an enrolled pane: works (documented trust unit), but a process in a non-enrolled pane with a copied token is refused once that pane's generation changes, and a token from another workspace is refused.
- Messaging off: socket absent; enabling later does not enroll existing shells.
- Pause during a `inbox --wait`: the wait returns cancelled; nothing is delivered after pause.
- Rate limit and size cap refusals; dedupe by `--id`.

## Placement

- MemtermCore: `AgentMailbox` (queues, generations, expiry, limits, scope checks), request/response codec with size caps — L1 tests.
- App: socket server owned next to AgentStatusController; env injection in `startShell`; badges via the existing activity surfaces.
- CLI front end in `main` before AppKit.

## Out of scope for v1

Writing into terminals; screen/scrollback read; cross-workspace; cross-machine; MCP form; spawning agents.

## Protocol semantics (from Codex sign-off, 2026-11-29 — implement and test explicitly)

- A copied live token acts as its issuing pane until that generation is revoked. Scope checks compare the token's issuing workspace to the target, on send and again on dequeue.
- Dedupe key: sender generation + request id. An identical retry returns the original result before any quota is charged; reuse of an id with a different body is refused. Status and dedupe records are retained for a bounded time (1 hour) and count.
- Inbox consumption is serialized with cancel and pause: two concurrent waiters can never claim the same unread message.
- If the socket closes before a reply, the CLI reports `unknown: connection closed` (exit 75) so a caller can retry with the same id.
- A shell moved to another workspace stays unenrolled until a new spawn.
