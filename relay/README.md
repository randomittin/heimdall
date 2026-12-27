# hmd relay

Cloudflare Workers + Durable Object relay for hmd's phone companion app (Wave 1,
`relay-service-core`). Design of record: `docs/superpowers/specs/2026-09-21-hmd-relay-design.md`
(§1 architecture, §2 protocol, §3 threat model) and
`docs/superpowers/specs/relay/INVARIANTS.md` (INV-1..30). This directory is a self-contained
package — its own `package.json`, `tsconfig.json`, `wrangler.toml`, and vitest config — and is
never imported by the rest of this repo.

## What it does

The relay is hmd's presence control plane: outbound-only from the laptop (Decision 7), a dumb
end-to-end-encrypted pipe between one laptop (`hmd`) and one or more paired phones, keyed by a
Durable Object per `session_id` (the single serialization point for that session's state).

- **hmd leg** (laptop, authenticated): `GET /session/:id/stream` — for frames the phone sent, in
  one of two transports chosen by the request alone: a hibernatable **WebSocket** when it carries
  `Upgrade: websocket` (one envelope per text message; the Durable Object can sleep while hmd is
  connected — see "The hmd leg as a WebSocket" below), otherwise the original long-lived
  chunked-HTTP response, one NDJSON-encoded envelope per line, plus a `keepalive` control frame
  every 20s of idleness (see "Stream lifetime" below). `POST /session/:id/frames` — send one
  envelope to the phone. Both require `Authorization: Bearer <relay_session_token>`.
- **phone leg** (WebSocket): `wss://.../session/:id/ws?pairing_code=<code>` for the first claim,
  or `?device_token=<token>` to reconnect after binding.
- **pairing**: `POST /pair/init` (unauthenticated) creates a session and returns a session id, a
  single-use pairing code (claimable for 6 minutes), and the hmd-side bearer token.
- **health**: `GET /health` (unauthenticated; `HEAD` too) answers `200 {"ok":true,"version":"<build>"}`
  from the Worker alone — it never reaches a Durable Object — and is what the deploy pipeline's
  canary check polls. `version` is `BUILD_ID`, the commit sha the pipeline injects with `wrangler
  deploy --var BUILD_ID:<sha>`, or `package.json`'s version when none was injected (local dev, a
  hand-run deploy). The body carries nothing about sessions, secrets or the host.

The relay stores and forwards **ciphertext only** for `state` / `command` / `ack` frames — it
never sees plaintext. `device_bound`, `session_ended` and `keepalive` are the three
relay-originated control frames; they carry plaintext (e.g. the freshly minted `device_token`)
because they are never sealed by either peer — the relay holds no session key and could not
seal them if it wanted to.

## Deploy

A merge to `main` that touches `relay/**` deploys itself. `.github/workflows/relay-deploy.yml` runs
relay-ci, ships the commit to the `hmd-relay-canary` Worker (`[env.canary]` in `wrangler.toml`: its
own Durable Object namespace and its own signing secret) and polls that Worker's `GET /health` until
it reports the commit's sha as `version`. Only then does it deploy the same commit to `hmd-relay` and
run the same check. If either check fails, that Worker is put back with `wrangler rollback` and the
pipeline stops, so a bad canary never reaches production. `workflow_dispatch` runs it by hand; from a
branch other than `main` it stops after the canary.

What the check proves is that the Worker answers and that the new build is the one serving. It does
not pair a phone or round-trip a frame, so a canary missing its `RELAY_SIGNING_SECRET` still passes.

One-time setup, in the repo's Settings, Environments: `relay-canary` and `relay-production` each need
the secret `CLOUDFLARE_API_TOKEN` and the variable `CLOUDFLARE_ACCOUNT_ID`, and each Worker needs its
own signing secret (below). The check polls `https://hmd-relay-canary.therishabh16.workers.dev` and
`https://hmd-relay.therishabh16.workers.dev`; an environment variable `RELAY_URL` overrides the base
URL. `bash scripts/health-check.sh <base-url> [expected-version]` is that same check, runnable by hand
against any relay.

By hand:

```
cd relay
npx wrangler login
npx wrangler secret put RELAY_SIGNING_SECRET                # production
npx wrangler secret put RELAY_SIGNING_SECRET --env canary   # canary
npx wrangler deploy                                         # production; --env canary for the canary
```

`RELAY_SIGNING_SECRET` HMAC-signs the **`device_token` only** — session id, role, expiry and the
bound device public key are baked into the signed payload. `relay_session_token` is *not* signed
with it: `generateSessionToken` (`src/pairing.ts`) is 32 raw random bytes compared
constant-time against the stored value, so hmd's bearer credential does not depend on this
secret at all. Generate the secret with any high-entropy random-string tool; it is never a
literal in this repo, only a Workers secret. Durable Objects require the Workers Paid plan
(~$5/mo) — the free plan cannot bind them.

**Rotation invalidates every outstanding `device_token`** (and nothing else — hmd's bearer
tokens survive, per the paragraph above). The token format carries no key id and
`verifyDeviceToken` accepts exactly one secret, so every paired phone must re-scan a QR after a
rotation. A key-id prefix plus an overlap window (`RELAY_SIGNING_SECRET_PREVIOUS`) would remove
that cliff; it is not implemented, so plan a rotation as a re-pair event.

## Local dev

```
cd relay
npx wrangler dev
```

`wrangler dev` reads local secrets from `relay/.dev.vars` (gitignored — set
`RELAY_SIGNING_SECRET=<any local value>` there; never commit a real one).

## Test

```
cd relay
npm test        # scripts/check-no-logged-urls.mjs, then vitest run
npm run typecheck
```

`npm test` runs a plain-Node grep guard first (`scripts/check-no-logged-urls.mjs`, INV-8: the
relay must never log a full request URL, since the phone-leg URL carries `pairing_code` /
`device_token` in its query string), then the vitest suite under
`@cloudflare/vitest-pool-workers` — a real `workerd` runtime, no Cloudflare account needed.

## HTTP / WS API for client tracks

### `POST /pair/init` — unauthenticated, throttled per source IP

Rate limit: **10 per 60s sliding window, keyed on `CF-Connecting-IP`**
(`PAIR_INIT_MAX_PER_WINDOW` / `PAIR_INIT_WINDOW_MS`, `src/pairing.ts`). The attempt that
crosses the bound gets `429` + `Retry-After: 60` + `{"retry_after_s": 60}`; the window is
sliding, so the caller is serving again 60s after its tenth accepted request. This is INV-5's
"bounded by mint + TTL + **throttle**" clause — the endpoint stays identity-free (no bearer, no
prior relationship, nothing asked of the caller but the IP the edge already routes on).

The counter lives in a Durable Object instance named `pair-init-throttle:<ip>` — the same
`SessionDO` class, a disjoint storage key (`pair_init_attempts`), never a session. A second DO
class would have needed a `[[migrations]]` entry on the deploy that ships this, which is not
worth the risk to a live paired session for a per-name counter. The bucket re-arms its own
purge alarm on every call, so an IP that stops calling reclaims its row one window later.

`CF-Connecting-IP` is set by Cloudflare's edge and cannot be spoofed (an inbound header of that
name is overwritten). Its absence means the request did not come through the edge — `wrangler
dev` or the vitest pool — and those share one `"unknown"` bucket and are throttled like any
other caller. Fail-closed on purpose: treating a missing header as "unlimited" would hand the
bypass to anyone who found a path to the Worker that skipped the edge. Tests therefore pass
their own `CF-Connecting-IP` per logical client (`test/worker.spec.ts`'s `pairInit` helper).

Not covered by this: `GET /session/<random-uuid>/ws` still instantiates a Durable Object per
distinct id before answering `404`, so a spray over random UUIDs is a DO-instantiation
amplifier with no storage write to show for it. Recorded as a known, accepted cost — bounding
it needs a KV/bloom of live session ids in the Worker, which is more machinery than the
exposure justifies while session ids are UUIDv4.

Response `200`:
```json
{
  "session_id": "<uuid>",
  "pairing_code": "<26-char base32, A-Z2-7>",
  "relay_session_token": "<base64url, opaque>",
  "exp": 1234567890
}
```
(`exp` = unix-seconds pairing code expiry, 360s out: `PAIRING_CODE_TTL_S`, `src/pairing.ts`. The
relay's own figure — nothing in the request can change it. It is longer than the ~5 minutes at which
hmd re-registers a session code, so that code is never unclaimable between renewals.)

### `GET /session/:id/stream` — hmd leg, requires `Authorization: Bearer <relay_session_token>`

- `200` — chunked body, one JSON `Envelope` (see below) per line (NDJSON), for frames the phone
  sent (`command` / `ack` / `state` — whatever the phone side emits), interleaved with
  `keepalive` control frames (see "Stream lifetime" below).
- `401` — missing or incorrect bearer (`{"error": "missing or invalid bearer token"}` while the
  session is active, or `{"error": "session ended"}` when the session record is `ended` and still in
  its 5-minute purge grace).
- `400` — malformed `:id` (not a UUID) — rejected before reaching the Durable Object.
- `404` — well-formed `:id` that was never initialized via `/pair/init`.

#### The hmd leg as a WebSocket (hibernatable)

`GET /session/:id/stream` with `Upgrade: websocket` — the same route, the same bearer, the same
`401`/`404` (ordinary JSON, never an upgrade) — is answered `101`, and the Durable Object accepts
the socket through the Hibernation API (`ctx.acceptWebSocket(server, ["hmd"])`). A request without
the header gets the NDJSON response above, unchanged: that is what every client that predates this
gets, and what an older relay answers an `Upgrade` request with (it ignores the header), so client
and relay can be deployed in either order. The wire is pinned in `contract/wire.json` (`stream_ws`).

- **One envelope per text message** — the bytes of an NDJSON line without its newline. The first
  message is the held `device_bound` if the phone claimed before hmd connected; then the phone's
  `command` frames. `session_ended` (INV-38) arrives as a message before the close. Never a
  `keepalive`.
- **No timer, nothing in memory.** No keepalive, no lifetime bound, no response body: nothing keeps
  the object resident, so it is evicted between events, and a frame arriving later (a phone
  command, hmd's `POST /frames`) wakes it and is still delivered. Which socket is newest and which
  session it belongs to are on the socket (`getWebSockets("hmd")`, `{ gen, sid }` on its
  attachment), never on the instance. Hibernatable sockets are re-delivered to the new generation
  after a deploy, so the 2026-09-25 orphaned-stream failure cannot happen on this transport.
- **Liveness is hmd's job.** hmd sends the text message `ping` and the runtime answers `pong`
  (`setWebSocketAutoResponse`) without waking the object. Any other message from hmd is ignored and
  logged `frame_rejected` (`leg: "hmd"`, `ws_message_unsupported`); one over `MAX_ENVELOPE_BYTES`
  closes the socket with `1009`.
- **Newest wins, across both transports.** A new hmd leg — WebSocket or NDJSON — ends the previous
  one: a socket with close code `4002` (`superseded`), a stream by closing it.
- **Ends.** `POST /revoke` closes the socket `4001` (`revoked`); a relay-ended session (pairing
  expiry, claim throttle, purge) sends the `session_ended` message, then closes `4001`.
- **Logs** (never a URL or token): `hmd_stream_open` `{transport: "ws" | "ndjson"}` on every open
  — what to count in `wrangler tail` to watch a rollout — and `hmd_socket_closed` /
  `hmd_socket_error`.

#### Stream lifetime (the NDJSON transport)

**Cloudflare closes a long-lived chunked response that carries no bytes.** Observed live on
2026-09-24 against the deployed relay: a stream opened at 08:33:53 with a phone bound and state
frames flowing, then sat idle and was closed server-side at 08:38:54 — 5m01s later. A relay
session is idle by nature (hmd sends `state` only on a digest change, INV-22), so this is the
steady state, not an edge case.

Three independent mitigations, because no two of them are sufficient:

1. **`keepalive`** — while hmd's stream has written nothing for `KEEPALIVE_INTERVAL_MS`
   (`src/session.ts`, 20s), the relay writes one plaintext control frame:
   ```json
   {"v":1,"session_id":"<uuid>","seq":0,"sender":"relay","type":"keepalive","nonce":null,"ciphertext":null,"payload":{"ts":1758700000}}
   ```
   `payload.ts` is the relay's clock in unix-seconds, informational only — no client should
   trust it, compare it against its own clock, or act on it. The frame carries no session state
   and **a reader may skip it entirely**; it exists so the response is never idle long enough to
   be cut. The timer is idle-based, not periodic: any real frame written to the stream resets
   it, so a busy stream never pays for a keepalive it does not need. `keepalive` is
   relay-originated only — `isEnvelope` (`src/types.ts`) deliberately does **not** accept one
   inbound on `POST /frames` or on the phone's socket.
   The interval is overridable with an optional `RELAY_KEEPALIVE_MS` binding (milliseconds).
   Nothing declares it in `wrangler.toml`, so production and `wrangler dev` run on the 20s
   default; only `vitest.config.ts` binds it, at 1s, because the Workers runtime offers no hook
   to advance its own timers from a test.

2. **hmd reconnects.** If the stream is cut anyway — a hard platform cap, a Durable Object
   eviction, a closed laptop lid — hmd is expected to reopen `GET /stream` with the *same*
   bearer and exponential backoff. **Losing hmd's stream never ends the session.** The DO does
   not set `status: "ended"`, does not send `session_ended`, and does not touch the phone's
   WebSocket; the phone stays bound and connected throughout, and the spent `pairing_code` stays
   spent (a re-claim is still `410`). Only `POST /revoke` — or pairing expiry *before* a bind —
   ends a session. A reconnect supersedes any still-open previous stream, which the DO closes so
   it cannot leak.

   A phone frame sent while hmd is away is **dropped, not buffered** — the same fire-once
   semantics `POST /frames` reports as `delivered: false` when the phone is absent (see the
   buffering deviation below). The phone's own missing `ack` is what surfaces it (INV-28); the
   relay adds no retry path. The one exception remains the single `device_bound` control frame,
   which is parked until hmd's stream opens.

   **hmd must reconnect on silence too, not only on close** — and the keepalive above is what
   makes that decidable. `hmdStreamController` is in-memory state that no storage can hold, so a
   Durable Object restart (any deploy, any eviction) destroys it; the chunked response to hmd can
   stay open at the client regardless, carrying nothing. A client that only reacts to a *closed*
   stream then waits forever, never reopens `GET /stream`, and the restarted Durable Object never
   gets a controller back — so `webSocketMessage` drops every phone `command` from then on while
   `POST /frames` keeps delivering hmd→phone perfectly, since that direction re-derives the
   device socket from `getWebSockets` on every call. Confirmed live 2026-09-24 after redeploying
   `8a6e821e` over a 2.5h-old session: state flowed to the phone the whole time and every
   phone→hmd send timed out. The keepalive created this trap as much as it mitigates the idle
   cut — before it, Cloudflare's ~5-minute cut forced the reconnect that healed an orphaned
   stream by accident. `fake-hmd.mjs` bounds stream silence at three missed keepalives
   (`STREAM_IDLE_TIMEOUT_MS`); `docs/HANDOFF-TO-HEIMDALL-relay.md`'s "Stream lifetime" rule 5 is
   the contract hmd implements against.

3. **Every stream carries its own deadline** (`MAX_STREAM_LIFETIME_MS`, `src/session.ts`, 10
   minutes), because mitigation 2 has a blind spot that mitigation 1 opens.

   Measured live on 2026-09-25, on a session orphaned by the `e7025229` deploy: the orphaned
   stream was **not** carrying nothing. It was still being written to — the socket took 191
   bytes with zero bytes out over a 15s window, which is one `keepalive` line (163B) plus
   chunked framing and one TLS record, and its `Recv-Q` stayed at 0. hmd's client had emitted
   **zero** `stream_drop` in 80 minutes. A deploy rolls the Durable Object to a new generation,
   and hibernatable device sockets are re-delivered to that new one — so `POST /frames` keeps
   answering `delivered: true` — while hmd's in-flight response stays pinned to the OLD
   generation, whose `keepaliveTimer` is still running in its isolate. A silence bound cannot
   fire on a stream that is not silent, so `HMD_RELAY_STREAM_IDLE_S` never tripped and hmd never
   reconnected, while the generation actually holding the phone dropped every `command` as
   `no_hmd_stream_connected`.

   Nothing outside that orphaned isolate can close the response: the controller is in its
   memory, not in storage, and the live generation has no handle to it. So the stream ends
   itself. hmd already treats a closed stream as routine (mitigation 2), which lands it on the
   live generation; the cost is one reconnect (~2s, hmd's `BACKOFF_BASE_MS`) per stream per 10
   minutes, and the bound on a post-deploy phone→hmd outage becomes the lifetime rather than
   unbounded. Emits `stream_lifetime_expired`. Overridable with an optional
   `RELAY_STREAM_MAX_LIFETIME_MS` binding on the same terms as `RELAY_KEEPALIVE_MS` above
   (vitest binds it at 8s; nothing declares it in `wrangler.toml`).

   `relay/scripts/fake-hmd.mjs` implements exactly this contract and is the reference for
   `bin/heimdall-relay-client` (see `docs/HANDOFF-TO-HEIMDALL-relay.md`'s "Stream lifetime").

### `POST /session/:id/frames` — hmd leg, requires the same bearer

Body: one `Envelope` (JSON). Response `200 {"ok": true, "delivered": <bool>}` — `delivered:
false` (not an error) when no phone is currently connected; the frame is not buffered or
retried.

**Only hmd-originated frames are accepted here**: `sender: "hmd"` and `type` of `state` or
`ack` (`isHmdFrame`, `src/types.ts`). The bearer token authorises the holder to speak *as hmd*
and nothing more — a `sender:"relay"` `device_bound`/`session_ended`, or a `sender:"device"`
frame, is `400`, never forwarded to the phone. Symmetric to the phone leg's gate below.

- `413` — envelope exceeds 1 MiB.
- `400` — invalid JSON, or an envelope that is not an hmd-originated frame.
- `401` / `404` — same as `/stream`.

One residue, disclosed: the size check reads `Content-Length` first and only then measures the
decoded body, so a chunked POST with no `Content-Length` is fully buffered in the Durable Object
before it can be measured. Streaming-and-counting, or refusing a body with no `Content-Length`,
would close that — both change what a legitimate hmd client must send, so neither ships here
without a coordinated contract change.

### `GET /session/:id/ws?pairing_code=<code>` or `?device_token=<token>` — phone leg

Must be a real WebSocket upgrade (`Upgrade: websocket`) over an effectively-`wss` connection —
`400` if the `Upgrade` header is missing, or if `X-Forwarded-Proto: http` /
`cf-visitor: {"scheme":"http"}` signal a plaintext hop in front of the Worker. A `pairing_code`
claim requires `&device_pubkey=<base64url, 32 bytes>` in the query string.

#### `device_token` is bound to the device's public key

A `device_token` minted on a `pairing_code` claim carries that claim's `device_pubkey` inside
its HMAC-signed payload. **A reconnect must present the same `&device_pubkey=` value**, and the
relay compares the two constant-time; a mismatch or an omission is `401`. Before this, the
token was bound to nothing but `session_id`: a copy exfiltrated from a device backup, a rooted
handset, or the relay's own memory was a 30-day bearer credential, and presenting it opened a
higher-generation socket that *evicted the real phone* on the next `POST /frames`. It is now
useless to a holder who cannot also present the bound key.

> **DEPRECATED — pubkey-less `device_token`s.** Tokens minted *before* this change carry no
> `device_pubkey` claim. They keep working, unbound, with or without a `&device_pubkey=` param,
> **until their own `exp`** — at most `DEVICE_TOKEN_TTL_S` (30 days) after the deploy that
> shipped this. The tolerance is mandatory, not cosmetic: a phone paired beforehand has no way
> to obtain a bound token except a physical re-scan of a QR nobody is standing in front of.
> Once the last such token has expired, the `boundPubkey === undefined` branch in
> `verifyDeviceToken` (`src/pairing.ts`) can be deleted and the claim made required.

Note what this does *not* add: there is still no per-device revocation. `POST /revoke` is
session-wide (INV-29's `{device_pubkey_fp}` parameter remains unimplemented), and the token
carries no `jti`, so revoking one device means ending the session.

- `101` — upgraded; the first frame sent on the socket is always `device_bound`
  (`{"type": "device_bound", "sender": "relay", "payload": {"device_token": "...", "exp":
  1234567890}}`, plaintext, relay-originated). On a fresh `pairing_code` claim only, the relay
  also writes a second `device_bound` frame — differently shaped — into hmd's `GET /stream`:
  `{"type": "device_bound", "sender": "relay", "payload": {"device_pubkey": "<echoed back
  exactly as sent>", "bound_at": 1234567890}}`. `device_pubkey` here is still base64url,
  unpadded — the same alphabet as the `&device_pubkey=` query param above, never re-encoded to
  standard/padded base64; a consumer that decodes it as standard base64 only will fail key
  derivation on every real device (found live 2026-09-24 against a real heimdall client — see
  `docs/HANDBACK-FROM-HEIMDALL-relay-client-fixes.md` item 6). This lets hmd derive the session
  key without the phone ever sending its pubkey through an encrypted frame. Buffered (at most
  this one control frame, per session) if hmd's stream isn't open yet, and flushed as the first
  line the moment it connects. The buffer is Durable Object **storage**, not memory: nothing keeps
  the object resident while hmd is away, and a frame held only on the instance was lost when the
  object was evicted before hmd reconnected (hmd then never derived the session key).
- **A bind supersedes the previous device socket.** Every accepted upgrade (claim *or*
  `device_token` reconnect) first closes whatever device socket the session already had, with
  close code **`4002` / `"superseded"`** — deliberately distinct from `/revoke`'s `4001`, since
  the session is still very much alive and the client should go on reconnecting. One session,
  one live device socket, newest wins. This is the phone leg's counterpart to `GET /stream`'s
  long-standing "a reconnect closes the stream it replaces".

  Why it matters: a phone that loses Wi-Fi sends no close frame and no TCP reset, so this relay
  keeps its socket for as long as Cloudflare's own timeout takes (minutes), while the phone
  notices in seconds and reconnects. Without superseding, the session accumulated two device
  sockets and `POST /frames` delivered to the *older* one — the dead one — answering
  `delivered: true` for every frame. Reproduced live on 2026-09-24 against the deployed relay:
  the reconnected socket sat open and silent for 22s while `state` seq 3-7 went to the socket
  the dropped Wi-Fi session had left behind. Covered by `test/worker.spec.ts`'s "device socket
  supersede (reconnect after a network drop)" suite.
- `400` — `device_pubkey` is missing, or doesn't decode to exactly 32 bytes (`pairing_code`
  claim only).
- `401` — `pairing_code` doesn't match. A `device_token` that is invalid, expired, or pubkey-bound
  with a `device_pubkey` that is absent or does not match is no longer a `401`: it is a `101`
  that closes `4003` / `"invalid-token"` ("A refused upgrade says why", below).
- `410` — pairing code already claimed, or expired. A `device_token` reconnect to an ended
  session is no longer a `410` either: it is a `101` that closes `4001` / `"ended"`.
- `429` + `Retry-After: 60` — more than 10 claim attempts against one session within 60s. On
  this leg the status is not observable to a React Native client (see INV-25 under
  "Deviations"); it is reported honestly for any other caller.

#### What the relay accepts *on* the socket

Every message is gated four ways before a byte reaches hmd's stream:

1. **Size (INV-16, both legs).** A message over `MAX_ENVELOPE_BYTES` (1 MiB) is never parsed;
   the socket is closed with **`1009`** ("message too big") and the frame logged as
   `frame_rejected` / `envelope_exceeds_size_cap`. Until this, the cap existed only on `POST
   /frames`, and Cloudflare's own ~1 MiB WebSocket limit was the sole thing standing between a
   phone and the relay here.
2. **Provenance.** Only `sender: "device"` with `type: "command"` is forwarded (`isDeviceFrame`,
   `src/types.ts`). Anything else — `sender:"relay"`, `device_bound`, `session_ended`,
   `keepalive`, `peer`, `state`, `ack`, `sender:"hmd"` — is dropped and logged, never forwarded. This is
   the single most important gate in the file: hmd re-derives its session key from *any*
   `device_bound` it reads off its stream, so forwarding a phone-sent one rebound the session to
   the sender's own X25519 key — a full end-to-end break by a party holding no credential at all.
3. **Session state (INV-9/INV-10).** The record is re-read *per frame*, not cached as "this
   connection was trusted at upgrade". A session that is not `bound` drops the frame and closes
   the socket with **`4001`**. This is what makes revocation immediate even when `handleRevoke`'s
   `close()` throws (its `catch` swallows one) or races a hibernated socket.
4. **Token expiry.** The admitting token's `exp` is stamped onto the socket's hibernation
   attachment and checked per frame; past it, the frame is dropped and the socket closed with
   **`4003`** ("device token expired"). Without this a phone that never dropped kept a 30-day
   credential working indefinitely. A socket accepted before this field existed carries no
   `token_exp` and is served until it drops — the relay has no honest expiry to apply to it.

Close codes on this leg: `1009` oversize, `4001` session ended/revoked (and, on a refused upgrade,
`gone`), `4002` superseded, `4003` device token expired (and, on a refused upgrade,
`invalid-token`). `1009` and `4002` mean "reconnect" to the app; `4001` means the pairing is over.

#### A refused upgrade says why (101, then close)

React Native does not expose the HTTP status of a refused WebSocket handshake: a `404`, a `401`,
a `410` and a dead network all reach the app as an error with no relay close code, and the app
took every one for an ordinary drop and retried a restarted laptop session's dead pairing for
ever (hmdapp's `docs/HANDOFF-TO-HEIMDALL-session-restart-repair.md`, item 1). So the relay
refuses a phone upgrade the way a client can read: it answers `101` and closes the socket at
once, with no message first, with a close code and a reason (`contract/wire.json`,
`phone.refused_upgrade`; `test/refused-upgrade.spec.ts`):

| the relay found | close | reason | told to | replaces |
|---|---|---|---|---|
| no session record (purged, or never issued) | `4001` | `gone` | anyone, whatever it presents | `404 session not found` |
| a `device_token` that does not verify for this session and key | `4003` | `invalid-token` | anyone | `401 invalid device token` |
| a token that verifies, on an ended session | `4001` | `ended` | only the holder of that token | `410 session ended` |

The order of the checks is the leak check. `gone` and `invalid-token` say what the `404` and
`401` already said, to the same callers, so they add nothing a caller could not learn before, and
session ids are `crypto.randomUUID()` (122 random bits), so existence is not enumerable. `ended`
stays behind the token check, as the `410` was: a stranger holding only a session id gets
`invalid-token` for a live and for an ended session alike. Every other refusal is still a plain
HTTP status: a missing `Upgrade` header, plaintext `ws`, both or neither credential (`400`), and
every `pairing_code` claim refusal on an existing session (`400`/`401`/`410`/`429`); a
`pairing_code` claim on a session with no record is `gone` like any other upgrade. Only the reason
word is logged (`upgrade_refused`), never a credential; the edge's own request log now shows these
refusals as `101`.

A credential-free `GET /session/:id/status` was considered and deliberately not added: it would
hand anyone who holds an old session id (a screenshotted QR, a log line) a lifecycle and
laptop-presence oracle for as long as the session lives, and the closes above plus the `peer`
frame below already tell a connecting phone everything that route would.

#### Presence: the `peer` frame

A bound session whose hmd client died without revoking (a reboot) stays bound for 30 days, keeps
accepting phone sockets and replays hmd's last `state`, which a phone would render as live. So the
relay tells the phone whether hmd is attached, in a plaintext, relay-originated `peer` control
frame (`contract/wire.json`, `phone.peer`; `test/presence.spec.ts`):

```json
{"v":1,"session_id":"<uuid>","seq":0,"sender":"relay","type":"peer","nonce":null,"ciphertext":null,"payload":{"hmd_online":true}}
```

It is sent (a) as the **last** thing an accepted phone socket carries, after `device_bound`,
`key_reveal` and the replayed `state`, so the order a phone has always seen is unchanged, and (b)
to every open phone socket at every hmd attach and detach: either transport of `GET /stream`
opening, an NDJSON stream ending, hmd's WebSocket closing or erroring with no revoke (also while
the Durable Object is hibernated), or the relay closing it (oversize). It is level-triggered: a
repeat is harmless and a client keeps the last one, and a superseding hmd socket is one attach,
never a detach. Nothing is sent once a session is over (`session_ended`, then the close).
`hmd_online` is the relay's view of hmd's socket: a laptop that dies without a close frame reads
online until the edge notices the dead connection (minutes), because a relay timer to find out
sooner would keep the object awake. Neither leg can originate a `peer` (`isDeviceFrame` and
`isHmdFrame` refuse it), and a client that does not know the type drops it (`decodeRelayFrame`).

### `POST /session/:id/revoke` — hmd leg, requires the same bearer

Response `200 {"ok": true}`. Closes the bound device's WebSocket with close code `4001` and
turns any further `pairing_code` claim into `410`. Arms the purge alarm below at a 5-minute
grace.

## Pair by session code

A phone can pair by typing only the 5-character session code hmd already shows (statusline,
`/api/state`), instead of scanning the QR. The code is **not a secret**: the relay releases a
pending pairing for code `X` only to a phone whose relay-verified GitHub numeric id equals the id
of the laptop that opened the window, so the code just selects among the user's own open windows.
The QR is untouched and stays the fallback in every failure path. Design of record: hmdapp
`docs/superpowers/specs/2026-10-05-pair-by-session-code.md` (it wins over this section). The wire is
`contract/code-pair.json` (every status row of the four endpoints, the check order of each, the
`key_reveal` frame, hmd's `device_bound` payload, the Ed25519 proof-of-possession message, and
known-answer vectors for the commitment, the SAS and the PoP); `test/code-pair.spec.ts` drives the
real Worker and Durable Objects with it and fails if a row of it is never asserted.

| Route | Who | What |
|---|---|---|
| `POST /identity/github` | phone, once per 30 days | The device-flow token is checked against **our** GitHub App (`POST /applications/{client_id}/token`), deleted at GitHub (`DELETE` the same), and replaced by a `gh_assertion` bound to the phone's Ed25519 install key. 10/min per IP. |
| `POST /session/:id/code` | hmd, the session's bearer | Registers a window: the code, the laptop's `gh auth token` (one `GET /user`, forwarded once, never stored) and hmd's commitment to its X25519 key; or a `laptop_grant` and `roster` in the token's place (Account sync, below). 6/min per session. `409` if another live session of the same GitHub user holds the code. |
| `POST /pair/code` | phone | Assertion + Ed25519 signature over `hmd-pair-code-v1\n<code>\n<ts>` -> `{session_id, pairing_code, hmd_commit, exp}`; the phone then claims over the existing socket. 20/min per IP, 10/min per GitHub id, 10 consecutive 404s lock the id out for 600 s. |
| `POST /identity/github/revoke` | laptop | `not_before = now` for that GitHub id: every assertion minted before it is dead. Shares the sign-in route's per-IP bucket. |

hmd's `device_bound` now carries `via: "code" | "qr" | "account"` (and, except for `qr`, the phone's
`device_label` and the `gh_login` its assertion proved; a listed session also sends `gh_id` and `install_fp`). On `code`, hmd POSTs one plaintext `key_reveal`
(`{hmd_pubkey, nonce}`) through `POST /frames`; the relay forwards it, replays it first to a phone
that reconnects, and refuses a second. The phone checks it against the commitment it was given
before the key was known; both screens show a 6-digit SAS and the laptop user approves it.
`via` is **the relay's word**: a client that wants the SAS to defend against a malicious relay
should key its approval on having registered a window, not on `via`.

**Config.** `GITHUB_CLIENT_ID` is a `[vars]` entry in `wrangler.toml` (the project's public GitHub
App client id, `Iv23liawqpKieqqpgIPj`; the canary restates it); `GITHUB_CLIENT_SECRET` and
`RELAY_IDENTITY_SECRET` are Workers secrets, set per Worker (`npx wrangler secret put <NAME>`, and
`--env canary`). Any one unset or empty and all four routes answer `503 code pairing disabled` before
they touch a Durable Object or GitHub; the QR flow does not look. The hosted relay origin is
`https://hmd-relay.therishabh16.workers.dev`. Every GitHub call goes through one function
(`src/github.ts`): 5 s timeout, `User-Agent: hmd-relay`, no redirect followed, and
`GITHUB_API_BASE` (unset outside the test suite) as the only seam for its API calls (`GITHUB_WEB_BASE` is
the same seam for the browser sign-in's web side, below). Rotating `RELAY_IDENTITY_SECRET`
invalidates every assertion, like `RELAY_SIGNING_SECRET` does device tokens: every phone signs in
again.

**Where it lives.** A GitHub id's open windows are one `code-index:<gh_id>` instance of the same
`SessionDO` class every throttle bucket already uses (no new class, no migration): its
`{codes, not_before, miss_streak, attempts}` is `src/code-index.ts`, and a code is only ever looked
up inside the verified caller's own index. The window itself (`code_window`) is on the session
record, and the release is the session's decision, not the index's: the index entry is a hint that is
re-checked behind it. The new internal handlers (`code-release`, `index-*`, `bucket`) are not in
`PUBLIC_SESSION_SUBPATHS`; only `code` is.

### INV-39..INV-44

| | Invariant | Held by |
|---|---|---|
| **INV-39** | The relay never persists a GitHub token. The laptop's is used for exactly one GitHub call (`GET /user`) per request; the phone's for exactly two (check, then delete at GitHub after the check succeeded), and no assertion is minted for a token whose deletion did not confirm. No token, assertion, signature, `pairing_code` or GitHub id is logged. | `src/github.ts`; `code-pair.spec.ts` "INV-39" (every Durable Object's storage and every log line scanned after a whole pairing) |
| **INV-40** | A code window is released at most once, only to an assertion whose `gh_id` equals the window's `owner_gh_id`, only while its session is `pending` and before `pair_exp`. | `SessionDO.handleCodeRelease`; "INV-40, at the session" (the session's own checks, reached directly, so the index in front cannot hide a missing one) and the race test |
| **INV-41** | `owner_gh_id`, `code`, `gh_login` and `device_label` are cleared from the session's record at bind, revoke, end and purge; an index entry is deleted at release or clear, replaced at renewal, and expires with its window. A GitHub id's index keeps nothing but its revoke `not_before` once its windows and counters have lapsed, and that only for the 30 days of the assertions it kills. | `handlePairingCodeClaim`, `handleRevoke`, `endUnboundSession`, `alarm`; "INV-41" |
| **INV-42** | `/pair/code` answers `404` identically (status, body, headers) for an unknown, a foreign, an expired, a non-pending and an already-released code. | the namespacing, and `handleIndexResolve`'s one `noWindow()`; "no window" compares whole responses |
| **INV-43** | An assertion is honoured only with a valid Ed25519 signature by its `install_pubkey` over the request's code and a timestamp within 60 s. | `handlePairCode`, `verifyInstallSignature`; "proof of possession (INV-43)" |
| **INV-44** | `key_reveal` is the only hmd->phone frame type that carries a plaintext payload; hmd may post at most one per session, only once the session is bound, and a phone cannot originate one. | `isHmdFrame`/`isKeyReveal`, `handleKeyReveal`; "key_reveal (INV-44)" |

One caveat to INV-41, disclosed rather than hidden: the `device_bound` the relay writes to hmd names
the phone's `device_label` and `gh_login`, and if hmd's stream is not open at the bind the relay
holds that frame (`pending_hmd_control_frame`, as it always has) until hmd connects. Delivery
deletes it, so the labels leave storage when hmd takes the frame -- seconds, in practice -- but an
hmd that never comes back leaves them until the session is purged. The session record itself is
clean from the bind.

Refinements the spec leaves open, decided here and in the contract: a bad assertion of any kind
(forged, malformed, past `exp`) is `identity expired`; a check-token `401`/`403` is the relay's
own credentials being refused, so `502` and a `github_error` line, never a verdict on the user's
token; `not_before` honours an assertion minted at or after it (`iat >= not_before`); the lockout
counts consecutive misses within 600 s and is judged by the newest of them; request bodies on these
routes are capped at 4 KiB and read as a stream.

## Account sync: GitHub auto-login

A phone signed in to the same GitHub account as a laptop lists that laptop's sessions and connects
with nothing typed. Design: `../docs/superpowers/specs/2026-12-26-github-auto-login.md`; wire:
`contract/account-sessions.json` (it wins over this section); scenarios R1-R10: `test/account.spec.ts`.

| Route | Who | What |
|---|---|---|
| `POST /identity/github/laptop` | laptop | `{gh_token, laptop_id}`: one `GET /user`, the token neither stored nor logged; answers a 30-day `laptop_grant`, which is never a phone pass (nor a pass a grant). Shares the sign-in route's per-IP bucket. |
| `POST /session/:id/code` | hmd, the session's bearer | `laptop_grant` + `roster` (`slot`, `repo_ref`, `deny_installs`) in place of `gh_token` lists the session under the grant's GitHub id. |
| `POST /account/sessions` | phone | Assertion + Ed25519 signature over `hmd-account-list-v1\n<ts>` -> the account's listed sessions (`open` or `yours`), each with `online`. |
| `POST /account/claim` | phone | Signature over `hmd-account-claim-v1\n<session_id>\n<ts>` -> a `pairing_code` for this install, live 60 s; then the ordinary socket. |
| `POST /session/:id/leave` | the bound phone | `Authorization: Bearer <device_token>`: ends the session and tells hmd `device_left`. |

- **Kill switch**: `ACCOUNT_SYNC` in `[vars]`; only `"1"` is on. Off, the grant, list, claim and grant
  registration answer `503 account sync disabled` and a listed session releases nothing. Code and QR
  pairing are unaffected. It needs the same three settings as pairing by code.
- **A listed session** takes no QR code, only a live reservation. It is not reclaimed at `pair_exp`: it
  ends `pairing-expired` once hmd has been away 900 s. `online` means hmd's stream is open or its
  WebSocket was heard from within 90 s.
- **Full roster** (32 per account): the registration is an ordinary code window (`account: false`,
  `exp` the pairing window's) that still carries the deny list and the grant's revocation.
- **Deny list** (`deny_installs`, at most 16 `install_fp`s, each the base64url SHA-256 of an install
  public key): those phones see nothing, claim nothing and cannot type the code. It cannot apply to the
  QR, which names no phone. A later `gh_token` registration carries no list.
- **Revocation**: `POST /identity/github/revoke` kills grants as well as passes. A listed session ends
  at the next list, claim or typed code that finds its grant revoked. A code already released from a grant
  registration (listed or not) is refused at connect once the grant or the pass is revoked. State that
  cannot be read grants nothing (`503 account sync unavailable`).
- **Isolation**: the account routes read only the caller's own `code-index:<gh_id>`; a session that is
  not this caller's to claim is the one `404 no such session`.
- **Limits**: 120/min per IP, 60 lists and 30 claims a minute per account, one live reservation per session.

## GitHub sign-in through the browser

The phone signs in to GitHub with the standard OAuth web flow (authorization code + PKCE) in its
system browser; GitHub's device flow stays as the automatic fallback and as a choice in the app's
Profile. GitHub needs the client secret for the code exchange and only this relay holds it
(`GITHUB_CLIENT_SECRET`), so the relay brokers the flow: the phone never sees a GitHub token, and
**no route returns one**. What the phone gets is the same `gh_assertion` `POST /identity/github`
mints (one shared function, `mintSignIn` in `src/code-pair.ts`), bound to the same install key, so
the phone's sign-in store, the login gate and `/pair/code` are unchanged. Design of record: hmdapp
`docs/HANDOFF-TO-HEIMDALL-github-oauth.md` (it wins over this section). The wire is
`contract/github-oauth.json` (every response row, each route's check order, the two records, the
fixed pages); `test/github-oauth.spec.ts` drives the real Worker and Durable Objects with it, carries
the handoff's 30 acceptance items as `[n]`-named cases, and fails if a row of it is never asserted.

| Route | Who | What |
|---|---|---|
| `GET /identity/github/oauth` | the app | Capability probe: `200 {"v":1}`. No storage, no GitHub call, no throttle bucket. |
| `GET /identity/github/oauth/start` | the phone's browser | Query `state`, `code_challenge`, `code_challenge_method=S256` and `install_pubkey`, each present exactly once; `state`, `code_challenge` and `install_pubkey` are 43 characters of unpadded base64url (32 bytes). Anything else: a fixed `400` page that echoes nothing, before the bucket and the store. 10/min per IP (over: a redirect to the app, `error=temporarily_unavailable&retry_after_s=60`). Stores `oauth-state:<relay_state>` for 600 s and answers `302` to GitHub's authorize URL (`client_id`, `redirect_uri`, `state=<relay_state>`, `prompt=select_account`; no scope). |
| `GET /identity/github/oauth/callback` | GitHub, through the person's browser | `code` and `state`, or `error` and `state`. 10/min per IP (over: a `429` page). Takes the state record, exchanges the code with the client secret, has GitHub check the token and **delete it**, stores `oauth-handoff:<hc>` for 60 s and answers `302` to `hmdapp://auth/github?hc=..&state=..`. Before the record is read the only answers are fixed pages (`400` not valid, `400` expired or already used); after it, every ending is a redirect to the app carrying its state, with `error=access_denied`, `invalid_request` or `server_error`. |
| `POST /identity/github/oauth/redeem` | the app | `{hc, code_verifier}`, the verifier 43 to 128 characters of `[A-Za-z0-9._~-]`. 20/min per IP. Takes the handoff, which this attempt spends whatever follows, checks `base64url(SHA-256(verifier))` against the stored challenge in constant time and mints the pass: `200 {gh_assertion, gh_id, gh_login, exp}`, the body of `POST /identity/github`. `410` for an expired, used or unknown handoff; `400` for a malformed request or a wrong verifier. |

Every answer of the four carries `Cache-Control: no-store` and `Referrer-Policy: no-referrer`.

**Enablement.** The routes exist when and only when code pairing's three values are set (above)
AND the `[vars]` entry `GITHUB_OAUTH_WEB` is exactly the string `"1"`. Off, all four answer what a
relay that never had them answers: the Worker's `404 {"error":"not found"}`, for any method, never a
`503`; the app reads a 404 on the probe as "browser sign-in is not offered" and uses the device
flow. The flag is per Worker and ships `"0"` in both `[vars]` and `[env.canary.vars]` of
`wrangler.toml`: the GitHub App's Callback URL has to be registered before the first browser
sign-in can work, and a relay that answered the probe before then would offer a button that fails
at GitHub.

**Records.** The pending sign-in and the handoff are one Durable Object instance each, named by
their key, of the same `SessionDO` class every throttle bucket and `code-index:<gh_id>` already use
(no new class, no migration). `oauth-state:<relay_state>` holds `{app_state, challenge,
install_pubkey, exp}` and `oauth-handoff:<hc>` holds `{gh_id, gh_login, install_pubkey, challenge,
exp}`, under the storage key `oauth_record`, `exp` in epoch seconds. The internal handlers
`/oauth-put` and `/oauth-take` are not in `PUBLIC_SESSION_SUBPATHS`. A take reads and deletes in
one Durable Object request with no network await between, so two racing takes cannot both win;
`exp` is checked on every read, never left to the alarm; a miss writes nothing. A record is spent
by its first use whatever that use ends in: a callback that ends in an error has consumed its
state, and a redeem with the wrong verifier has burned its handoff, so a wrong guess cannot be
followed by a right one. The handoff holds identity facts and nothing signed: the pass is minted
at redeem, so no credential sits in storage.

**Secrets and logging.** The client secret appears only in the body of the request to GitHub's
token endpoint. The access token (and a refresh token, if the App issues expiring user tokens; it
is never read) lives in local variables of the one callback request: it is checked and deleted at
GitHub (`consumePhoneToken`, unchanged) before anything is stored, and no route returns it. A token,
the `code`, the client secret, either state, `hc`, the verifier, the challenge, the install key and
the pass are never logged and never part of an error. The only log lines added are `oauth_start`,
`oauth_callback` and `oauth_redeem`, each `{session_id: "none", outcome}` with `outcome` one of
`ok`, `denied`, `exchange_failed`, `throttled`, `expired`, `rejected` and nothing from the request.
A failed exchange also adds one `github_error` line (call `exchange`, a kind and a status); the kind
is `client_credentials` or `redirect_uri` when GitHub's error says so, which is what a wrong client
secret or an unregistered Callback URL looks like in the tail, and `error` for any other.
`scripts/check-no-logged-urls.mjs` covers the new module like the rest.

**Rollout and operator steps.**

1. Deploy with `GITHUB_OAUTH_WEB` at `"0"`, as shipped: the app keeps using the device flow and its
   Profile says why.
2. In the GitHub App's settings, General, Callback URL: add `<relay origin>/identity/github/oauth/callback`
   for the production Worker and for the canary Worker (each is its own origin, and a GitHub App
   accepts several). Keep "Enable Device Flow" on: it is the fallback.
3. No new secret: `GITHUB_CLIENT_SECRET` and `RELAY_IDENTITY_SECRET` are the ones already set.
   Change `GITHUB_OAUTH_WEB` to `"1"` in `[vars]` (and `[env.canary.vars]`) of `wrangler.toml` and deploy.
4. Check: `curl -s <relay>/identity/github/oauth` prints `{"v":1}`, and the `start` URL with valid
   parameters answers `302` with a `Location` on `github.com/login/oauth/authorize`.
5. The app picks the capability up within 10 minutes or at its next launch. Then sign in from a
   phone on that Worker: the Browser method, then the Code method, then decline at GitHub, then
   close the browser early.

**Test seams.** `GITHUB_WEB_BASE` (default `https://github.com`, unset outside the test suite) is
the origin of the authorize redirect and the token exchange, beside `GITHUB_API_BASE`. The suite
binds both to origins its fake GitHub answers (`test/github-oauth-helpers.ts`'s `FakeGitHubWeb` in
front of `test/code-pair-helpers.ts`'s `FakeGitHub`), binds `GITHUB_OAUTH_WEB` to `"1"`, and gives
the specs that need the routes off an env of their own.

## Storage reclamation (purge schedule)

`SessionDO` used to write its record and delete it on no path at all — not on revoke, not on
pairing expiry — so every `/pair/init` left a persistent row behind forever. A Durable Object
alarm now reclaims storage, re-deriving the deadline from the record on every pass rather than
trusting whenever the alarm happened to be set:

| Session state | Reclaimed at |
|---|---|
| `pending`, unclaimed | `pair_exp` + 60s grace (i.e. ~7 minutes after `/pair/init`) |
| `pending`, listed (account sync) | not at `pair_exp`: once hmd has been away 900 s (checked every 900 s) |
| `bound` | the `device_token`'s `exp` + 60s grace — 30 days, the last moment it could reconnect |
| `ended` (revoked, expired, or claim-throttled) | 5 minutes after it ended |
| `/pair/init` throttle bucket | one window + grace after the IP's last request |
| `identity-throttle:<ip>` / `pair-code-throttle:<ip>` bucket | the same: one window + grace |
| `code-index:<gh_id>` index | when its last window, counter and lockout have lapsed; a revoke's `not_before` keeps it 30 days |
| `oauth-state:<relay_state>` / `oauth-handoff:<hc>` record | `exp` + 60s grace if never taken (600 s / 60 s after it was stored); `deleteAll()`ed, alarm included, the moment it is taken, so a used record leaves nothing |
| `oauth-start-throttle:<ip>` / `oauth-callback-throttle:<ip>` / `oauth-redeem-throttle:<ip>` bucket | the same: one window + grace |

The grace exists so a client that is merely late — a phone reconnecting seconds after its token
lapsed, hmd re-reading a just-revoked session — meets a truthful `410`/`401` instead of a bare
`404` that reads like "wrong session id". Purging closes any attached device socket (`4001`) and
hmd's stream — after first telling hmd why, below — then `deleteAll()`s; it logs `session_purged`
with the `session_id` and status.

An unclaimed session therefore lives ~7 minutes: nothing ends it on a timer before its pairing
window (360 s) closes, and the purge lands 60 s after that. That last minute is invisible to the
phone (a claim after the window is `410`), but it is what hmd's client sees as the end of a
`connect` nobody scanned in time.

**`RELAY_PURGE_MIN_DELAY_MS` is test-only and is never set in production.** `wrangler.toml` does
not declare it, so production and `wrangler dev` purge exactly on the schedule above; only
`vitest.config.ts` binds it, at one hour. Bound, it puts a floor under the purge alarm of the
per-IP throttle buckets and of the `code-index:<gh_id>` indexes (never sooner than now plus the
value), and under no other: a session's and a sign-in record's alarm keep their real schedule,
which the specs assert. Why: a spec file leaves hundreds of those two kinds of object behind (a
fresh IP per request, a fresh GitHub id per pairing), they fall due about two minutes after their
last request, and under vitest-pool-workers a due alarm wakes its object through the runner's
module import, ahead of the running test. 481 of them stalled `test/code-pair.spec.ts` for ~214 s
and timed out whichever test they reached. The purge specs drive `alarm()` with
`runDurableObjectAlarm`, which needs no due alarm, so the floor changes none of what they assert.
An absent, empty, non-numeric, zero or negative value is no floor.

### hmd is told why a session ended (INV-38)

Whenever the relay ends hmd's `GET /stream` because the **session** is over, it first writes one
plaintext control frame, then closes the stream:

```json
{"v":1,"session_id":"<uuid>","seq":0,"sender":"relay","type":"session_ended","nonce":null,"ciphertext":null,"payload":{"reason":"pairing-expired"}}
```

| `payload.reason` | When |
|---|---|
| `pairing-expired` | the ~6 min pairing window lapsed with no phone bound — at the purge, or when a late claim finds it so — or hmd stayed away from a listed session for 900 s. Re-run `hmd app connect` for a fresh code |
| `claim-throttled` | more than 10 claim attempts in 60 s ended the session (INV-4) |
| `expired` | a bound session's `device_token` lapsed and storage was reclaimed |
| `ended` | an already-ended session was reclaimed with a stream still attached, or a listed session's grant was revoked |
| `device_left` | the bound phone left (`POST /session/:id/leave`); held for hmd's next stream if it is away |

hmd's client already treats `session_ended` as terminal and logs `payload.reason`, so no client
change is needed. Not announced, because the session is not over or hmd is ending it: a superseding
`GET /stream`, the stream-lifetime bound (hmd reconnects), and `POST /revoke`. If hmd's stream is
not attached at that instant (mid-reconnect, or orphaned by a deploy) there is nothing to write to
and the reconnect meets `404`. Each announcement is logged as `session_end_announced` (`reason`,
`delivered`).

Before this, the same end was a bare EOF followed by `404`, which hmd's client logged as "stream
closed by relay with no local cause … likely the relay's own stream-lifetime bound" and
`session_ended: stream-404`. That is the 2026-10-02 field bug: two `connect`s whose QR no phone
bound, both ended by this purge, at 120.0 s and 120.1 s after `/pair/init` (the pairing window was
60 s then; at 360 s the same purge lands 420 s after).

#### Verifying a deploy

```
node relay/scripts/pairing-expiry-probe.mjs --relay https://<worker>
```

Plays hmd for one throwaway session no phone claims and holds its stream 7.5 minutes (the purge lands
420 s after init: the 360 s pairing window plus 60 s grace). Exit `0`:
the relay announced a reason before the stream ended. `1`: bare EOF — a relay that predates
INV-38. `3`: still open at `--hold-s`. Prints timings, statuses and frame types only, never a
token, a code or a URL.

**A `bound` record written before `device_token_exp` existed is never purged early** — it has no
honest deadline, so each pass re-arms a full TTL out. A session live across the deploy that
shipped this keeps running.

### `Envelope` (wire shape, both directions)

```json
{
  "v": 1,
  "session_id": "<uuid>",
  "seq": 1,
  "sender": "hmd",
  "type": "state",
  "nonce": "<string, opaque>",
  "ciphertext": "<string, opaque>",
  "payload": { "...": "plaintext, only on device_bound / session_ended" }
}
```

`type` is a closed set: `state` | `command` | `ack` | `device_bound` | `session_ended` |
`keepalive` | `key_reveal` (hmd->phone, plaintext, once per session — "Pair by session code") |
`peer` (relay->phone, plaintext presence — "Presence: the `peer` frame").
`nonce` / `ciphertext` are forwarded byte-identical in both directions — the relay
does not decode, validate, or transform them — and are `null` on the plaintext control
types (`key_reveal` included). `payload` is a relay-side addition (never present on `state` / `command` / `ack`) that
carries plaintext relay-originated data — a `device_bound` sent to the *phone* carries
`{device_token, exp}`; a `device_bound` written into *hmd's* `GET /stream` carries
`{device_pubkey, bound_at}` instead (see the `ws` endpoint above) — the two are the same frame
`type` on two different legs, never both fields at once. A `keepalive` (hmd's stream only)
carries `{ts}`; a `peer` (the phone's leg only) carries `{hmd_online}`. Client tracks should only
trust a relay-minted field this way when it arrives
via `device_bound`, never inside a `state`/`command`/`ack` frame's `payload`.

A client that does not recognise a control `type` should skip that line, not treat it as an
error — that is how `keepalive` was added without breaking the phone leg (`decodeRelayFrame` in
`src/relay/protocol.ts` already returns `null` for an unknown type and `RelayTransport` drops
it silently).

## Security hardening pass — 2026-09-24 audit

Every response this Worker builds carries
`Strict-Transport-Security: max-age=31536000; includeSubDomains` (no `preload` — that is a
one-way door owned by whoever operates the domain, not by this Worker). TLS interception does
not break end-to-end confidentiality, but the phone-leg upgrade URL carries `pairing_code` /
`device_token` in its query string, which is enough to claim a session or evict the bound phone.

Audited findings addressed here: **1** (per-leg sender/type allowlist), **6** (pubkey-bound
`device_token`, legacy-tolerant), **7** (`/pair/init` throttle + storage reclamation), **8**
(INV-16 on the phone leg), **9** (per-frame re-validation), **13** (fail-closed token claims),
**15** (the secret-signing sentence above, corrected), **18** (HSTS).

Deliberately **not** changed here, with reasons:

- **Finding 17 — `isPlaintextUpgrade` fails open on absence of both scheme headers.** Gating the
  dev fallback on an explicit `RELAY_ALLOW_PLAINTEXT_DEV` binding is the textbook fix, and in
  front of Cloudflare both headers are always set, so INV-7 already holds in production. That
  cuts both ways: the change can only matter where it cannot occur, and getting it wrong breaks
  the reconnect of a phone that is paired right now. Left as the documented deviation it already
  was.
- **Finding 12 — INV-25's `1013` close code on the phone leg.** Still not emitted; the claim
  throttle fires strictly pre-upgrade, so there is no live WebSocket to close. Making it visible
  to React Native would mean accepting the upgrade purely to close it, changing a response shape
  documented in `docs/HANDOFF-TO-HEIMDALL-relay.md`. Recorded honestly in `INVARIANTS.md`
  instead — an invariant ledger that lists guarantees the code does not provide is worse than one
  that lists fewer.
- **Finding 12's session-kill** — 11 wrong claims against a known `session_id` end the pairing
  before the legitimate phone scans it. That is INV-4 exactly as specified, so it is a design
  consequence, not a code bug; accepted risk. The new `/pair/init` throttle bounds session
  *creation* but not this.
- **Finding 14 — signing-secret rotation.** No key id, no overlap window; see "Deploy" above for
  what a rotation costs. Adding a versioned token format is a wire change, not a ≤10-line fix.
- **Finding 16 — session-existence oracle** (`404`/`410`/`401`/`400` distinguishable to an
  unauthenticated caller). Session ids are UUIDv4, so this is not practically enumerable;
  accepted, as the audit recommends.
- **Finding 19 — `session_id` in logs** is a correlation handle. Left as-is: it is the only
  field that makes a log line actionable, and the relay already holds everything it addresses.

## Deviations / scope decisions from the delta brief (disclosed)

- Root `tsconfig.json` gained `"relay"` in `exclude` — without it, root `tsc --noEmit` fails
  because `relay/`'s Workers-runtime globals (`DurableObjectState`, `WebSocketPair`, ...) and
  the `cloudflare:test` module aren't in root's `types` allowlist. Confirmed by a real failing
  root `tsc` run before the fix.
- Root `package.json`'s jest `testPathIgnorePatterns` was **not** touched: root jest's
  `testMatch` only matches `*.test.ts?(x)`, and every relay test file is named `*.spec.ts`, so
  root `npx jest --listTests` never discovers them (confirmed empirically — zero matches).
- No persisted frame buffering: `POST /frames` with no phone connected returns `{"ok": true,
  "delivered": false}` rather than queuing — simpler, and honestly reports non-delivery instead
  of silently dropping frames or adding an untested retry path. One narrow exception, added
  2026-09-26: the single most recent hmd->device `state` envelope is kept (not a queue — always
  overwritten, never a history) and replayed to a device socket the instant it is next accepted,
  closing the "reconnect gets nothing until the next digest change" gap. See
  `docs/superpowers/specs/relay/INVARIANTS.md`'s "State replay on reconnect" section (INV-36).
- No separate `POST /session/:id/end` — `/revoke` already covers session termination (device
  closed with `4001`, further claims `410`); a distinct graceful-end endpoint would be
  unrequested, untested scope.
- `device_token` defaults to a 30-day expiry — not spec-mandated, chosen as a reasonable
  reconnect window; revisit if a client track needs a different value.
- `wrangler.toml`'s `compatibility_date` is pinned to `2026-08-22` (not "today") — the installed
  local `workerd` binary refused to boot at a newer date (`vitest run` failed with "newest date
  supported by this server binary is 2026-08-22" until this was pinned back); update it
  deliberately, in step with the installed toolchain, rather than bumping it to "today" again.
- A scoped `relay/.gitignore` (`node_modules/`, `.wrangler/`, `.dev.vars`, `dist/`,
  `*.tsbuildinfo`) was added instead of one `relay/node_modules` line in the root `.gitignore` —
  keeps this self-contained package's ignore rules with the package itself; the root
  `.gitignore` is untouched.
- INV-25's relay-side WS close-code `1013` deviation: the relay's only throttle mechanism
  (`MAX_CLAIM_ATTEMPTS` in `src/session.ts`'s `handlePairingCodeClaim`) fires strictly
  pre-upgrade — the throttled request never completes a WebSocket handshake, so there is no
  live WebSocket to emit a `1013` close frame on. The relay already reports this throttle via
  HTTP `429` + `Retry-After: 60` + a matching `retry_after_s` body field
  (`test/trace/mutants-ack-retry.spec.ts`'s `MUT-INV-25-ignore-retry-after` case covers this). A
  `1013`-carrying close frame would require throttling an already-open device WebSocket, which
  no code path in this relay does today; adding one only to exercise an otherwise-untriggered
  deviation would be new, untested scope beyond this fix.
- The hmd-leg `GET /session/:id/stream` response closes server-side on `POST
  /session/:id/revoke` (`src/session.ts`'s `handleRevoke` → `closeHmdStream()`) and when a
  reconnect supersedes it. It still has no close hook tied to Durable Object
  hibernation/eviction: Cloudflare's Hibernation API preserves accepted WebSockets
  (`ctx.acceptWebSocket`, used for the device leg) across eviction, but this stream is a plain
  in-memory `ReadableStreamDefaultController` on a chunked HTTP response, which has no
  equivalent user-code "about to evict" hook to run cleanup in. That is why every write goes
  through `writeToHmdStream`, which treats a throwing `enqueue` as "this stream is gone",
  drops the stale controller and reports non-delivery — rather than letting the throw escape
  and take the caller's frame with it.
- **What hibernates, and what does not (Durable Object duration).** The phone leg is a
  Hibernation-API socket (`ctx.acceptWebSocket`, `webSocketMessage`/`Close`/`Error`, per-socket
  state on `serializeAttachment`), and a bound session with no hmd stream open can be evicted
  right after any request. hmd's NDJSON `GET /stream` cannot hibernate: an open response holds the
  object resident, and with it the `setTimeout` keepalive and lifetime timers, so a Durable Object
  is billed wall-clock (128 MB) for as long as that stream is open — about 10.8k GB-s per day
  for one session with hmd always on. hmd's WebSocket leg (above) is a Hibernation-API socket with
  no timer, so with it connected the object sleeps between events. Measurements, the estimate for
  the WebSocket leg, and how to measure duration before/after:
  `docs/analysis/2026-10-05-relay-hibernation.md`. The eviction-based proofs are
  `test/hibernation.spec.ts` and `test/hmd-ws.spec.ts`.
- **The keepalive is a `setTimeout` chain, not a Durable Object alarm.** An alarm is the durable
  choice and survives eviction, but this DO has no other alarm use and a 20s alarm rescheduled
  forever would pin the object awake for the life of a session, billed, purely to write filler.
  The keepalive only has value while a stream is actually open — and an open chunked response
  already keeps the DO in memory — so the timer is tied to the stream's lifetime and cleared on
  every path that ends one (`cancel`, revoke, a superseding reconnect, a failed write).
  Verified empirically: `setTimeout` fires inside the DO after `fetch()` has returned, for as
  long as the response body is unfinished (`test/worker.spec.ts`'s "stream lifetime" suite runs
  against the real `workerd`, not a mock).
- **Keepalive cadence is idle-based, not a fixed tick** — the timer restarts on every write, so
  a stream carrying traffic emits no keepalives at all. A plain `setInterval` would have been
  one line shorter and would have written a keepalive every 20s regardless.

## fake-hmd.mjs

A plain-Node dev/test tool that plays the laptop (hmd) side of the relay protocol against a
real deployed relay — for interop testing without a real hmd client or a real phone. Lives
under `relay/scripts/`, alongside `check-no-logged-urls.mjs`/`trace-diff.mjs`, not under `src/`:
it needs real filesystem and outbound-network access, which `@cloudflare/vitest-pool-workers`'
`workerd` runtime doesn't provide.

```
node relay/scripts/fake-hmd.mjs --relay https://hmd-relay.therishabh16.workers.dev \
  [--state docs/samples/state.json] [--phone-pubkey <base64>]
```

It calls `POST /pair/init`, generates an X25519 keypair, prints the pairing payload (the
`RelayPayload` shape `src/store/relayPayload.ts` parses) as one JSON line on stdout, opens
`GET /session/:id/stream`, waits for `device_bound`, derives the session key from the phone's
pubkey the relay forwards in that frame's `payload.device_pubkey` (`--phone-pubkey <base64>`
overrides this), then seals and POSTs a `state` envelope (the `--state` file, default
`docs/samples/state.json`) every 5s with an increasing seq, decrypts incoming `command`
envelopes (printing a `send-message`'s text to stderr as `[phone] <text>`), and answers each
with an `ack` envelope. Ctrl-C POSTs `/revoke` before exiting. It never logs
`relay_session_token` or `device_token`.

`node --test scripts/__tests__/fake-hmd.test.mjs` (wired into `npm test`, run via the glob
`scripts/__tests__/*.test.mjs` — a bare directory argument doesn't auto-discover test files
under this Node version) covers `lib/relay-crypto.mjs` against the same golden vector
`src/relay/__tests__/vectors.test.ts` uses (`src/relay/__tests__/fixtures/vectors.json`),
`resolvePhonePubkey`'s override-vs-payload-fallback priority, a full phone-seals /
hmd-opens-and-acks / phone-opens-ack round trip, and the reconnect ladder —
`nextBackoffMs`/`runStreamWithReconnect` driven through close, open-failure, cap, reset,
session-end, stop and fatal-vs-retryable-throw paths with an injected clock, no relay and no
socket.

Verified against the live relay above: `/pair/init`, keypair generation, the printed payload
line, and `GET /stream` all open successfully, and `device_bound` now carries a usable
`device_pubkey` end-to-end — `resolvePhonePubkey` derives the session key from it without
needing `--phone-pubkey` at all (the flag remains as a manual override for testing without a
real phone client).

### Decisions (disclosed)

- **The three `@noble/*` packages are relay's own `devDependencies`** (`ciphers`/`curves`/
  `hashes`, all `^2.4.0`, matching root's pin), installed via `npm --prefix relay install` —
  not a `createRequire(import.meta.url)` reach into root's `node_modules`. Reaching into root
  would contradict this directory's own stated self-containment (top of this file: "its own
  `package.json`... never imported by the rest of this repo"); relay already declares and
  installs its own dependencies for everything else.
- **`relay-crypto.mjs` and `envelope.mjs` are reimplementations, not imports,** of
  `src/relay/crypto.ts` and `src/relay/protocol.ts`. `crypto.ts` imports `@/relay/randomBytes` →
  `react-native-get-random-values`, unavailable in plain Node; `protocol.ts`'s inner-frame shape
  is `src/relay/protocol.ts`'s own encode/decode, reimplemented.
  `relay-crypto.mjs` is verified byte-exact against the same shared fixture
  `src/relay/__tests__/vectors.test.ts` checks.

  **Both legs encode the same full `Envelope`** (`relay/src/types.ts`). `protocol.ts` used to
  emit a narrower phone-leg frame (`{type, seq, ciphertext}`, no `v`/`session_id`/`sender`/
  `nonce`, on the reasoning that the WS URL already scopes the session and direction is
  implicit on a 1:1 socket). The relay does not read the wire that way: `isEnvelope` requires
  all four, so every phone-sent `command` was dropped by `webSocketMessage` before any logging,
  and hmd's own `decodeEnvelope` would have rejected it again. Fixed 2026-09-24 — see
  `src/relay/protocol.ts`'s header for the live evidence, and
  `scripts/__tests__/phone-leg-interop.test.mjs` for the test that now runs the app's real
  encoder through the relay's real validator and hmd's real decoder. `decodeRelayFrame` stays
  deliberately lenient in the other direction; that asymmetry is what let `keepalive` ship
  relay-side with no coordinated app release.
- **QR printing is skipped, deliberately.** A correct QR encoder needs Reed-Solomon GF(256) ECC,
  correct finder/alignment/timing module placement, and BCH-encoded format/version info — none
  of that is achievable correctly in a small dependency-free encoder, and an incorrect QR (one
  that *looks* like a QR code but doesn't decode, or decodes to the wrong bytes) is worse than
  none. The tool prints the same payload as one JSON line instead and says so on stderr.
- **The wire `nonce` field is real, derived data, not a placeholder.** `crypto.ts`'s own `open()`
  already anticipates "a wire-supplied nonce, if any" and says it is never trusted on decode —
  the true nonce is always reconstructed from `(sender tag, seq)` alone (INV-13). So
  `envelope.mjs` computes the true nonce for display, and no decoder anywhere reads it back.
- **`scripts/**` was added to `vitest.config.ts`'s `exclude`.** Vitest's default include glob
  otherwise also collects `scripts/__tests__/fake-hmd.test.mjs` and fails on it (its `test` comes
  from `node:test`, not vitest) — the same "plain Node script needs real fs/network" reasoning
  that keeps `check-no-logged-urls.mjs` out of the vitest suite.
- **State is sent unconditionally every 5s** (immediately on key derivation, then every 5s
  after), per the brief, not gated on a digest-of-state change (INV-22, which governs a real hmd
  client's traffic — not this interop tool, whose `--state` file is static for the run anyway).
- **Ack `ok:false` fires only for a structurally-malformed command payload**
  (`detail: "malformed-command"`) — it does not reproduce `/api/send`'s four real rejection
  reasons (`empty`/`too-long`/`secret-shaped`/`inbox-full`, INV-23), since this tool never runs
  `/api/send`'s own validation.
- **The stream is reconnected with backoff; `device_token` reconnect is still not implemented,
  and only Ctrl-C/SIGINT is handled** (not `SIGTERM`). The backoff arrived with the 2026-09-24
  live finding above: Cloudflare cut the stream at 5m01s, undici raised a bare
  `TypeError('terminated')`, and the old `main().catch` turned that into `fatal: terminated` and
  exited — taking the phone's session down with it. `runStreamWithReconnect` (exported, unit
  tested) now reopens `GET /stream` on any drop, 1s doubling to a 30s cap, resetting the ladder
  after any stream that actually opened so a five-minute cut cycle never creeps the delay
  upward. The session key, `seq` counters and 5s state timer live outside the loop and survive a
  reconnect untouched — `device_bound` fires once per session and is never re-sent. `keepalive`
  frames are read and discarded silently (at one every 20s, logging them would bury everything
  else). Only three things still terminate the process: a `/pair/init` failure, an explicit
  `session_ended`, and a `401` on the stream (a `FatalStreamError`, the one throw the loop does
  not retry) — a rejected bearer cannot be fixed by reconnecting. `device_token` reconnect
  remains out of scope, as before.
