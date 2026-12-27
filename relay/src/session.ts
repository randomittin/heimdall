// SessionDO — the Durable Object that owns one relay session's entire
// lifecycle: pairing, device binding, frame forwarding, and revocation.
//
// One instance per session_id (spec §1); Durable Object input gates give us
// automatic per-instance serialization, so no manual locking is needed here.
// The relay never decrypts anything (INV-18) — `ciphertext`/`nonce` pass
// through byte-identical; only the two relay-originated control frame types
// (`device_bound`, `session_ended`) carry a plaintext `payload`.
//
// hmd's leg has two transports on the one `/stream` route, negotiated by the
// request alone: the original chunked NDJSON response (no `Upgrade` header),
// and a hibernatable WebSocket (`Upgrade: websocket`). Only the WebSocket lets
// the object hibernate while hmd is connected: an open NDJSON response, and the
// keepalive and lifetime timers that serve it, keep the object resident — and
// billed — for as long as it lasts. See docs/analysis/2026-10-05-relay-hibernation.md.

import type {
  Env,
  DeviceBoundToPhonePayload,
  DeviceBoundToHmdPayload,
  KeepalivePayload,
  PeerPayload,
  SessionEndedPayload,
  SessionEndReason,
  Envelope,
} from "./types";
import { isDeviceFrame, isHmdFrame } from "./types";
import {
  jsonResponse,
  MAX_ENVELOPE_BYTES,
  SECURITY_HEADERS,
  isPlaintextUpgrade,
  isWebSocketUpgrade,
} from "./http";
import {
  generatePairingCode,
  generateSessionToken,
  recordAttempt,
  recordClaimAttempt,
  mintDeviceToken,
  verifyDeviceToken,
  timingSafeEqual,
  base64UrlDecode,
  verifyLaptopGrant,
  verifyLeaveToken,
  type LaptopGrantClaims,
  decodeFixedBase64Url,
  PAIRING_CODE_TTL_S,
  CLAIM_THROTTLE_RETRY_AFTER_S,
  DEVICE_TOKEN_TTL_S,
  PAIR_INIT_MAX_PER_WINDOW,
  PAIR_INIT_WINDOW_MS,
  purgeMinDelayMs,
  PAIR_INIT_RETRY_AFTER_S,
} from "./pairing";
import {
  ACCOUNT_RETRY_AFTER_S,
  admitAccount,
  admitAttempt,
  canList,
  clearEntry,
  emptyIndex,
  isRevoked,
  lastDeadline,
  listSession,
  pruneIndex,
  recordHit,
  recordMiss,
  registerEntry,
  revocationUnreadable,
  revokeBefore,
  unlistSession,
  type CodeIndexState,
  type RosterEntry,
} from "./code-index";
import { accountSyncDisabled, accountSyncEnabled, accountSyncUnavailable } from "./account";
import {
  codePairConfig,
  disabledResponse,
  githubFailureResponse,
  indexStub,
  isPlausibleGithubToken,
  isValidDeviceLabel,
  isValidSessionCode,
  readJsonObject,
  throttledResponse,
} from "./code-pair";
import { verifyLaptopToken } from "./github";
import { logEvent } from "./logging";

type SessionStatus = "pending" | "bound" | "ended";

/**
 * A code window (pair-by-session-code): the laptop's registration that lets a phone signed
 * in as `owner_gh_id` pair this session by typing `code`. Lives on the session record from
 * `POST /code` until the phone binds, hmd revokes, the session ends or the record is purged
 * (INV-41) -- the fields that identify a person (`owner_gh_id`, `gh_login`, `device_label`)
 * are gone with it.
 */
interface CodeWindow {
  code: string;
  owner_gh_id: number;
  /** hmd's commitment to its X25519 key, opaque here: handed to the phone with the release. */
  hmd_commit: string;
  /** Set once, by the release, and never unset (INV-40). */
  released: boolean;
  /** Set at release: what the phone called itself. */
  device_label?: string;
  /** Set at release: the login the phone's assertion proved. */
  gh_login?: string;
  /** Both from a grant registration: the installs its laptop refuses, and when the grant was
   *  minted. On the window as well as the roster, because an unlisted (roster full) window is
   *  released without one. */
  deny_installs?: string[];
  grant_iat?: number; // epoch seconds
  /** Set at release on a grant window: `iat` of the pass, asked about again at connect. */
  pass_iat?: number;
}

/** What a laptop registered with its grant (`POST /code` with `laptop_grant` and `roster`) on a
 *  session still unbound: whose phones may see and claim it, and until when. */
interface Roster {
  gh_id: number;
  gh_login: string;
  laptop_id: string;
  slot: string;
  repo_ref: string;
  /** `install_fp`s the laptop refuses. */
  deny_installs: string[];
  grant_iat: number; // epoch seconds
  grant_exp: number; // epoch ms
  registered_at: number; // epoch seconds
}

/** One release of a roster session's pairing code: for one install, for CLAIM_RESERVATION_MS. */
interface Reservation {
  install_fp: string;
  gh_id: number;
  gh_login: string;
  device_label: string;
  via: "account" | "code";
  pairing_code: string;
  exp_ms: number;
  /** `iat` of the pass it was released to, checked against `not_before` again at connect. */
  pass_iat: number;
}

interface SessionRecord {
  session_id: string;
  pairing_code: string;
  pair_exp: number; // epoch ms
  relay_session_token: string;
  claim_attempts: number[]; // epoch ms, sliding window
  status: SessionStatus;
  /**
   * `exp` (epoch seconds) of the `device_token` minted at bind — the point
   * past which this session can no longer be reconnected to, and therefore the
   * point its storage is reclaimable (see `alarm`). Absent on a record written
   * before this field existed; such a session is never purged early, only
   * re-scheduled a full TTL out.
   */
  device_token_exp?: number;
  /** The open code window, if hmd registered one and the session is still pending. */
  code_window?: CodeWindow;
  /** Epoch ms of recent `POST /code` attempts: the per-session registration throttle. */
  code_register_attempts?: number[];
  /** Present while a listed session waits for its phone: it then takes no `/pair/init` code and
   *  does not close on `pair_exp`. */
  roster?: Roster;
  /** The one live release of a roster session's code. */
  reservation?: Reservation;
  /** Who bound through GitHub auto-login or a roster session's code: what `/account-view` shows
   *  as `yours`. */
  account?: { gh_id: number; install_fp: string };
}

const DEVICE_TAG = "device";
/** Tag on hmd's WebSocket leg: `GET /stream` with `Upgrade: websocket`. */
const HMD_TAG = "hmd";
const DEVICE_PUBKEY_BYTES = 32;

/** Storage key for a session's record. */
const RECORD_KEY = "state";
/**
 * Storage key for a `/pair/init` throttle bucket. A bucket lives in its own
 * Durable Object instance (`idFromName("pair-init-throttle:<ip>")`, see
 * worker.ts) — the same class, never a session: the two key spaces are
 * disjoint and an instance only ever holds one of them.
 *
 * Reusing `SessionDO` rather than declaring a second class is deliberate. A
 * new class needs a `[[migrations]]` entry, and a migration on the deploy that
 * ships this hardening would put a live paired session at risk for no
 * behavioural gain — the Durable Object is just "one serialization point per
 * name", which is exactly what a per-IP counter needs.
 */
const PAIR_INIT_KEY = "pair_init_attempts";

/**
 * The same idea for the pair-by-session-code buckets, `identity-throttle:<ip>` and
 * `pair-code-throttle:<ip>`: one instance per source IP, one key, a limit the Worker passes
 * in (`/bucket`) because the instance's name already says which bucket it is.
 */
const BUCKET_KEY = "bucket_attempts";

/** Storage key of a `code-index:<gh_id>` instance's state (src/code-index.ts). An instance
 *  holding it is an index, not a session and not a bucket; `alarm` tells them apart by it. */
const CODE_INDEX_KEY = "code_index";

/** Storage key of the one record an `oauth-state:<relay_state>` or `oauth-handoff:<hc>` instance
 *  holds (GitHub sign-in through the browser, src/github-oauth.ts). Such an instance is neither
 *  a session, an index nor a bucket, and `alarm` tells it apart by this key too. */
const OAUTH_RECORD_KEY = "oauth_record";

/** Storage key of the session's one `key_reveal` envelope (INV-44): the frame a phone that
 *  reconnects is replayed first. */
const KEY_REVEAL_KEY = "key_reveal";

/** Epoch ms hmd was last heard from, kept only for sessions a phone asks about. */
const HMD_SEEN_KEY = "hmd_seen_at";

/** `POST /session/:id/code`: 6 a minute per session (spec 6.2). */
const CODE_REGISTER_MAX_PER_WINDOW = 6;
const CODE_REGISTER_WINDOW_MS = 60_000;
const CODE_REGISTER_RETRY_AFTER_S = 60;

// GitHub auto-login (contract `account-sessions` constants).
/** An unbound roster session is reclaimed once hmd has been away this long. */
const ROSTER_OFFLINE_TTL_MS = 900_000;
/** An open hmd WebSocket counts as online when heard from within this. */
const HMD_LIVE_WINDOW_MS = 90_000;
const CLAIM_RESERVATION_MS = 60_000;
const LAPTOP_OFFLINE_RETRY_AFTER_S = 15;
const DENY_INSTALLS_MAX = 16;
const DIGEST32_RE = /^[A-Za-z0-9_-]{43}$/;

/** What `/pair/code` answers for every way there is nothing to release (INV-42): one body. */
const NO_WINDOW_ERROR = "no open pairing window for that code on your GitHub account";

/**
 * Persisted alongside the session record so the most recent hmd->device
 * `state` envelope survives this Durable Object being evicted and rebuilt —
 * the same durability need `DeviceSocketAttachment` documents for per-socket
 * generation, and for the same reason a class field would not do.
 */
interface StoredHmdState {
  envelope: Envelope;
  /** epoch ms, this relay's own clock at write time — used only to answer
   *  "did this predate the current bind" in loadReplayableHmdState below. */
  stored_at: number;
}

/** Storage key for the session's most recent hmd->device `state` envelope —
 *  see StoredHmdState and loadReplayableHmdState/storeLastHmdState below. */
const LAST_HMD_STATE_KEY = "last_hmd_state";

/**
 * Storage key for the one control frame the relay may have to hold for hmd: the
 * `device_bound` that carries the phone's public key, which a claim can
 * produce before hmd's `GET /stream` is open. Never more than one — a session
 * binds at most once, and handleDeviceTokenClaim's reconnect path never calls
 * deliverToHmdStream. Stored as the encoded NDJSON line, byte for byte what
 * handleStream later writes to an NDJSON stream — its trailing "\n" included,
 * so a value written by an older build still works. A WebSocket is sent the
 * same line without that newline (`lineToMessage`).
 *
 * This was a field on the instance. Nothing keeps the object resident while
 * hmd is away (only an open NDJSON `GET /stream` does), so an eviction between
 * the claim and hmd connecting dropped the frame, and hmd — which derives its
 * session key from that frame alone — never completed the pairing.
 * test/hibernation.spec.ts reproduces it.
 */
const PENDING_HMD_CONTROL_KEY = "pending_hmd_control_frame";

/**
 * Grace added to a purge deadline so a client that is merely late — a phone
 * reconnecting seconds after its token lapsed, hmd re-reading a just-revoked
 * session — meets a truthful `410`/`401` rather than a bare `404` from a
 * record that has already been deleted.
 */
const PURGE_GRACE_MS = 60_000;

/** How long an `ended` session's record is kept before it is reclaimed. */
const ENDED_GRACE_MS = 5 * 60_000;

/**
 * WebSocket close codes this relay originates on the phone leg, alongside
 * `4001` (revoked) and `4002` (superseded) which predate this file's hardening
 * pass. `4001` tells the app the session is over; `4003` tells it its device
 * token is no good — one that failed to verify at the upgrade (`refuseUpgrade`)
 * or whose `exp` passed on an open socket — rather than leaving it pushing
 * frames into a socket the relay has stopped serving.
 */
const CLOSE_SESSION_ENDED = 4001;
const CLOSE_TOKEN_REJECTED = 4003;
/**
 * The close reason of a refused phone upgrade (`refuseUpgrade`), the word the
 * app reads: `gone` (no session record) and `ended` (a verified token on an
 * ended session) ride `CLOSE_SESSION_ENDED`, `invalid-token` rides
 * `CLOSE_TOKEN_REJECTED`. Pinned in relay/contract/wire.json's
 * `phone.refused_upgrade`.
 */
type RefusedUpgradeReason = "gone" | "ended" | "invalid-token";
/** RFC 6455's "message too big" — INV-16, on both WebSocket legs. */
const CLOSE_MESSAGE_TOO_BIG = 1009;
/**
 * A newer socket on the same leg took over (`4002` / `"superseded"`), on both
 * WebSocket legs. Distinct from `CLOSE_SESSION_ENDED` on purpose: the session
 * is alive, and a client that conflated the two would stop reconnecting after
 * a routine network change.
 */
const CLOSE_SUPERSEDED = 4002;

/**
 * A rejected frame's `sender`/`type` are attacker-controlled and unbounded, so
 * only a value from the closed set is ever echoed into a log line; anything
 * else logs as `"other"`. Keeps a dropped frame diagnosable without letting it
 * write an arbitrary (or megabyte-long) string into the relay's logs.
 */
function loggableSender(value: unknown): string {
  return value === "hmd" || value === "device" || value === "relay" ? value : "other";
}

/** What hmd is told when storage reclamation is what ends its stream. A
 *  `pending` session reaching the purge is one whose pairing window lapsed
 *  unclaimed — the 2026-10-02 field case. */
function purgeEndReason(status: SessionStatus): SessionEndReason {
  if (status === "pending") return "pairing-expired";
  if (status === "bound") return "expired";
  return "ended";
}

function loggableType(value: unknown): string {
  return value === "state" ||
    value === "command" ||
    value === "ack" ||
    value === "device_bound" ||
    value === "session_ended" ||
    value === "keepalive" ||
    value === "key_reveal" ||
    value === "peer"
    ? value
    : "other";
}

/**
 * Stamped onto every accepted device socket via `serializeAttachment`, so
 * "which socket is the phone actually on" is a property of the socket set
 * itself rather than of anything this instance holds in memory.
 *
 * That distinction is the whole point. A Durable Object is evicted and
 * rebuilt freely while its hibernatable sockets stay connected, so a field on
 * `this` — a `deviceSocket` ref, a counter, a Map — is gone by the time the
 * next `POST /frames` arrives, while `getWebSockets(DEVICE_TAG)` still hands
 * back every socket and `deserializeAttachment()` still hands back this. Every
 * read below therefore re-derives from those two calls and caches nothing.
 */
interface DeviceSocketAttachment {
  /** Per-session, strictly increasing across accepts: the highest generation
   *  still attached is the socket the phone most recently connected. */
  gen: number;
  /**
   * `exp` (epoch seconds) of the `device_token` this socket was admitted on.
   * INV-9 requires the token to be re-validated on every phone→relay request
   * post-bind rather than cached as "already trusted this connection"; a
   * socket that simply never drops would otherwise outlive its own token
   * indefinitely, turning a 30-day credential into an unbounded one (finding
   * 9). Stored on the socket, not on the instance, for the same reason `gen`
   * is: it has to survive the Durable Object being evicted underneath a
   * still-connected socket. Absent on a socket accepted before this field
   * existed — such a socket is served until it drops, since the relay has no
   * honest expiry to apply to it.
   */
  token_exp?: number;
  /**
   * The session this socket belongs to, so a freshly woken instance can name
   * the session in a log line written before it has read the record:
   * `cachedSessionId` is a field on `this`, and `this` is rebuilt on every
   * wake. Absent on a socket accepted before this field existed — such a line
   * falls back to the cached id, and to `"unknown"` when the instance has not
   * read the record yet either.
   */
  sid?: string;
}

/**
 * An hmd socket's attachment: the `gen` and `sid` of `DeviceSocketAttachment`,
 * for the same reasons (which socket is newest, and which session a freshly
 * woken instance is serving), and nothing else. There is no `token_exp`: hmd's
 * credential is the session's own bearer, presented once at the upgrade and
 * good for as long as the session lives — and ending the session closes this
 * socket.
 */
type HmdSocketAttachment = Required<Pick<DeviceSocketAttachment, "gen" | "sid">>;

/**
 * The attachment of one accepted socket, on either leg (`token_exp` only ever
 * appears on a device socket).
 *
 * Never throws: a malformed or absent attachment degrades to "nothing known",
 * which `socketGeneration` reads as the oldest possible socket — never a
 * lost frame.
 */
function socketAttachment(socket: WebSocket): Partial<DeviceSocketAttachment> {
  let attachment: unknown;
  try {
    attachment = socket.deserializeAttachment();
  } catch {
    return {};
  }
  if (typeof attachment !== "object" || attachment === null) return {};
  return attachment as Partial<DeviceSocketAttachment>;
}

/**
 * The generation of one socket, or 0 for a socket accepted before this
 * attachment existed — a deploy rolling over live sessions leaves those
 * connected, and any socket accepted afterwards outranks them.
 */
function socketGeneration(socket: WebSocket): number {
  const gen = socketAttachment(socket).gen;
  return typeof gen === "number" && Number.isFinite(gen) ? gen : 0;
}

/**
 * One NDJSON line is an envelope's JSON plus the single "\n" that ends it; one
 * WebSocket message is the envelope alone. This is the one place a line becomes
 * a message — the held `device_bound` is stored as a line (see
 * PENDING_HMD_CONTROL_KEY), and every writer builds lines. `JSON.stringify`
 * never emits a raw newline, so exactly one trailing "\n", when there is one,
 * is the terminator and nothing else.
 */
function lineToMessage(line: string): string {
  return line.endsWith("\n") ? line.slice(0, -1) : line;
}

/** The presence frame, one WebSocket message on the phone's leg: a plaintext control frame the
 *  relay originates (seq 0, no nonce, no ciphertext) saying whether hmd is attached. */
function peerFrame(sessionId: string, hmdOnline: boolean): string {
  const payload: PeerPayload = { hmd_online: hmdOnline };
  return JSON.stringify({
    v: 1,
    session_id: sessionId,
    seq: 0,
    sender: "relay",
    type: "peer",
    nonce: null,
    ciphertext: null,
    payload,
  });
}

/**
 * INV-16 for a message already in memory: whether it is over
 * `MAX_ENVELOPE_BYTES`. Length-first, so the encode is itself bounded — UTF-8
 * is never fewer bytes than characters, so a string longer than the cap is over
 * it regardless of contents. Checked before any `JSON.parse`, on both WebSocket
 * legs, so an oversize message is never parsed.
 */
function exceedsEnvelopeCap(message: string): boolean {
  return (
    message.length > MAX_ENVELOPE_BYTES ||
    new TextEncoder().encode(message).byteLength > MAX_ENVELOPE_BYTES
  );
}

/**
 * How long hmd's NDJSON `GET /stream` may sit idle before the relay writes a
 * `keepalive` control frame down it. NDJSON only: the WebSocket transport is
 * never sent a keepalive — a timer would keep the object resident, which is the
 * one thing that transport exists to avoid (hmd sends the text `ping` and the
 * runtime answers `pong` without waking the object).
 *
 * Cloudflare closes a long-lived chunked response that carries no bytes:
 * observed live on 2026-09-24, a stream that opened at 08:33:53 with a bound
 * phone and no traffic after was closed server-side at 08:38:54 — 5m01s. A
 * session is mostly idle by nature (hmd only sends `state` on a digest
 * change, INV-22), so without this the steady state is a stream that dies
 * every five minutes. 20s leaves generous headroom under any such cap while
 * costing ~4 KiB/hour of otherwise-empty stream.
 *
 * This is belt, not braces: the client still reconnects with backoff if the
 * stream is cut anyway (relay/scripts/fake-hmd.mjs, and the same contract
 * handed to hmd in docs/HANDOFF-TO-HEIMDALL-relay.md).
 */
const KEEPALIVE_INTERVAL_MS = 20_000;

/**
 * The upper bound on how long a single NDJSON `GET /stream` response may live,
 * however healthy it looks. NDJSON only: a hibernatable WebSocket is
 * re-delivered to the new generation after a deploy, so the orphaned stream
 * below cannot happen to one, and a lifetime timer would pin the object.
 *
 * Observed live on 2026-09-25, and the failure `KEEPALIVE_INTERVAL_MS` above
 * made possible. A deploy rolls this Durable Object to a new generation.
 * Hibernatable device sockets are re-delivered to that new generation, so
 * `POST /frames` keeps answering `delivered: true` and every operator-visible
 * signal reads healthy — but hmd's in-flight streaming Response stays pinned
 * to the OLD generation, whose `keepaliveTimer` keeps writing into it. hmd's
 * client bounds *silence* (`HMD_RELAY_STREAM_IDLE_S`, 60s) and that stream is
 * never silent, so it never reconnects, while the new generation — the one
 * holding the phone — has `hmdStreamController === null` and drops every
 * inbound `command` as `no_hmd_stream_connected`. Phone→hmd stays dead
 * indefinitely.
 *
 * Nothing outside that orphaned isolate can reach the response to close it:
 * the controller is in its memory, not in storage, and the generation now
 * serving the session has no handle to it. The only actor that can end it is
 * the stream itself, so every stream carries its own deadline. hmd treats a
 * closed stream as routine and reconnects with backoff (see `handleStream`),
 * which lands it on the live generation.
 *
 * 10 minutes bounds the post-deploy outage while costing one reconnect —
 * ~2s, hmd's `BACKOFF_BASE_MS` — per stream per 10 minutes.
 */
const MAX_STREAM_LIFETIME_MS = 10 * 60_000;

/** The `session_ended` control line hmd reads as terminal. */
function sessionEndedLine(sessionId: string, reason: SessionEndReason): string {
  const payload: SessionEndedPayload = { reason };
  return (
    JSON.stringify({
      v: 1,
      session_id: sessionId,
      seq: 0,
      sender: "relay",
      type: "session_ended",
      nonce: null,
      ciphertext: null,
      payload,
    }) + "\n"
  );
}

const invalidDevicePubkey = (): Response =>
  jsonResponse(400, { error: `device_pubkey is required and must decode to ${DEVICE_PUBKEY_BYTES} bytes` });

const notClaimable = (): Response => jsonResponse(410, { error: "session no longer claimable" });

const laptopGrantInvalid = (): Response => jsonResponse(401, { error: "laptop grant invalid" });

const isDigest32 = (value: unknown): value is string => typeof value === "string" && DIGEST32_RE.test(value);

/** The `roster` of a grant registration, or `null` when a field is missing or malformed. */
function parseRosterRequest(value: unknown): Pick<Roster, "slot" | "repo_ref" | "deny_installs"> | null {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return null;
  const { slot, repo_ref: repoRef, deny_installs: denied } = value as Record<string, unknown>;
  if (!isDigest32(slot) || !isDigest32(repoRef)) return null;
  if (!Array.isArray(denied) || denied.length > DENY_INSTALLS_MAX || !denied.every(isDigest32)) return null;
  return { slot, repo_ref: repoRef, deny_installs: denied };
}

/** The roster entry an index is offered by one of this relay's own sessions, with the grant's
 *  `iat` for the revocation check; `null` when it is not that. */
function parseListing(value: unknown): (RosterEntry & { iat: number }) | null {
  if (typeof value !== "object" || value === null) return null;
  const { slot, repo_ref: repoRef, laptop_id: laptopId, registered_at: registeredAt, until, iat } = value as Record<
    string,
    unknown
  >;
  if (typeof slot !== "string" || typeof repoRef !== "string" || typeof laptopId !== "string") return null;
  if (typeof registeredAt !== "number" || typeof until !== "number" || typeof iat !== "number") return null;
  return { slot, repo_ref: repoRef, laptop_id: laptopId, registered_at: registeredAt, until, iat };
}

/** Whether the account's revoke (`not_before`, as its index answered it) has killed the grant
 *  minted at `grantIat`. Anything but "no marker" or "minted at or after it" counts as revoked. */
function grantRevoked(grantIat: number | undefined, notBefore: unknown): boolean {
  if (notBefore === undefined) return false;
  return typeof notBefore !== "number" || grantIat === undefined || !(grantIat >= notBefore);
}

/** What the laptop's grant registration holds the session to: the code window's own copy, else
 *  the roster's. No `grant_iat` means no grant registered this window. */
function grantTerms(record: SessionRecord): { deny_installs: string[]; grant_iat?: number } {
  return {
    deny_installs: record.code_window?.deny_installs ?? record.roster?.deny_installs ?? [],
    grant_iat: record.code_window?.grant_iat ?? record.roster?.grant_iat,
  };
}

/** Another install holds a release that has not lapsed. */
function heldByAnother(record: SessionRecord, installFp: string, now: number): boolean {
  const held = record.reservation;
  return held !== undefined && held.exp_ms > now && held.install_fp !== installFp;
}

/** Whether hmd is there, and since when it has not been (epoch seconds; `null` while online). */
interface HmdLiveness {
  online: boolean;
  offline_since: number | null;
}

/** Fail-closed: a malformed (non-base64) value must 400, never throw past
 * this boundary and crash the isolate — base64UrlDecode's atob call throws
 * on invalid input, and this is attacker-controlled query-string data. */
function isValidDevicePubkey(value: string | null): value is string {
  if (!value) return false;
  try {
    return base64UrlDecode(value).length === DEVICE_PUBKEY_BYTES;
  } catch {
    return false;
  }
}

export class SessionDO {
  // The four fields below are hmd's NDJSON transport and nothing else. An hmd
  // WebSocket keeps no state on the instance at all: which socket is newest and
  // which session it belongs to are re-derived from `ctx.getWebSockets(HMD_TAG)`
  // and each socket's attachment on every use (see DeviceSocketAttachment), and
  // no timer is ever armed for one.
  private hmdStreamController: ReadableStreamDefaultController<Uint8Array> | null = null;
  // Bumped once per `GET /stream`, so a stream's own `cancel()` can tell
  // whether it is still the live one before tearing down shared state — a
  // reconnect installs its controller before the superseded stream's cancel
  // runs. Same generation guard as src/transport/RelayTransport.ts's
  // `gen !== this.generation` check on its socket callbacks.
  private hmdStreamGeneration = 0;
  private keepaliveTimer: ReturnType<typeof setTimeout> | null = null;
  // Deadline for the stream currently open, armed once per `GET /stream` and
  // never re-armed by traffic — unlike the keepalive, whose whole job is to
  // be pushed back. See MAX_STREAM_LIFETIME_MS.
  private streamLifetimeTimer: ReturnType<typeof setTimeout> | null = null;
  // The session id from the last record read or written. The keepalive timer
  // fires outside any request and still has to stamp `session_id` on the
  // frame it writes; caching it here keeps that path free of a storage read
  // it cannot await synchronously.
  private cachedSessionId: string | null = null;

  constructor(
    private readonly ctx: DurableObjectState,
    private readonly env: Env
  ) {
    // hmd's liveness probe on its WebSocket leg: it sends the text `ping`, and
    // the runtime answers `pong` itself, without waking a hibernated object — so
    // NAT and proxy state stay warm, and a missing pong tells hmd the socket is
    // dead, at no Durable Object duration. It applies to every socket this
    // object holds, the phone's included, which never sends it. Set on every
    // construction because a woken instance is a new one.
    this.ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    switch (url.pathname) {
      case "/init":
        return this.handleInit(request);
      case "/stream":
        return this.handleStream(request);
      case "/frames":
        return this.handleFrames(request);
      case "/ws":
        return this.handleWsUpgrade(request);
      case "/revoke":
        return this.handleRevoke(request);
      case "/throttle":
        return this.handlePairInitThrottle();
      // Pair-by-session-code. `/code` is the one public path (worker.ts's whitelist); the
      // rest are the Worker's and the other instances' internal calls, unreachable from
      // outside for the same reason `/init` is.
      case "/code":
        return this.handleCodeRegister(request);
      case "/code-release":
        return this.handleCodeRelease(request);
      case "/leave":
        return this.handleLeave(request);
      case "/account-view":
        return this.handleAccountView(request);
      case "/account-claim":
        return this.handleAccountClaim(request);
      case "/index-list":
        return this.handleIndexList(request);
      case "/index-claim":
        return this.handleIndexClaim(request);
      case "/index-prune":
        return this.handleIndexPrune(request);
      case "/index-check":
        return this.handleIndexCheck(request);
      case "/bucket":
        return this.handleBucket(request);
      case "/index-register":
        return this.handleIndexRegister(request);
      case "/index-clear":
        return this.handleIndexClear(request);
      case "/index-resolve":
        return this.handleIndexResolve(request);
      case "/index-revoke":
        return this.handleIndexRevoke();
      // GitHub sign-in through the browser: internal like the rest of this block, and for the
      // same reason out of PUBLIC_SESSION_SUBPATHS.
      case "/oauth-put":
        return this.handleOauthPut(request);
      case "/oauth-take":
        return this.handleOauthTake();
      default:
        return jsonResponse(404, { error: "not found" });
    }
  }

  private async loadRecord(): Promise<SessionRecord | undefined> {
    const record = await this.ctx.storage.get<SessionRecord>(RECORD_KEY);
    if (record) this.cachedSessionId = record.session_id;
    return record;
  }

  private async saveRecord(record: SessionRecord): Promise<void> {
    this.cachedSessionId = record.session_id;
    await this.ctx.storage.put(RECORD_KEY, record);
  }

  /**
   * Persists `envelope` as the session's most recent hmd->device `state`
   * frame, replacing whatever was stored before — one slot, newest always
   * wins, never a history. `envelope` is already under `MAX_ENVELOPE_BYTES`
   * by the time this is called (handleFrames enforces that first), and the
   * SQLite-backed Durable Object storage this project uses (wrangler.toml's
   * `new_sqlite_classes`) comfortably holds a value that size.
   *
   * Called from handleFrames on every valid `state` frame that reaches this
   * point, whether or not a device was there to receive it live: an
   * undelivered frame is the entire reason this exists (a phone reconnecting
   * with `?device_token=` used to get nothing until hmd's *next* digest
   * change — measured on device at ~170s), and a delivered one is stored
   * too, so a later reconnect is never replayed anything staler than the
   * last live delivery.
   */
  private async storeLastHmdState(envelope: Envelope): Promise<void> {
    const stored: StoredHmdState = { envelope, stored_at: Date.now() };
    await this.ctx.storage.put(LAST_HMD_STATE_KEY, stored);
  }

  /** Clears the stored last-`state` envelope. Called wherever a session ends
   *  (handleRevoke; handlePairingCodeClaim's expired-code and
   *  claim-throttle-exhausted paths, which also set status to "ended") —
   *  `alarm()`'s purge path needs no separate call, since its `deleteAll()`
   *  already wipes every key this or any other session ever wrote. */
  private async clearLastHmdState(): Promise<void> {
    await this.ctx.storage.delete(LAST_HMD_STATE_KEY);
  }

  /**
   * The stored last-`state` envelope eligible for replay to a freshly
   * accepted device socket, or undefined if nothing is stored or nothing
   * qualifies.
   *
   * Replaying it is safe even if the device already saw it: the app's
   * `open()` (src/relay/crypto.ts) rejects any envelope whose `seq` is <= the
   * last one it accepted from that sender *before* it ever attempts to
   * decrypt, so a replayed frame the app has already processed is silently
   * ignored, never double-applied (INV-14/INV-15). That is what makes an
   * unconditional resend on every accept correct, not merely convenient.
   *
   * `minStoredAtMs`, when given, excludes a frame stored strictly before it.
   * handlePairingCodeClaim is the only caller that passes it, with `now` from
   * the instant this claim started — the instant this device becomes bound.
   * INV-3 forbids relaying a `state`/`command` frame to an unclaimed
   * connection; a frame that reached `/frames` while this session was still
   * "pending" was necessarily stored before that instant, and replaying it
   * the moment the claim completes would relay pre-claim data to the newly
   * bound device — exactly what INV-3 forbids, even though the device has
   * since bound by the time of replay.
   *
   * hmd cannot derive a session key, and therefore cannot seal a real
   * `state` frame, before this very claim delivers `device_pubkey` to hmd's
   * own stream (see acceptDeviceSocket's `hmdControlPayload`) — so nothing
   * legitimate is ever actually eligible on this path. The check encodes
   * that reasoning in code rather than relying on hmd's client behaving, and
   * costs nothing on the reconnect path (handleDeviceTokenClaim), which
   * omits it: a reconnect is not a new bind, so whatever is stored was
   * written while this same device was already bound, and is always fair
   * game to resend.
   */
  private async loadReplayableHmdState(minStoredAtMs?: number): Promise<Envelope | undefined> {
    const stored = await this.ctx.storage.get<StoredHmdState>(LAST_HMD_STATE_KEY);
    if (!stored) return undefined;
    if (minStoredAtMs !== undefined && stored.stored_at < minStoredAtMs) return undefined;
    return stored.envelope;
  }

  /**
   * Internal contract, invoked only by worker.ts's `/pair/init` handler
   * against a per-IP instance — never reachable publicly (`throttle` is absent
   * from worker.ts's `PUBLIC_SESSION_SUBPATHS`, and an IP bucket's instance
   * name is not a UUID, so the public `/session/:id/*` route cannot address it
   * at all).
   *
   * Counts one attempt in a sliding window and reports whether it crossed the
   * bound. The bucket re-arms its own purge alarm on every call, so an IP that
   * stops calling reclaims its storage one window later instead of leaving a
   * row behind forever — the throttle must not itself become the unbounded
   * storage growth it exists to prevent.
   */
  private async handlePairInitThrottle(): Promise<Response> {
    const now = Date.now();
    const previous = (await this.ctx.storage.get<number[]>(PAIR_INIT_KEY)) ?? [];
    const { attempts, throttled } = recordAttempt(
      previous,
      now,
      PAIR_INIT_WINDOW_MS,
      PAIR_INIT_MAX_PER_WINDOW
    );
    await this.ctx.storage.put(PAIR_INIT_KEY, attempts);
    await this.armPerCallerPurgeAlarm(now + PAIR_INIT_WINDOW_MS + PURGE_GRACE_MS);
    return jsonResponse(200, { throttled });
  }

  /**
   * Schedules the next storage-reclamation pass. Last writer wins, deliberately:
   * every caller is a state transition that knows its own correct deadline —
   * a bind pushes the deadline out to the device token's expiry, an end pulls
   * it in to a short grace — and `alarm()` re-derives from the record anyway,
   * so an alarm that fires early only costs one re-schedule.
   */
  private async armPurgeAlarm(atMs: number): Promise<void> {
    await this.ctx.storage.setAlarm(atMs);
  }

  /**
   * `armPurgeAlarm` for the instances a caller names rather than a session: a per-IP throttle bucket
   * and a GitHub id's code index. Each is purged one window and a grace after the caller's last
   * request, about two minutes, and a test run leaves hundreds of them behind (a fresh IP per
   * request, a fresh GitHub id per pairing), so the lot falls due while a spec file is still running.
   * A due alarm wakes its object through the test runner's module import, ahead of the running test,
   * and stalls the run (test/code-pair.spec.ts, "the alarms the suite's own pairings arm").
   *
   * `RELAY_PURGE_MIN_DELAY_MS`, when bound, is a floor under the deadline: never sooner than now
   * plus it. Only the vitest suite binds it. A later alarm only delays reclamation, and `alarm()`
   * re-derives its decision from what the instance holds, so nothing is purged that should not be.
   * Unbound, as in production, the deadline is used exactly as given.
   *
   * Applied to those two roles and no other, on purpose: a session's alarm is 5 to 7 minutes out,
   * so it cannot fall due inside a spec file, and a sign-in record's (`oauth-state:`,
   * `oauth-handoff:`) is asserted to the second (test/github-oauth.spec.ts). A floor under either
   * would move a schedule the suite exists to pin.
   */
  private async armPerCallerPurgeAlarm(atMs: number): Promise<void> {
    const floorMs = purgeMinDelayMs(this.env.RELAY_PURGE_MIN_DELAY_MS);
    await this.armPurgeAlarm(floorMs > 0 ? Math.max(atMs, Date.now() + floorMs) : atMs);
  }

  /** Milliseconds of stream idleness before the next `keepalive`. Falls back
   * to the compiled-in default for an absent or nonsensical binding rather
   * than trusting a value that would disable the keepalive entirely. */
  private keepaliveIntervalMs(): number {
    const raw = this.env.RELAY_KEEPALIVE_MS;
    if (raw === undefined) return KEEPALIVE_INTERVAL_MS;
    const parsed = Number(raw);
    if (!Number.isFinite(parsed) || parsed <= 0) return KEEPALIVE_INTERVAL_MS;
    return parsed;
  }

  /** Milliseconds a single `GET /stream` may live. Same fail-safe parse as
   * `keepaliveIntervalMs`: an absent or nonsensical binding falls back to the
   * compiled-in default rather than disabling the bound that keeps an
   * orphaned stream from outliving a deploy. */
  private streamMaxLifetimeMs(): number {
    const raw = this.env.RELAY_STREAM_MAX_LIFETIME_MS;
    if (raw === undefined) return MAX_STREAM_LIFETIME_MS;
    const parsed = Number(raw);
    if (!Number.isFinite(parsed) || parsed <= 0) return MAX_STREAM_LIFETIME_MS;
    return parsed;
  }

  /**
   * "To hmd, by whatever transport is live": the one writer every caller that
   * means "send hmd this" uses — the phone's command in `webSocketMessage`, the
   * `device_bound` in `deliverToHmdStream`, the `session_ended` in
   * `endHmdStream`. `line` is an NDJSON line, trailing "\n" included, because
   * that is how every frame is built and how the held `device_bound` is stored;
   * an hmd WebSocket is sent it as one message without that newline.
   *
   * Newest wins across both transports, and a transport swap is synchronous (see
   * handleStream and acceptHmdSocket), so at most one is ever live: the newest
   * OPEN hmd socket if there is one, else the NDJSON controller. Returns false
   * when nothing could be written to, and the caller says what that means (a
   * dropped phone frame is logged, a `device_bound` is held for the next
   * connection).
   *
   * Never arms a timer: a write to a WebSocket leaves nothing pending, which is
   * what lets the object hibernate with hmd connected. Only the NDJSON
   * primitive below restarts its keepalive.
   */
  private writeToHmd(line: string): boolean {
    const socket = this.liveSocket(HMD_TAG);
    if (socket === undefined) return this.writeToHmdStream(line);
    return this.sendToHmdSocket(socket, line);
  }

  /** One NDJSON line to one hmd socket, as the message it carries. A socket the
   * runtime has already torn down throws on `send`; like `writeToHmdStream`,
   * that is a non-delivery for the caller to act on, not an exception to take
   * the caller's frame down with it. */
  private sendToHmdSocket(socket: WebSocket, line: string): boolean {
    try {
      socket.send(lineToMessage(line));
      return true;
    } catch {
      return false;
    }
  }

  /** The NDJSON-only primitive: one line to hmd's chunked `GET /stream`.
   * Returns false when the line could not be delivered: no stream open, or a
   * controller the runtime has already torn down. That second case is the real
   * one — Cloudflare can close a long-lived chunked response without the
   * stream's `cancel()` ever running, leaving a controller whose `enqueue`
   * throws; before this, that throw escaped `webSocketMessage` and took the
   * phone's frame with it. A failed write drops the stale controller so the
   * next `/stream` starts clean, and deliberately does not re-arm the keepalive
   * (nothing to write to). A successful one restarts the idle timer, so a
   * stream carrying real frames never pays for a keepalive it does not need.
   * Callers that mean "to hmd" use `writeToHmd`; this is for the paths that
   * serve one specific stream — `handleStream`'s flush of the held frame, and
   * the keepalive timer itself. */
  private writeToHmdStream(line: string): boolean {
    const controller = this.hmdStreamController;
    if (!controller) return false;
    try {
      controller.enqueue(new TextEncoder().encode(line));
    } catch {
      this.hmdStreamController = null;
      this.clearKeepalive();
      this.clearStreamLifetime();
      this.announceDetached();
      this.noteHmdSeen();
      return false;
    }
    this.armKeepalive();
    return true;
  }

  /** Ends hmd's current NDJSON `GET /stream` response, if any, and stops its
   * keepalive. Called when a reconnect supersedes an older stream and on
   * revoke — never on an ordinary drop, which leaves the session intact. */
  private closeHmdStream(): void {
    const controller = this.hmdStreamController;
    this.hmdStreamController = null;
    this.clearKeepalive();
    this.clearStreamLifetime();
    if (!controller) return;
    try {
      controller.close();
    } catch {
      // Already closed or errored (client gone, or a runtime-side
      // teardown) — the stream is over either way.
    }
  }

  /** Closes every hmd WebSocket — `closeHmdStream`'s counterpart for the other
   * transport. Re-derived from `getWebSockets`, never from a field: after a
   * hibernation this instance has never seen the sockets it is closing. */
  private closeHmdSockets(code: number, reason: string): void {
    for (const socket of this.ctx.getWebSockets(HMD_TAG)) {
      this.closeSocket(socket, code, reason);
    }
  }

  /**
   * Ends hmd's leg — an NDJSON stream or a WebSocket, whichever is attached —
   * because the SESSION is over, and says why first (INV-38): a plaintext
   * `session_ended` control frame — the shape `handleRevoke` already sends the
   * phone, and one hmd's client already reads as terminal, logging
   * `payload.reason` — then the close. A WebSocket gets the frame as a message,
   * then close code 4001 / `"session ended"`.
   *
   * Before this, a session the relay ended closed hmd's stream with a bare
   * EOF, and the next thing hmd met was `404` from the purged record. On
   * 2026-10-02 that read, twice, as "the relay's own stream-lifetime bound":
   * it was the pairing-expiry purge, 120s after `/pair/init`, of a session no
   * phone ever bound.
   *
   * Not for a close that leaves the session alive — a superseding reconnect
   * and the stream-lifetime bound go through `closeHmdStream` alone, since
   * hmd is expected back — nor for `POST /revoke`, where hmd is the one ending
   * it. With nothing attached there is nobody to tell: nothing is logged.
   */
  private endHmdStream(sessionId: string, reason: SessionEndReason): boolean {
    let told = false;
    if (this.hmdStreamController !== null || this.liveSocket(HMD_TAG) !== undefined) {
      told = this.writeToHmd(sessionEndedLine(sessionId, reason));
      logEvent("session_end_announced", { session_id: sessionId, reason, delivered: told });
    }
    this.closeHmdStream();
    this.closeHmdSockets(CLOSE_SESSION_ENDED, "session ended");
    return told;
  }

  /** (Re)starts the idle timer that writes the next `keepalive`. A no-op
   * with no stream open, which is also what ends the chain: the timer
   * re-arms only via `writeToHmdStream`, and only on a write that landed. */
  private armKeepalive(): void {
    this.clearKeepalive();
    const sessionId = this.cachedSessionId;
    if (!this.hmdStreamController || sessionId === null) return;
    this.keepaliveTimer = setTimeout(() => {
      this.keepaliveTimer = null;
      const payload: KeepalivePayload = { ts: Math.floor(Date.now() / 1000) };
      this.writeToHmdStream(
        JSON.stringify({
          v: 1,
          session_id: sessionId,
          seq: 0,
          sender: "relay",
          type: "keepalive",
          nonce: null,
          ciphertext: null,
          payload,
        }) + "\n"
      );
    }, this.keepaliveIntervalMs());
  }

  private clearKeepalive(): void {
    if (this.keepaliveTimer === null) return;
    clearTimeout(this.keepaliveTimer);
    this.keepaliveTimer = null;
  }

  /** Arms the deadline for the stream at `generation`. The generation guard
   * is the same one `handleStream`'s `cancel()` uses and matters for the same
   * reason: this timer must never end a stream that has already superseded
   * the one that armed it. Cutting hmd off early would be a worse bug than
   * the orphaned stream this bounds. */
  private armStreamLifetime(generation: number): void {
    this.clearStreamLifetime();
    this.streamLifetimeTimer = setTimeout(() => {
      this.streamLifetimeTimer = null;
      if (this.hmdStreamGeneration !== generation) return;
      logEvent("stream_lifetime_expired", {
        session_id: this.cachedSessionId ?? "unknown",
      });
      this.closeHmdStream();
      this.announceDetached();
      this.noteHmdSeen();
    }, this.streamMaxLifetimeMs());
  }

  private clearStreamLifetime(): void {
    if (this.streamLifetimeTimer === null) return;
    clearTimeout(this.streamLifetimeTimer);
    this.streamLifetimeTimer = null;
  }

  /**
   * Whether hmd's leg is attached right now: the NDJSON stream's controller, or an open hmd
   * WebSocket. Re-derived on every call, like every other read of a socket here, because after a
   * hibernation this instance has never seen the sockets it is asked about. `except` names a socket
   * that is going away and must not count even if the runtime still reports it open.
   */
  private hmdOnline(except?: WebSocket): boolean {
    if (this.hmdStreamController !== null) return true;
    return this.socketsNewestFirst(HMD_TAG).some(
      ({ socket }) => socket !== except && socket.readyState === WebSocket.OPEN
    );
  }

  /**
   * Tells the phone whether hmd is attached: one `peer` presence frame to every open phone socket,
   * not only the newest, because delivery-driven superseding (`supersedeOlderSockets`) has not yet
   * said which of two live sockets the app kept, and a frame sent to one it dropped is harmless.
   * Called at every hmd attach and detach. A repeat is harmless: the frame is a level, and a
   * client keeps the last one it saw. A caller that knows better than the socket set can passes
   * `online` (an attach, whose fresh socket the runtime may not yet report open). A socket that is
   * closing is skipped, and a send that throws is not an error: a phone that is gone is no reason
   * to fail the hmd transition that announced it.
   */
  private announcePresence(sessionId: string, online = this.hmdOnline()): void {
    const frame = peerFrame(sessionId, online);
    for (const { socket } of this.socketsNewestFirst(DEVICE_TAG)) {
      if (socket.readyState !== WebSocket.OPEN) continue;
      try {
        socket.send(frame);
      } catch {
        // Torn down between the readyState check and the send: nobody left to tell.
      }
    }
  }

  /** hmd's leg went away somewhere that has only the cached session id to go on — a stream's
   *  `cancel`, a failed write, the lifetime timer. Nothing to say before a record was ever read. */
  private announceDetached(): void {
    if (this.cachedSessionId !== null) this.announcePresence(this.cachedSessionId);
  }

  /** An hmd WebSocket is gone — closed by hmd, errored, or closed by this relay: tell the phone
   *  that hmd is offline, unless another hmd leg is still attached. Then nothing is sent at all: a
   *  superseded socket leaving is no detach, and its replacement already announced the attach. */
  private announceHmdSocketGone(gone: WebSocket, sessionId: string | null | undefined): void {
    if (typeof sessionId !== "string" || this.hmdOnline(gone)) return;
    this.announcePresence(sessionId, false);
  }

  /**
   * Refuses a phone's upgrade in a form a client that cannot read an HTTP status can still read.
   * React Native hides the status of a refused WebSocket handshake — a 404, a 401, a 410 and a dead
   * network all reach the app as an error with no relay close code — so the app retried a pairing
   * that was over, for ever. The upgrade is answered 101 and the socket closed at once with `code`
   * and `reason`, no message first. A plain accept, not a hibernatable one: nothing is kept and
   * there is nothing to wake for.
   *
   * Who may be told what is the caller's order of checks (handleWsUpgrade, handleDeviceTokenClaim):
   * `gone` and `invalid-token` are credential-free and say exactly what the 404 and 401 they
   * replace said, to the same callers; `ended` comes only after the token has verified for this
   * very session, as the 410 did, so a stranger holding only a session id cannot tell a live
   * session from an ended one. Only the reason word is logged, never a credential (INV-8).
   */
  private refuseUpgrade(code: number, reason: RefusedUpgradeReason, sessionId?: string): Response {
    logEvent("upgrade_refused", { session_id: sessionId ?? "unknown", reason });
    const pair = new WebSocketPair();
    const client = pair[0];
    const server = pair[1];
    server.accept();
    server.close(code, reason);
    return new Response(null, { status: 101, webSocket: client });
  }

  private checkBearer(request: Request, record: SessionRecord): boolean {
    const auth = request.headers.get("Authorization") ?? "";
    return timingSafeEqual(auth, `Bearer ${record.relay_session_token}`);
  }

  /** Internal contract, invoked only by worker.ts's `/pair/init` handler via
   * its own direct `stub.fetch("http://do-internal/init", ...)` call — never
   * reachable from a public request, since worker.ts's
   * PUBLIC_SESSION_SUBPATHS whitelist excludes "init" from the set of
   * subpaths it will ever forward here (a public `POST /session/:id/init`
   * now gets a 404 from worker.ts before this Durable Object is even
   * touched). Accepts an optional `pairing_ttl_s` override — production
   * callers never set it (PAIRING_CODE_TTL_S applies); tests use it to construct an
   * already-expired session deterministically, without waiting or mocking
   * the clock. */
  private async handleInit(request: Request): Promise<Response> {
    const body = (await request.json()) as {
      session_id: string;
      pairing_ttl_s?: number;
    };
    const ttlS = body.pairing_ttl_s ?? PAIRING_CODE_TTL_S;
    const now = Date.now();
    const record: SessionRecord = {
      session_id: body.session_id,
      pairing_code: generatePairingCode(),
      pair_exp: now + ttlS * 1000,
      relay_session_token: generateSessionToken(),
      claim_attempts: [],
      status: "pending",
    };
    await this.saveRecord(record);
    // An unclaimed session is the cheap half of the abuse case in finding 7:
    // one Durable Object with a persistent row per `/pair/init`, previously
    // with no reaping path at all. Arm the reclamation pass now, while this is
    // the only thing that has ever written to this instance.
    await this.armPurgeAlarm(record.pair_exp + PURGE_GRACE_MS);
    return jsonResponse(200, {
      session_id: record.session_id,
      pairing_code: record.pairing_code,
      relay_session_token: record.relay_session_token,
      exp: Math.floor(record.pair_exp / 1000),
    });
  }

  /** hmd's laptop leg: `GET /stream`, carrying device-originated `command`
   * frames (and the relay's own control frames) up to hmd, in one of two
   * transports chosen by the request alone. WITHOUT an `Upgrade` header it is
   * the original long-lived chunked response of newline-delimited JSON
   * envelopes, which is also what every client that predates the WebSocket
   * gets. WITH `Upgrade: websocket` it is a hibernatable WebSocket
   * (`acceptHmdSocket`). Auth is the same bearer check on both, and happens
   * first — a refusal is an ordinary JSON response, never an upgrade.
   *
   * Reopening this is routine, not exceptional: the NDJSON stream is expected
   * to be cut periodically (see KEEPALIVE_INTERVAL_MS) and hmd reconnects with
   * backoff. A reconnect supersedes whatever hmd leg was open before, on either
   * transport — an NDJSON stream is closed here rather than left as a
   * ReadableStream nobody will read or finish, an hmd WebSocket is closed with
   * 4002 — so there is never more than one live. Dropping this leg never
   * touches the session: the phone stays bound and connected, and only `POST
   * /revoke` (or pairing expiry before a bind) ends things. */
  private async handleStream(request: Request): Promise<Response> {
    const record = await this.loadRecord();
    if (!record) return jsonResponse(404, { error: "session not found" });
    if (!this.checkBearer(request, record)) {
      if (record.status === "ended") return jsonResponse(401, { error: "session ended" });
      return jsonResponse(401, { error: "missing or invalid bearer token" });
    }

    // Read ahead of the swap below, so nothing is awaited between closing the
    // old stream and installing the new one.
    const pending = await this.ctx.storage.get<string>(PENDING_HMD_CONTROL_KEY);

    if (isWebSocketUpgrade(request)) return this.acceptHmdSocket(record.session_id, pending);

    this.closeHmdStream();
    // Newest wins across transports: an hmd WebSocket still attached is ended too.
    this.closeHmdSockets(CLOSE_SUPERSEDED, "superseded");

    const owner = this;
    const generation = ++this.hmdStreamGeneration;
    const stream = new ReadableStream<Uint8Array>({
      start(controller) {
        owner.hmdStreamController = controller;
        owner.armKeepalive();
        owner.armStreamLifetime(generation);
      },
      cancel() {
        // Only tear down if this is still the live stream — a newer
        // /stream may already have replaced it, and the superseded
        // stream's cancel runs after that swap.
        if (owner.hmdStreamGeneration !== generation) return;
        owner.hmdStreamController = null;
        owner.clearKeepalive();
        owner.clearStreamLifetime();
        owner.announceDetached();
        owner.noteHmdSeen();
      },
    });
    // The `device_bound` held while hmd's stream was down goes out first, and
    // leaves storage only once it has actually been written: a write that
    // failed keeps it for the next stream.
    if (pending !== undefined && this.writeToHmdStream(pending)) {
      await this.ctx.storage.delete(PENDING_HMD_CONTROL_KEY);
    }
    await this.stampHmdSeen();
    // Computed, not assumed: a held frame that failed to write has just dropped this very stream.
    this.announcePresence(record.session_id);
    logEvent("hmd_stream_open", { session_id: record.session_id, transport: "ndjson" });
    return new Response(stream, {
      status: 200,
      headers: { "content-type": "application/x-ndjson", ...SECURITY_HEADERS },
    });
  }

  /**
   * hmd's leg as a hibernatable WebSocket (`GET /stream` with `Upgrade:
   * websocket`; the bearer was checked by `handleStream`). Every message the
   * relay sends hmd on it is one envelope as a text message — byte-identical to
   * the NDJSON line without its newline — and the wire is pinned in
   * relay/contract/wire.json's `stream_ws`.
   *
   * What makes it worth having is what it does NOT do. No response body is held
   * open, no `setTimeout` or `setInterval` is armed — no keepalive, no
   * lifetime — and nothing about the socket is cached on the instance, so the
   * object hibernates between events and the duration meter stops. Everything
   * this needs to find the socket again after a wake is on the socket itself
   * (its tag, and `{ gen, sid }` on its attachment).
   *
   * `pending` is the held `device_bound`, read by the caller before any socket
   * is swapped. It is the first message hmd gets, and leaves storage only once
   * it was actually sent: a send that failed keeps it for the next connection.
   */
  private async acceptHmdSocket(sessionId: string, pending: string | undefined): Promise<Response> {
    // Newest wins across transports: an NDJSON stream still open is ended.
    this.closeHmdStream();

    const generation = this.nextGeneration(HMD_TAG);
    const pair = new WebSocketPair();
    const client = pair[0];
    const server = pair[1];
    this.ctx.acceptWebSocket(server, [HMD_TAG]);
    const attachment: HmdSocketAttachment = { gen: generation, sid: sessionId };
    server.serializeAttachment(attachment);
    await this.stampHmdSeen();
    // The older hmd sockets are ended right here, the rule an NDJSON open has
    // always applied to the stream it replaces. (The phone leg waits for a
    // delivered frame instead — see supersedeOlderSockets — because the app can
    // open a duplicate upgrade and discard it; hmd opens its leg once, on
    // purpose, from one reconnect loop.)
    this.supersedeOlderSockets(HMD_TAG, generation);

    if (pending !== undefined && this.sendToHmdSocket(server, pending)) {
      await this.ctx.storage.delete(PENDING_HMD_CONTROL_KEY);
    }
    // Said outright rather than derived: the socket just accepted is hmd, whatever readyState the
    // runtime reports for a socket it has not yet handed a client.
    this.announcePresence(sessionId, true);
    logEvent("hmd_stream_open", { session_id: sessionId, transport: "ws" });
    return new Response(null, { status: 101, webSocket: client });
  }

  /** hmd's laptop leg: POST of one envelope (`state` or `ack`) to forward to
   * the bound device's WebSocket, byte-identical (relay never touches
   * `ciphertext`/`nonce`). */
  private async handleFrames(request: Request): Promise<Response> {
    const record = await this.loadRecord();
    if (!record) return jsonResponse(404, { error: "session not found" });
    if (!this.checkBearer(request, record)) {
      return jsonResponse(401, { error: "missing or invalid bearer token" });
    }

    const contentLength = request.headers.get("content-length");
    if (contentLength && Number(contentLength) > MAX_ENVELOPE_BYTES) {
      return jsonResponse(413, { error: "frame exceeds 1 MiB limit" });
    }
    const bodyText = await request.text();
    if (new TextEncoder().encode(bodyText).byteLength > MAX_ENVELOPE_BYTES) {
      return jsonResponse(413, { error: "frame exceeds 1 MiB limit" });
    }

    let envelope: unknown;
    try {
      envelope = JSON.parse(bodyText);
    } catch {
      return jsonResponse(400, { error: "invalid JSON" });
    }
    // Provenance, not just shape (finding 1). hmd's bearer token authorises it
    // to speak *as hmd*, and nothing more: a `sender:"relay"` control frame or
    // a `sender:"device"` frame posted here would be forwarded to the phone as
    // if the relay or the phone's peer had sent it. `state` and `ack` are the
    // only frames hmd originates.
    if (!isHmdFrame(envelope)) {
      const rejected = envelope as Record<string, unknown>;
      logEvent("frame_rejected", {
        session_id: record.session_id,
        leg: "hmd",
        reason: "sender_or_type_not_hmd_originated",
        frame_sender: loggableSender(rejected.sender),
        frame_type: loggableType(rejected.type),
      });
      return jsonResponse(400, { error: "invalid envelope" });
    }

    // `key_reveal` is the one plaintext hmd->phone frame and has rules of its own.
    if (envelope.type === "key_reveal") return this.handleKeyReveal(record, envelope);

    // The session's most recent state snapshot, kept for a device that
    // connects (or reconnects) with nobody currently there to receive it
    // live — see storeLastHmdState. Stored regardless of what happens next:
    // whether or not a device socket is open right now, this is the frame a
    // device should see the moment one next connects.
    if (envelope.type === "state") {
      await this.storeLastHmdState(envelope);
    }

    const target = this.liveSocket(DEVICE_TAG);
    if (!target) {
      logEvent("frame_undelivered", {
        session_id: record.session_id,
        reason: "no_device_connected",
      });
      return jsonResponse(200, { ok: true, delivered: false });
    }
    target.send(JSON.stringify(envelope));
    // Only now — with a frame actually on its way to a known-live socket —
    // is it safe to end the older ones. See supersedeOlderSockets.
    this.supersedeOlderSockets(DEVICE_TAG, socketGeneration(target));
    return jsonResponse(200, { ok: true, delivered: true });
  }

  /**
   * hmd's `key_reveal` (INV-44): its public key and commitment nonce, in the clear, to the phone
   * that bound through a code window. Allowed once the session is bound -- hmd only sends it
   * after the `device_bound` that says the bind came via a code, and a frame posted into a
   * session nobody has bound would be replayed at the claim to a phone it was never meant for
   * -- and at most once: a second is refused, so the key a phone was told cannot be swapped
   * after the fact by anyone holding hmd's bearer.
   *
   * Stored as the frame a reconnecting phone is replayed first (`acceptDeviceSocket`), and
   * delivered live if a phone socket is open, like any hmd frame. `isHmdFrame` has already
   * held it to a plaintext envelope; the payload is not read here.
   */
  private async handleKeyReveal(record: SessionRecord, envelope: Envelope): Promise<Response> {
    if (record.status !== "bound") return jsonResponse(409, { error: "session not bound" });
    if ((await this.ctx.storage.get(KEY_REVEAL_KEY)) !== undefined) {
      logEvent("frame_rejected", {
        session_id: record.session_id,
        leg: "hmd",
        reason: "duplicate_key_reveal",
      });
      return jsonResponse(409, { error: "duplicate key_reveal" });
    }
    await this.ctx.storage.put(KEY_REVEAL_KEY, envelope);

    const target = this.liveSocket(DEVICE_TAG);
    if (!target) {
      logEvent("frame_undelivered", { session_id: record.session_id, reason: "no_device_connected" });
      return jsonResponse(200, { ok: true, delivered: false });
    }
    target.send(JSON.stringify(envelope));
    this.supersedeOlderSockets(DEVICE_TAG, socketGeneration(target));
    return jsonResponse(200, { ok: true, delivered: true });
  }

  /** Every socket still attached to this session under `tag` (the phone's or
   *  hmd's), highest generation first. Re-derived from `getWebSockets` on every
   *  call — see `DeviceSocketAttachment` for why none of this may be cached on
   *  the instance. */
  private socketsNewestFirst(tag: string): { socket: WebSocket; gen: number }[] {
    return this.ctx
      .getWebSockets(tag)
      .map((socket) => ({ socket, gen: socketGeneration(socket) }))
      .sort((a, b) => b.gen - a.gen);
  }

  /** The generation to stamp on the socket being accepted right now: one
   *  above every socket currently attached under `tag`. A socket that has left
   *  the set can never rejoin it, so "highest still attached, plus one" is all
   *  the monotonicity the comparisons below need — and it costs no storage
   *  write on the connect path. */
  private nextGeneration(tag: string): number {
    let highest = 0;
    for (const { gen } of this.socketsNewestFirst(tag)) {
      if (gen > highest) highest = gen;
    }
    return highest + 1;
  }

  /**
   * The socket to deliver to under `tag`: the newest one that is open. The
   * account below is the phone leg's, where it was learned the hard way; hmd's
   * WebSocket leg uses the same ranking for the same reasons, and the same
   * helpers.
   *
   * Two live failures are pinned here, and the second is why generations
   * exist at all.
   *
   * This was once `getWebSockets(DEVICE_TAG)[0]`, and that index is what
   * broke a phone that had reconnected. A phone losing Wi-Fi sends no close
   * frame and no TCP reset, so Cloudflare keeps the old socket for as long
   * as its own timeout takes — minutes — while the phone notices immediately
   * and reconnects with `?device_token=`. Every `state` frame then went to
   * `[0]`, the dead one, and `POST /frames` answered `delivered: true` for
   * all of them. Reproduced live against the deployed relay on 2026-09-24:
   * the reconnected socket sat open and silent for 22s while the superseded
   * one took seq 3,4,5,6,7.
   *
   * The fix for that closed *every* tagged socket on each accept, which
   * traded an intermittent failure for a permanent one: a second
   * `/ws?device_token=` upgrade that the app then discarded (a retry, a
   * relaunch racing two connects) closed the socket the app was actually
   * using. Its TCP stayed up, so the phone still showed `live` and still
   * pushed `command` frames up, while this set held nothing open and every
   * frame came back `delivered: false` from then on. Reproduced against a
   * local `wrangler dev` on 2026-09-24, where the in-Durable-Object trace
   * ended at an empty socket set with the phone leg still connected.
   *
   * So: rank by generation, not by position and not by `readyState` alone.
   * `getWebSockets`' ordering is undocumented and a superseded socket can sit
   * in CLOSING for minutes, but the generation says outright which socket the
   * phone connected last — and it says it just as well after a hibernation
   * wake, since it lives on the socket rather than on this instance.
   */
  private liveSocket(tag: string): WebSocket | undefined {
    return this.socketsNewestFirst(tag).find(
      (entry) => entry.socket.readyState === WebSocket.OPEN
    )?.socket;
  }

  /**
   * Ends every socket under `tag` older than generation `liveGen` — the
   * socket-leg counterpart to `closeHmdStream` (which `handleStream` has
   * always called for exactly this reason on hmd's NDJSON leg): one session,
   * one live socket per leg, newest wins. A socket that is already closing or
   * gone is skipped by `closeSocket` — either way it is not the live socket any
   * more, which is all this needs to guarantee.
   *
   * On the phone leg this is deliberately driven by delivery rather than by
   * `acceptDeviceSocket`. An accept only proves a socket was *offered*; a
   * delivered frame proves which socket is being used. Closing on the accept is
   * what let a discarded duplicate upgrade take the app's real socket down with
   * it (see `liveSocket`), and nothing needs it earlier: delivery already
   * refuses to target anything but the newest open socket, so a lingering older
   * one is untidy, never wrong. hmd's leg calls it at its accept instead
   * (`acceptHmdSocket`).
   *
   * Close code 4002 is deliberately distinct from `handleRevoke`'s 4001 —
   * this session is emphatically NOT over, and a client that conflated the
   * two would stop reconnecting after a routine network change.
   */
  private supersedeOlderSockets(tag: string, liveGen: number): void {
    for (const { socket, gen } of this.socketsNewestFirst(tag)) {
      if (gen >= liveGen) continue;
      this.closeSocket(socket, CLOSE_SUPERSEDED, "superseded");
    }
  }

  /** Phone leg: `GET /ws?pairing_code=...&device_pubkey=<base64url 32 bytes>`
   * (first claim) or `?device_token=...` (reconnect). Must be a real `wss://`
   * WebSocket upgrade — checked via Upgrade header presence and an explicit
   * plaintext-scheme signal (INV: "ws without wss -> 400"). `device_pubkey`
   * is validated only on the pairing_code path (handlePairingCodeClaim) —
   * a device_token reconnect already proves the phone bound previously, and
   * hmd already learned its pubkey the first time (INV-7/8: this query
   * string, including both credentials, is never logged). */
  private async handleWsUpgrade(request: Request): Promise<Response> {
    if (!isWebSocketUpgrade(request)) {
      return jsonResponse(400, { error: "expected websocket upgrade" });
    }
    if (isPlaintextUpgrade(request)) {
      return jsonResponse(400, { error: "wss required" });
    }

    const record = await this.loadRecord();
    // No record — purged, or never issued — is told as a close, to every caller and whatever it
    // presents: it says what the 404 said (see refuseUpgrade).
    if (!record) return this.refuseUpgrade(CLOSE_SESSION_ENDED, "gone");

    const url = new URL(request.url);
    const pairingCode = url.searchParams.get("pairing_code");
    const deviceToken = url.searchParams.get("device_token");
    if ((pairingCode && deviceToken) || (!pairingCode && !deviceToken)) {
      return jsonResponse(400, {
        error: "exactly one of pairing_code or device_token is required",
      });
    }

    const devicePubkey = url.searchParams.get("device_pubkey");
    if (deviceToken) {
      return this.handleDeviceTokenClaim(record, deviceToken, devicePubkey);
    }
    return this.handlePairingCodeClaim(record, pairingCode as string, devicePubkey);
  }

  /**
   * Reconnect path. `device_pubkey` is now read here too: a token minted since
   * the finding-6 fix carries the claiming device's public key in its signed
   * claims, and `verifyDeviceToken` refuses the reconnect unless the same key
   * is re-presented — so an exfiltrated token is useless to a holder who
   * cannot also present the bound key.
   *
   * A token minted *before* that change carries no such claim and is accepted
   * with or without the query param, unbound, until its own expiry. That
   * tolerance is mandatory, not cosmetic: a phone paired before the deploy has
   * no way to obtain a bound token except a physical re-scan of a QR that
   * nobody is standing in front of.
   */
  private async handleDeviceTokenClaim(
    record: SessionRecord,
    deviceToken: string,
    devicePubkey: string | null
  ): Promise<Response> {
    const claims = await verifyDeviceToken(
      this.env.RELAY_SIGNING_SECRET,
      deviceToken,
      record.session_id,
      Date.now(),
      devicePubkey
    );
    if (!claims) return this.refuseUpgrade(CLOSE_TOKEN_REJECTED, "invalid-token", record.session_id);
    // After the token, never before: that a session has ended is only told to a holder of a token
    // that verifies for it, as the 410 this replaces was.
    if (record.status === "ended") {
      return this.refuseUpgrade(CLOSE_SESSION_ENDED, "ended", record.session_id);
    }
    // The fix this feature exists for: without this, a phone reconnecting
    // here got nothing until hmd's next digest change — see
    // loadReplayableHmdState for why replaying it unconditionally is safe.
    const replayEnvelope = await this.loadReplayableHmdState();
    // A phone that bound through a code window and dropped before it read hmd's key_reveal
    // must still be handed it (spec 5.5); anything else has none stored.
    const keyReveal = await this.ctx.storage.get<Envelope>(KEY_REVEAL_KEY);
    return this.acceptDeviceSocket(
      record.session_id,
      claims.exp,
      undefined,
      undefined,
      replayEnvelope,
      keyReveal
    );
  }

  /**
   * The relay ends a session no phone ever bound: a late claim found the pairing window lapsed,
   * the claim throttle tripped (INV-4), a listed session's laptop stayed away, or its grant was
   * revoked. hmd is told now, not at the purge; the record stays `ENDED_GRACE_MS` so a late phone
   * meets a truthful `410`.
   */
  private async endUnboundSession(
    record: SessionRecord,
    reason: "pairing-expired" | "claim-throttled" | "ended"
  ): Promise<void> {
    const left = await this.markEnded(record);
    this.endHmdStream(record.session_id, reason);
    await this.forgetSession(record.session_id, left);
  }

  /** Flips the record to `ended` and drops everything a phone could still use, returning what
   *  the account indexes name it by (`forgetSession`). */
  private async markEnded(record: SessionRecord): Promise<{ window?: CodeWindow; listedUnder?: number }> {
    const left = { window: record.code_window, listedUnder: record.roster?.gh_id ?? record.account?.gh_id };
    delete record.code_window;
    delete record.roster;
    delete record.reservation;
    delete record.account;
    record.status = "ended";
    await this.saveRecord(record);
    await this.clearLastHmdState();
    await this.ctx.storage.delete(KEY_REVEAL_KEY);
    // An ended session is dead weight, but not instantly: the grace keeps the record long enough
    // that a phone reconnecting right after gets a truthful 410 rather than a 404 that reads like
    // "wrong session id".
    await this.armPurgeAlarm(Date.now() + ENDED_GRACE_MS);
    return left;
  }

  /** Takes a finished session out of the account indexes that name it: its code entry and, for
   *  one a phone could list, its roster entry. Best effort: it is already over. */
  private async forgetSession(sessionId: string, left: { window?: CodeWindow; listedUnder?: number }): Promise<void> {
    const { window, listedUnder } = left;
    if (window) {
      await this.clearIndexEntry(window.owner_gh_id, sessionId, window.code, window.owner_gh_id === listedUnder);
    }
    if (listedUnder !== undefined && listedUnder !== window?.owner_gh_id) {
      await this.clearIndexEntry(listedUnder, sessionId, undefined, true);
    }
  }

  /** Tells every phone socket why the session is over, then closes it. */
  private closeDeviceSockets(sessionId: string, reason: "revoked" | "device_left", closeReason: string): void {
    for (const socket of this.ctx.getWebSockets(DEVICE_TAG)) {
      try {
        socket.send(
          JSON.stringify({
            v: 1,
            session_id: sessionId,
            seq: 0,
            sender: "relay",
            type: "session_ended",
            nonce: null,
            ciphertext: null,
            payload: { reason },
          })
        );
      } catch {
        // Socket may already be closing -- the close() below still proceeds.
      }
      this.closeSocket(socket, CLOSE_SESSION_ENDED, closeReason);
    }
  }

  /**
   * `POST /leave`: the phone signs out of, or forgets, this session (contract `session_leave`).
   * Its device_token is the credential and the session ends for both sides. Works with the kill
   * switch off: leaving grants nothing.
   */
  private async handleLeave(request: Request): Promise<Response> {
    const record = request.method === "POST" ? await this.loadRecord() : undefined;
    if (!record) return jsonResponse(404, { error: "not found" });
    const auth = request.headers.get("Authorization") ?? "";
    const token = auth.startsWith("Bearer ") ? auth.slice("Bearer ".length) : "";
    if (!(await verifyLeaveToken(this.env.RELAY_SIGNING_SECRET, token, record.session_id, Date.now()))) {
      return jsonResponse(401, { error: "unauthorized" });
    }
    if (record.status === "ended") return jsonResponse(200, { left: true });

    const sessionId = record.session_id;
    const left = await this.markEnded(record);
    this.closeDeviceSockets(sessionId, "device_left", "session ended");
    if (!this.endHmdStream(sessionId, "device_left")) {
      // hmd is away: it reads this when its next stream attaches.
      await this.ctx.storage.put(PENDING_HMD_CONTROL_KEY, sessionEndedLine(sessionId, "device_left"));
    }
    await this.forgetSession(sessionId, left);
    return jsonResponse(200, { left: true });
  }

  private async handlePairingCodeClaim(
    record: SessionRecord,
    pairingCode: string,
    devicePubkey: string | null
  ): Promise<Response> {
    if (record.status !== "pending") return notClaimable();

    const now = Date.now();
    // A listed roster session takes no `/pair/init` code and does not close on its clock.
    if (record.roster) return this.handleReservedClaim(record, pairingCode, devicePubkey, now);
    if (now > record.pair_exp) {
      await this.endUnboundSession(record, "pairing-expired");
      return jsonResponse(410, { error: "pairing code expired" });
    }

    const refused = await this.throttleClaim(record, now);
    if (refused) return refused;

    if (!timingSafeEqual(pairingCode, record.pairing_code)) {
      return jsonResponse(401, { error: "invalid pairing code" });
    }
    if (!isValidDevicePubkey(devicePubkey)) return invalidDevicePubkey();

    // How this phone came by the pairing code, read before the window is cleared: from a
    // released code window, or from the QR. hmd is told, because `code` is what makes it send
    // key_reveal and put the SAS to the laptop user (spec 5.5).
    const window = record.code_window;
    let target = record;
    const grantIat = grantTerms(record).grant_iat;
    if (window?.released === true && grantIat !== undefined) {
      // The release checked the grant and the pass: a revoke since then still counts.
      const refusal = await this.refuseRevoked(window.owner_gh_id, [grantIat, window.pass_iat]);
      if (refusal) return refusal;
      const current = await this.loadRecord();
      if (!current || current.status !== "pending") return notClaimable();
      if (current.code_window?.code !== window.code || !timingSafeEqual(pairingCode, current.pairing_code)) {
        return jsonResponse(401, { error: "invalid pairing code" });
      }
      target = current;
    }
    return this.bindDevice(
      target,
      devicePubkey,
      Date.now(),
      window?.released === true
        ? { via: "code", device_label: window.device_label, gh_login: window.gh_login }
        : { via: "qr" }
    );
  }

  /** The account asked once more, at connect: the refusal to send when one of these (a grant, a
   *  pass) has been revoked, or when the account cannot say; null when neither is so. */
  private async refuseRevoked(ghId: number, iats: (number | undefined)[]): Promise<Response | null> {
    const verdict = await this.askIndex(ghId, "index-check", { iats }).catch(() => null);
    if (verdict?.status === 200) return null;
    if (verdict?.status === 401) return jsonResponse(401, { error: "identity revoked" });
    return accountSyncUnavailable();
  }

  /** INV-4: counts one pairing-code attempt, and ends the session when they come too fast. */
  private async throttleClaim(record: SessionRecord, now: number): Promise<Response | null> {
    const { attempts, throttled } = recordClaimAttempt(record.claim_attempts, now);
    record.claim_attempts = attempts;
    if (throttled) {
      await this.endUnboundSession(record, "claim-throttled");
      return jsonResponse(
        429,
        { error: "too many claim attempts", retry_after_s: CLAIM_THROTTLE_RETRY_AFTER_S },
        { "Retry-After": String(CLAIM_THROTTLE_RETRY_AFTER_S) }
      );
    }
    await this.saveRecord(record);
    return null;
  }

  /**
   * A phone connecting to a listed roster session. Only the code of the live reservation gets in;
   * the account is asked once more whether it has revoked since the release, and the session is
   * read again after asking.
   */
  private async handleReservedClaim(
    record: SessionRecord,
    pairingCode: string,
    devicePubkey: string | null,
    now: number
  ): Promise<Response> {
    const refused = await this.throttleClaim(record, now);
    if (refused) return refused;

    const wrongCode = (): Response => jsonResponse(401, { error: "invalid pairing code" });
    const { roster, reservation } = record;
    if (
      !roster ||
      !reservation ||
      !this.rosterActive(record, now) ||
      now >= reservation.exp_ms ||
      !timingSafeEqual(pairingCode, reservation.pairing_code)
    ) {
      return wrongCode();
    }
    if (!isValidDevicePubkey(devicePubkey)) return invalidDevicePubkey();

    const refusal = await this.refuseRevoked(roster.gh_id, [grantTerms(record).grant_iat, reservation.pass_iat]);
    if (refusal) return refusal;

    const current = await this.loadRecord();
    if (!current || current.status !== "pending" || current.reservation?.pairing_code !== reservation.pairing_code) {
      return wrongCode();
    }
    const { via, device_label, gh_login, gh_id, install_fp } = reservation;
    current.account = { gh_id, install_fp };
    return this.bindDevice(current, devicePubkey, Date.now(), { via, device_label, gh_login, gh_id, install_fp });
  }

  /**
   * The bind itself, however the pairing code was come by: a device_token for this session and
   * device, the window and roster gone (INV-41), and hmd told how the phone got in (`from`).
   */
  private async bindDevice(
    record: SessionRecord,
    devicePubkey: string,
    now: number,
    from: Omit<DeviceBoundToHmdPayload, "device_pubkey" | "bound_at">
  ): Promise<Response> {
    const nowS = Math.floor(now / 1000);
    const exp = nowS + DEVICE_TOKEN_TTL_S;
    // `device_pubkey` goes into the signed claims, so the token is only usable
    // by the device that claimed the code (finding 6). It is the same
    // base64url string the phone sent and hmd is about to receive — the relay
    // never re-encodes it anywhere on this path.
    const deviceToken = await mintDeviceToken(this.env.RELAY_SIGNING_SECRET, {
      session_id: record.session_id,
      role: "device",
      exp,
      device_pubkey: devicePubkey,
    });
    const hmdControl: DeviceBoundToHmdPayload = { device_pubkey: devicePubkey, bound_at: nowS, ...from };
    // INV-41: the window's identifying fields end here, with the pairing window they served.
    const window = record.code_window;
    delete record.code_window;
    delete record.roster;
    delete record.reservation;

    record.status = "bound";
    record.device_token_exp = exp;
    await this.saveRecord(record);
    // The session is now reachable for as long as that token is valid, so the
    // reclamation deadline moves out to match it.
    await this.armPurgeAlarm(exp * 1000 + PURGE_GRACE_MS);

    // See loadReplayableHmdState's own comment: provably never eligible here
    // (hmd cannot have sealed a `state` frame before this exact claim hands
    // it device_pubkey) — but the check is a real comparison against `now`,
    // not a hardcoded skip, so it stays correct if that ever changes.
    const replayEnvelope = await this.loadReplayableHmdState(now);

    const accepted = await this.acceptDeviceSocket(
      record.session_id,
      exp,
      { device_token: deviceToken, exp },
      hmdControl,
      replayEnvelope
    );
    // A window that was registered but never released (a QR scan got here first, or a roster
    // session's, which no release closes) is still in its owner's index; a released one left it
    // at the release. After the claim, so the claim never waits on, or fails with, the index.
    // A roster entry stays: it is what lists the session as `yours`.
    if (window && !window.released) await this.clearIndexEntry(window.owner_gh_id, record.session_id, window.code);
    return accepted;
  }

  private async acceptDeviceSocket(
    sessionId: string,
    tokenExp: number,
    bindPayload?: DeviceBoundToPhonePayload,
    hmdControlPayload?: DeviceBoundToHmdPayload,
    replayEnvelope?: Envelope,
    keyReveal?: Envelope
  ): Promise<Response> {
    // hmd's half goes first because it is the one step here that can fail (a
    // storage write, when hmd's leg is down). Failing after the socket was
    // accepted would leave one the phone never received — a ghost that
    // `liveSocket` ranks newest and delivers hmd's frames into.
    if (hmdControlPayload) {
      await this.deliverToHmdStream(sessionId, hmdControlPayload);
    }

    // Newest device socket wins, and this is where "newest" is recorded:
    // one above every generation currently attached, written onto the socket
    // so `liveSocket` can rank it against the others without this
    // instance remembering anything (see DeviceSocketAttachment). Nothing
    // already attached is closed here — see supersedeOlderSockets for
    // why that has to wait for a delivered frame.
    const generation = this.nextGeneration(DEVICE_TAG);

    const pair = new WebSocketPair();
    const client = pair[0];
    const server = pair[1];
    this.ctx.acceptWebSocket(server, [DEVICE_TAG]);
    const attachment: DeviceSocketAttachment = {
      gen: generation,
      token_exp: tokenExp,
      sid: sessionId,
    };
    server.serializeAttachment(attachment);
    if (bindPayload) {
      server.send(
        JSON.stringify({
          v: 1,
          session_id: sessionId,
          seq: 0,
          sender: "relay",
          type: "device_bound",
          nonce: null,
          ciphertext: null,
          payload: bindPayload,
        })
      );
    }
    if (keyReveal) {
      // First of everything replayed: a state frame is sealed under the key this frame lets
      // the phone derive, so it cannot be opened until this has been read.
      server.send(JSON.stringify(keyReveal));
      logEvent("key_reveal_replayed", { session_id: sessionId });
    }
    if (replayEnvelope) {
      // Always after device_bound, never before: a frame sealed under a
      // session key the app derives only once it has processed device_bound
      // cannot yet be opened by a socket that has not seen device_bound. On
      // a reconnect (bindPayload absent) there is no such ordering
      // constraint — the app has been bound since its original claim.
      server.send(JSON.stringify(replayEnvelope));
      logEvent("state_replayed", { session_id: sessionId, seq: replayEnvelope.seq });
    }
    // Last, so the order a phone has always seen (device_bound, key_reveal, the replayed state) is
    // unchanged. A replayed state is hmd's last word, not proof that hmd is here; this is what lets
    // the phone tell the two apart.
    server.send(peerFrame(sessionId, this.hmdOnline()));
    return new Response(null, { status: 101, webSocket: client });
  }

  /** Writes device_bound's hmd-facing payload (device_pubkey, bound_at) to
   * hmd's leg — an NDJSON line or a WebSocket message, whichever is live — as a
   * plaintext control frame: the one frame this relay ever holds back (see
   * PENDING_HMD_CONTROL_KEY). If hmd isn't connected yet, this parks the
   * encoded line in storage until handleStream or acceptHmdSocket flushes it,
   * rather than dropping it because no one is currently listening (unlike a
   * `state`/`command`/`ack` frame's fire-once `/frames` semantics, this control
   * frame's only delivery describes a one-time event that already happened and
   * must eventually reach hmd). In storage rather than memory because nothing
   * keeps this object resident while hmd is away. */
  private async deliverToHmdStream(
    sessionId: string,
    payload: DeviceBoundToHmdPayload
  ): Promise<void> {
    const line =
      JSON.stringify({
        v: 1,
        session_id: sessionId,
        seq: 0,
        sender: "relay",
        type: "device_bound",
        nonce: null,
        ciphertext: null,
        payload,
      }) + "\n";
    if (!this.writeToHmd(line)) {
      await this.ctx.storage.put(PENDING_HMD_CONTROL_KEY, line);
    }
  }

  /** hmd-initiated kill switch (INV-29/30): ends the session, closes the
   * device's socket with 4001, and — since `status` becomes "ended" — makes
   * every future claim attempt (even with the original correct pairing_code
   * or a previously-valid device_token) return 410. */
  private async handleRevoke(request: Request): Promise<Response> {
    const record = await this.loadRecord();
    if (!record) return jsonResponse(404, { error: "session not found" });
    if (!this.checkBearer(request, record)) {
      return jsonResponse(401, { error: "missing or invalid bearer token" });
    }

    const left = await this.markEnded(record);
    this.closeDeviceSockets(record.session_id, "revoked", "revoked");

    // hmd's GET /stream leg (handleStream, above) is a long-lived response
    // this Durable Object otherwise never ends on its own. A revoked session
    // is fully over — this is the ONLY path that ends it deliberately, and
    // the only one that stops the keepalive for good. An ordinary stream
    // drop must never come through here: hmd is expected back. An hmd
    // WebSocket is closed the same way, 4001 / "revoked", with no message
    // first: hmd is the one ending it, as the NDJSON stream is told nothing.
    this.closeHmdStream();
    this.closeHmdSockets(CLOSE_SESSION_ENDED, "revoked");

    // Last, and best effort: the revoke is already done and answered for, and an index entry
    // that lingers is dead on arrival (a release or a view behind it finds nothing).
    await this.forgetSession(record.session_id, left);

    return jsonResponse(200, { ok: true });
  }

  // ------------------------------------------------------------------------------------------
  // Pair by session code (spec 5.3-5.4, 6.2). One class, three roles: this block is the
  // session's own half (`/code`, `/code-release`), the index role of a `code-index:<gh_id>`
  // instance (`/index-*`) and the per-IP bucket (`/bucket`) -- the same single-class,
  // no-migration choice the `/pair/init` throttle bucket made.
  // ------------------------------------------------------------------------------------------

  /**
   * hmd registers a code window for this session: `POST /code`, the session's bearer. The order
   * of the checks is the contract's (relay/contract/code-pair.json, `session_code.check_order`).
   *
   * Nothing from before an `await` on GitHub or another instance is trusted after it: the
   * record is read again, as the last read before the write, because a phone can bind the
   * session while the laptop's token is being checked, and writing back a stale `pending`
   * would un-bind it.
   */
  private async handleCodeRegister(request: Request): Promise<Response> {
    const record = await this.loadRecord();
    if (!record) return jsonResponse(404, { error: "session not found" });
    if (!this.checkBearer(request, record)) return jsonResponse(401, { error: "unauthorized" });

    const now = Date.now();
    // A listed session's window stays open past `pair_exp` for the laptop that renews its listing.
    if (record.status !== "pending" || (now > record.pair_exp && !this.rosterActive(record, now))) {
      return notClaimable();
    }

    const { attempts, throttled } = recordAttempt(
      record.code_register_attempts ?? [],
      now,
      CODE_REGISTER_WINDOW_MS,
      CODE_REGISTER_MAX_PER_WINDOW
    );
    record.code_register_attempts = attempts;
    await this.saveRecord(record);
    if (throttled) return throttledResponse("too many code registrations", CODE_REGISTER_RETRY_AFTER_S);

    const read = await readJsonObject(request);
    if (!read.ok) return read.response;
    const { code, hmd_commit: hmdCommit } = read.body;
    if (!isValidSessionCode(code)) return jsonResponse(400, { error: "invalid code" });
    if (decodeFixedBase64Url(hmdCommit, 32) === null) return jsonResponse(400, { error: "invalid hmd_commit" });
    const registrant = await this.identifyRegistrant(read.body, record, now);
    if (registrant instanceof Response) return registrant;
    const { id: ownerId, login, offer } = registrant;

    // The write: read again, check again, then no await until it is saved.
    const current = await this.loadRecord();
    const at = Date.now();
    if (!current || current.status !== "pending" || (at > current.pair_exp && !(offer && this.rosterActive(current, at)))) {
      return notClaimable();
    }
    // INV-40: a window that has been released stays released. Registering over it would hand
    // the same session to a second phone.
    if (current.code_window?.released) return notClaimable();
    const before = { code_window: current.code_window, roster: current.roster, reservation: current.reservation };
    current.code_window = {
      code,
      owner_gh_id: ownerId,
      hmd_commit: hmdCommit as string,
      released: false,
      ...(offer && { deny_installs: offer.deny_installs, grant_iat: offer.grant.iat }),
    };
    delete current.reservation;
    if (offer) {
      current.roster = {
        gh_id: ownerId,
        gh_login: login,
        laptop_id: offer.grant.laptop_id,
        slot: offer.slot,
        repo_ref: offer.repo_ref,
        deny_installs: offer.deny_installs,
        grant_iat: offer.grant.iat,
        grant_exp: offer.grant.exp * 1000,
        registered_at: before.roster?.gh_id === ownerId ? before.roster.registered_at : Math.floor(at / 1000),
      };
    } else {
      delete current.roster;
    }
    await this.saveRecord(current);
    // Heard from before the listing can be seen: a view landing between the two must not find a
    // session nobody was ever heard from, and end it.
    if (offer) await this.ctx.storage.put(HMD_SEEN_KEY, at);

    const { session_id: sessionId, pair_exp: pairExp, roster } = current;
    const registered = await this.askIndex(ownerId, "index-register", {
      code,
      session_id: sessionId,
      exp: pairExp,
      roster: roster && {
        slot: roster.slot,
        repo_ref: roster.repo_ref,
        laptop_id: roster.laptop_id,
        registered_at: roster.registered_at,
        until: roster.grant_exp,
        iat: roster.grant_iat,
      },
    });
    if (registered.status !== 200) {
      await this.restoreRegistration(code, ownerId, before);
      if (offer && registered.status === 401) return laptopGrantInvalid();
      if (offer && registered.status !== 409) return accountSyncUnavailable();
      return jsonResponse(409, { error: "code in use by another open window" });
    }
    const listed = offer !== undefined && ((await registered.json()) as { account: boolean }).account;

    const previous = before.code_window;
    if (previous && (previous.code !== code || previous.owner_gh_id !== ownerId)) {
      await this.clearIndexEntry(previous.owner_gh_id, sessionId, previous.code);
    }
    // A listing under another account, replaced by this registration: off that account's roster.
    if (before.roster && before.roster.gh_id !== ownerId) {
      await this.clearIndexEntry(before.roster.gh_id, sessionId, undefined, true);
    }

    // The clock this session closes on: a listed one only when its laptop stays away.
    const latest = await this.loadRecord();
    if (latest?.status === "pending") {
      if (offer && !listed) {
        delete latest.roster;
        await this.saveRecord(latest);
      }
      if (latest.roster) {
        await this.armPurgeAlarm(Date.now() + ROSTER_OFFLINE_TTL_MS);
      } else if (before.roster) {
        await this.armPurgeAlarm(latest.pair_exp + PURGE_GRACE_MS);
      }
    }

    logEvent("code_window_registered", { session_id: sessionId });
    if (!offer) return jsonResponse(200, { code, gh_login: login, exp: Math.floor(pairExp / 1000) });
    // `transport` says how many listed sessions keep their Durable Object resident (ndjson).
    if (listed) logEvent("roster_registered", { session_id: sessionId, transport: this.hmdTransport() });
    const exp = listed ? offer.grant.exp : Math.floor(pairExp / 1000);
    return jsonResponse(200, { code, gh_login: login, gh_id: ownerId, exp, account: listed });
  }

  /**
   * Who is registering: the laptop's own GitHub token, asked of GitHub (the ordinary window), or
   * its grant together with the roster to list the session under. Exactly one of the two.
   */
  private async identifyRegistrant(
    body: Record<string, unknown>,
    record: SessionRecord,
    now: number
  ): Promise<
    | { id: number; login: string; offer?: Pick<Roster, "slot" | "repo_ref" | "deny_installs"> & { grant: LaptopGrantClaims } }
    | Response
  > {
    const { gh_token: ghToken, laptop_grant: laptopGrant, roster } = body;
    const oneOf = (): Response => jsonResponse(400, { error: "one of gh_token or laptop_grant required" });
    const invalidRoster = (): Response => jsonResponse(400, { error: "invalid roster" });

    if (laptopGrant === undefined) {
      if (roster !== undefined) return ghToken === undefined ? oneOf() : invalidRoster();
      if (typeof ghToken !== "string" || ghToken.length === 0) {
        return jsonResponse(400, { error: "gh_token required" });
      }
      // Only a grant may renew a session whose pairing window has lapsed.
      if (now > record.pair_exp) return notClaimable();
      if (!isPlausibleGithubToken(ghToken)) return githubFailureResponse("rejected");
      const verdict = await verifyLaptopToken(this.env, ghToken);
      return verdict.ok ? { id: verdict.user.id, login: verdict.user.login } : githubFailureResponse(verdict.reason);
    }

    if (ghToken !== undefined || typeof laptopGrant !== "string" || laptopGrant.length === 0) return oneOf();
    if (!accountSyncEnabled(this.env)) return accountSyncDisabled();
    const config = codePairConfig(this.env);
    if (!config) return disabledResponse();
    const offered = parseRosterRequest(roster);
    if (!offered) return invalidRoster();
    const grant = await verifyLaptopGrant(config.identitySecret, laptopGrant, now);
    if (!grant) return laptopGrantInvalid();
    return { id: grant.gh_id, login: grant.gh_login, offer: { ...offered, grant } };
  }

  /** A registration the index refused: put back what the session had, if it still has the window
   *  that was just written. Re-read first, for the usual reason. */
  private async restoreRegistration(
    code: string,
    ownerGhId: number,
    before: Pick<SessionRecord, "code_window" | "roster" | "reservation">
  ): Promise<void> {
    const current = await this.loadRecord();
    const written = current?.code_window;
    if (!current || !written || written.code !== code || written.owner_gh_id !== ownerGhId) return;
    delete current.code_window;
    delete current.roster;
    delete current.reservation;
    if (before.code_window) current.code_window = before.code_window;
    if (before.roster) current.roster = before.roster;
    if (before.reservation) current.reservation = before.reservation;
    await this.saveRecord(current);
  }

  /**
   * Internal, called only by an index instance's `/index-resolve`: release this session's
   * window to `gh_id` (INV-40). Released iff the session is still `pending`, its pairing window
   * has not lapsed, the window is the one asked for (`code`), it belongs to `gh_id`, and it has
   * not been released before -- the last two being the ones that make a window usable by one
   * person, once. The index in front has already looked the code up in `gh_id`'s own namespace;
   * that is a hint, and every check here is made anyway, because this is where a stale or
   * racing hint stops.
   *
   * One answer for every refusal: the index maps it to the one `404` (INV-42). The read, the
   * decision and the write are one storage round with no other `await` between them, so two
   * releases racing for one window cannot both win.
   */
  private async handleCodeRelease(request: Request): Promise<Response> {
    const miss = (): Response => jsonResponse(404, { error: "no open pairing window" });
    let input: unknown;
    try {
      input = await request.json();
    } catch {
      return miss();
    }
    if (typeof input !== "object" || input === null || Array.isArray(input)) return miss();
    const {
      gh_id: ghId,
      gh_login: ghLogin,
      code,
      device_label: deviceLabel,
      install_fp: installFp,
      iat: passIat,
      not_before: notBefore,
    } = input as Record<string, unknown>;
    if (typeof ghId !== "number" || !Number.isSafeInteger(ghId)) return miss();
    if (typeof ghLogin !== "string" || typeof code !== "string") return miss();
    if (!isValidDeviceLabel(deviceLabel)) return miss();

    const record = await this.loadRecord();
    const window = record?.code_window;
    if (!record || !window) return miss();
    if (record.status !== "pending") return miss();
    if (window.code !== code || window.owner_gh_id !== ghId || window.released) return miss();
    // What the laptop's grant registration said holds however the window is released.
    const { deny_installs: denied, grant_iat: grantIat } = grantTerms(record);
    if (grantIat !== undefined && grantRevoked(grantIat, notBefore)) {
      if (record.roster) await this.endUnboundSession(record, "ended");
      return miss();
    }
    // A release that names no install cannot be told from a denied one. `409`: the index keeps
    // the entry, for an install that is not refused.
    if (denied.length > 0 && (typeof installFp !== "string" || denied.includes(installFp))) {
      return jsonResponse(409, { error: "session busy" });
    }
    if (record.roster) {
      return this.releaseRosterWindow(record, record.roster, window.hmd_commit, {
        installFp,
        passIat,
        ghLogin,
        deviceLabel,
      });
    }
    if (Date.now() > record.pair_exp) return miss();
    if (grantIat !== undefined) {
      if (typeof passIat !== "number") return miss();
      window.pass_iat = passIat;
    }

    window.released = true;
    window.device_label = deviceLabel;
    window.gh_login = ghLogin;
    await this.saveRecord(record);
    logEvent("code_window_released", { session_id: record.session_id });
    return jsonResponse(200, {
      session_id: record.session_id,
      pairing_code: record.pairing_code,
      hmd_commit: window.hmd_commit,
      exp: Math.floor(record.pair_exp / 1000),
    });
  }

  /**
   * The typed code on a listed roster session: a reservation for this install instead of the
   * one-shot release, so the session stays claimable if the phone never connects. To the index,
   * `404` means drop the entry and `409` keep it: not for this caller, or not now.
   */
  private async releaseRosterWindow(
    record: SessionRecord,
    roster: Roster,
    hmdCommit: string,
    who: { installFp: unknown; passIat: unknown; ghLogin: string; deviceLabel: string }
  ): Promise<Response> {
    const miss = (): Response => jsonResponse(404, { error: "no open pairing window" });
    const held = (): Response => jsonResponse(409, { error: "session busy" });
    const { installFp, passIat } = who;
    if (typeof installFp !== "string" || typeof passIat !== "number") return miss();
    // Switched off, a listed session is inert, not gone.
    if (!accountSyncEnabled(this.env)) return held();
    const now = Date.now();
    if (now >= roster.grant_exp) return miss();
    if (await this.expireAbandoned(record, await this.hmdLiveness(now), now)) return miss();
    if (heldByAnother(record, installFp, now)) return held();
    const released = await this.reserve(
      record,
      hmdCommit,
      {
        install_fp: installFp,
        gh_id: roster.gh_id,
        gh_login: who.ghLogin,
        device_label: who.deviceLabel,
        via: "code",
        pass_iat: passIat,
      },
      now
    );
    logEvent("code_window_released", { session_id: record.session_id });
    return jsonResponse(200, { ...released, keep: true });
  }

  /** A fresh pairing code for one install: what both ways into a roster session release. The
   *  caller has decided who is asking; this only writes it down. */
  private async reserve(
    record: SessionRecord,
    hmdCommit: string,
    who: Omit<Reservation, "pairing_code" | "exp_ms">,
    now: number
  ): Promise<{ session_id: string; pairing_code: string; hmd_commit: string; exp: number }> {
    const reservation: Reservation = { ...who, pairing_code: generatePairingCode(), exp_ms: now + CLAIM_RESERVATION_MS };
    record.reservation = reservation;
    await this.saveRecord(record);
    return {
      session_id: record.session_id,
      pairing_code: reservation.pairing_code,
      hmd_commit: hmdCommit,
      exp: Math.floor(reservation.exp_ms / 1000),
    };
  }

  // ------------------------------------------------------------------------------------------
  // GitHub auto-login (account-sessions contract): a session's half of list and claim.
  // ------------------------------------------------------------------------------------------

  /** A listing counts only while the switch is on, the secrets are there and its grant lives. */
  private rosterActive(record: SessionRecord, now: number): boolean {
    if (!accountSyncEnabled(this.env) || codePairConfig(this.env) === null) return false;
    return record.roster !== undefined && now < record.roster.grant_exp;
  }

  private hmdTransport(): "ws" | "ndjson" | "none" {
    if (this.liveSocket(HMD_TAG) !== undefined) return "ws";
    return this.hmdStreamController !== null ? "ndjson" : "none";
  }

  /** Online: hmd's NDJSON stream is open, or an open hmd WebSocket was heard from (its accept, a
   *  registration or a `ping` auto-response) within HMD_LIVE_WINDOW_MS. */
  private async hmdLiveness(now: number): Promise<HmdLiveness> {
    if (this.hmdStreamController !== null) return { online: true, offline_since: null };
    let seen = (await this.ctx.storage.get<number>(HMD_SEEN_KEY)) ?? 0;
    let open = false;
    for (const socket of this.ctx.getWebSockets(HMD_TAG)) {
      seen = Math.max(seen, this.ctx.getWebSocketAutoResponseTimestamp(socket)?.getTime() ?? 0);
      open ||= socket.readyState === WebSocket.OPEN;
    }
    const online = open && now - seen < HMD_LIVE_WINDOW_MS;
    return { online, offline_since: online ? null : Math.floor(seen / 1000) };
  }

  /** Notes when hmd was last heard from, for the sessions a phone asks about (listed, or bound
   *  through the account); any other session writes nothing. */
  private async stampHmdSeen(at: number = Date.now()): Promise<void> {
    const record = await this.loadRecord();
    if (!record || record.status === "ended" || !(record.roster || record.account)) return;
    const seen = (await this.ctx.storage.get<number>(HMD_SEEN_KEY)) ?? 0;
    if (at > seen) await this.ctx.storage.put(HMD_SEEN_KEY, at);
  }

  /** `stampHmdSeen` from a callback that cannot wait for it. */
  private noteHmdSeen(): void {
    this.stampHmdSeen().catch(() => {
      logEvent("hmd_seen_stamp_failed", { session_id: this.cachedSessionId ?? "unknown" });
    });
  }

  /** Ends an unbound listed session hmd has been away from too long; true when it did. */
  private async expireAbandoned(record: SessionRecord, live: HmdLiveness, now: number): Promise<boolean> {
    if (live.offline_since === null || now - live.offline_since * 1000 < ROSTER_OFFLINE_TTL_MS) return false;
    await this.endUnboundSession(record, "pairing-expired");
    return true;
  }

  /**
   * Internal, from `/account/sessions`: what this session is to one phone of one account. `gone`
   * takes it off that account's roster; `hidden` leaves it there unshown.
   */
  private async handleAccountView(request: Request): Promise<Response> {
    const input = await this.internalBody(request);
    const { gh_id: ghId, install_fp: installFp, not_before: notBefore } = input ?? {};
    const answer = (
      view: "open" | "yours" | "hidden" | "gone",
      live: HmdLiveness = { online: false, offline_since: null }
    ): Response => jsonResponse(200, { view, ...live });
    if (typeof ghId !== "number" || typeof installFp !== "string") return answer("hidden");

    const record = await this.loadRecord();
    const now = Date.now();
    if (!record || record.status === "ended") return answer("gone");
    if (record.status === "bound") {
      if (record.account?.gh_id !== ghId) return answer("gone");
      return answer(record.account.install_fp === installFp ? "yours" : "hidden", await this.hmdLiveness(now));
    }
    const roster = record.roster;
    if (!roster || roster.gh_id !== ghId || now >= roster.grant_exp) return answer("gone");
    if (grantRevoked(roster.grant_iat, notBefore)) {
      await this.endUnboundSession(record, "ended");
      return answer("gone");
    }
    if (roster.deny_installs.includes(installFp)) return answer("hidden");
    const live = await this.hmdLiveness(now);
    if (await this.expireAbandoned(record, live, now)) return answer("gone");
    return answer("open", live);
  }

  /**
   * Internal, from `/account/claim`: release this session to one phone of its own account. Every
   * reason it is not that phone's to claim is the one `404`. Only storage is awaited between the
   * read and the write, so two claims cannot both win.
   */
  private async handleAccountClaim(request: Request): Promise<Response> {
    const input = await this.internalBody(request);
    const {
      gh_id: ghId,
      gh_login: ghLogin,
      install_fp: installFp,
      device_label: deviceLabel,
      pass_iat: passIat,
      not_before: notBefore,
    } = input ?? {};
    const noSession = (): Response => jsonResponse(404, { error: "no such session" });
    if (
      typeof ghId !== "number" ||
      typeof ghLogin !== "string" ||
      typeof installFp !== "string" ||
      typeof passIat !== "number" ||
      !isValidDeviceLabel(deviceLabel)
    ) {
      return noSession();
    }

    const record = await this.loadRecord();
    const now = Date.now();
    const roster = record?.roster;
    const hmdCommit = record?.code_window?.hmd_commit;
    if (!record || record.status !== "pending" || !roster || !hmdCommit) return noSession();
    const terms = grantTerms(record);
    if (roster.gh_id !== ghId || !this.rosterActive(record, now) || terms.deny_installs.includes(installFp)) {
      return noSession();
    }
    if (grantRevoked(terms.grant_iat, notBefore)) {
      await this.endUnboundSession(record, "ended");
      return noSession();
    }
    const live = await this.hmdLiveness(now);
    if (await this.expireAbandoned(record, live, now)) return noSession();
    if (!live.online) {
      return jsonResponse(409, { error: "laptop offline", retry_after_s: LAPTOP_OFFLINE_RETRY_AFTER_S });
    }
    if (heldByAnother(record, installFp, now)) {
      return jsonResponse(409, { error: "session busy", retry_after_s: CLAIM_RESERVATION_MS / 1000 });
    }
    const released = await this.reserve(
      record,
      hmdCommit,
      { install_fp: installFp, gh_id: ghId, gh_login: ghLogin, device_label: deviceLabel, via: "account", pass_iat: passIat },
      now
    );
    logEvent("session_claimed", { session_id: record.session_id });
    return jsonResponse(200, released);
  }

  private askIndex(ghId: number, path: string, body: Record<string, unknown>): Promise<Response> {
    return indexStub(this.env, ghId).fetch(`http://do-internal/${path}`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(body),
    });
  }

  /** Removes a session's entries from one account's index: the code `code`, and with `roster` its
   *  listing. Best effort and never fatal: it is called on the way out of something that has
   *  already happened, and what is left behind grants nothing. */
  private async clearIndexEntry(ghId: number, sessionId: string, code?: string, roster?: boolean): Promise<void> {
    try {
      await this.askIndex(ghId, "index-clear", { session_id: sessionId, code, roster });
    } catch {
      logEvent("code_index_clear_failed", { session_id: sessionId });
    }
  }

  /** One per-IP bucket's attempt (`identity-throttle:<ip>`, `pair-code-throttle:<ip>`): the
   *  Worker supplies the limit, the instance's name is the bucket. Reclaims itself one window
   *  after the IP's last request, like the `/pair/init` bucket. */
  private async handleBucket(request: Request): Promise<Response> {
    let params: Record<string, unknown>;
    try {
      params = (await request.json()) as Record<string, unknown>;
    } catch {
      return jsonResponse(400, { error: "invalid json" });
    }
    const { max, window_ms: windowMs } = params;
    if (typeof max !== "number" || typeof windowMs !== "number" || !(max > 0) || !(windowMs > 0)) {
      return jsonResponse(400, { error: "invalid bucket" });
    }
    const now = Date.now();
    const previous = (await this.ctx.storage.get<number[]>(BUCKET_KEY)) ?? [];
    const { attempts, throttled } = recordAttempt(previous, now, windowMs, max);
    await this.ctx.storage.put(BUCKET_KEY, attempts);
    await this.armPerCallerPurgeAlarm(now + windowMs + PURGE_GRACE_MS);
    return jsonResponse(200, { throttled });
  }

  // -- the index role: a `code-index:<gh_id>` instance (state and rules: src/code-index.ts) --

  private async loadIndex(nowMs: number): Promise<CodeIndexState> {
    const state = (await this.ctx.storage.get<CodeIndexState>(CODE_INDEX_KEY)) ?? emptyIndex();
    pruneIndex(state, nowMs);
    return state;
  }

  /** Writes the index and sets the alarm that reclaims it once nothing in it matters. An index
   *  with nothing left in it is not written at all: an empty object with no alarm would be
   *  storage nobody ever reclaims. */
  private async saveIndex(state: CodeIndexState): Promise<void> {
    const deadline = lastDeadline(state);
    if (deadline === null) {
      await this.ctx.storage.deleteAll();
      return;
    }
    await this.ctx.storage.put(CODE_INDEX_KEY, state);
    await this.armPerCallerPurgeAlarm(deadline + PURGE_GRACE_MS);
  }

  /** Internal: a session opens `code` in this GitHub id's index. 409 if another session of the
   *  same id holds it and has not lapsed. */
  private async handleIndexRegister(request: Request): Promise<Response> {
    const input = await this.internalBody(request);
    const { code, session_id: sessionId, exp, roster } = input ?? {};
    const listing = roster === undefined ? undefined : parseListing(roster);
    if (!isValidSessionCode(code) || typeof sessionId !== "string" || typeof exp !== "number" || listing === null) {
      return jsonResponse(400, { error: "invalid index entry" });
    }
    const inUse = (): Response => jsonResponse(409, { error: "code in use by another open window" });
    const now = Date.now();
    const state = await this.loadIndex(now);
    if (!listing) {
      if (!registerEntry(state, code, sessionId, exp, now)) return inUse();
      // An ordinary window replaces whatever this session was listed as.
      unlistSession(state, sessionId);
      await this.saveIndex(state);
      return jsonResponse(200, { ok: true });
    }
    const { iat, ...entry } = listing;
    if (revocationUnreadable(state)) return accountSyncUnavailable();
    if (isRevoked(state, iat)) return jsonResponse(401, { error: "identity revoked" });
    // Over the cap the code still works; the session is just not listed.
    const listed = canList(state, sessionId);
    if (!registerEntry(state, code, sessionId, listed ? entry.until : exp, now, entry.slot)) return inUse();
    if (listed) listSession(state, sessionId, entry);
    await this.saveIndex(state);
    return jsonResponse(200, { account: listed });
  }

  /** Internal: a session that has ended, been bound or been revoked takes its entry out. */
  private async handleIndexClear(request: Request): Promise<Response> {
    const input = await this.internalBody(request);
    const { code, session_id: sessionId, roster } = input ?? {};
    if (typeof sessionId !== "string" || (code !== undefined && typeof code !== "string")) {
      return jsonResponse(400, { error: "invalid index entry" });
    }
    const state = await this.loadIndex(Date.now());
    if (code !== undefined) clearEntry(state, code, sessionId);
    if (roster === true) unlistSession(state, sessionId);
    await this.saveIndex(state);
    return jsonResponse(200, { ok: true });
  }

  /** The account-level gate of the phone's two routes: revocation, then the route's own budget.
   *  `null` when the request may go on. */
  private async admitPhone(state: CodeIndexState, iat: number, kind: "list" | "claim", now: number): Promise<Response | null> {
    if (revocationUnreadable(state)) return accountSyncUnavailable();
    if (isRevoked(state, iat)) return jsonResponse(401, { error: "identity revoked" });
    const admitted = admitAccount(state, kind, now);
    await this.saveIndex(state);
    return admitted ? null : throttledResponse("too many account requests", ACCOUNT_RETRY_AFTER_S);
  }

  private async handleIndexList(request: Request): Promise<Response> {
    const iat = (await this.internalBody(request))?.iat;
    if (typeof iat !== "number") return jsonResponse(400, { error: "invalid request" });
    const now = Date.now();
    const state = await this.loadIndex(now);
    const refused = await this.admitPhone(state, iat, "list", now);
    if (refused) return refused;
    const entries = Object.entries(state.roster ?? {}).map(([sessionId, { slot, repo_ref, laptop_id, registered_at }]) => ({
      session_id: sessionId,
      slot,
      repo_ref,
      laptop_id,
      registered_at,
    }));
    return jsonResponse(200, { entries, not_before: state.not_before });
  }

  private async handleIndexClaim(request: Request): Promise<Response> {
    const input = await this.internalBody(request);
    const { iat, session_id: sessionId } = input ?? {};
    if (typeof iat !== "number" || typeof sessionId !== "string") return jsonResponse(400, { error: "invalid request" });
    const now = Date.now();
    const state = await this.loadIndex(now);
    const refused = await this.admitPhone(state, iat, "claim", now);
    if (refused) return refused;
    if (state.roster?.[sessionId] === undefined) return jsonResponse(404, { error: "no such session" });
    return jsonResponse(200, { not_before: state.not_before });
  }

  /** Sessions that answered `gone` to a view: off the roster, and their codes with them. */
  private async handleIndexPrune(request: Request): Promise<Response> {
    const ids = (await this.internalBody(request))?.session_ids;
    if (!Array.isArray(ids)) return jsonResponse(400, { error: "invalid request" });
    const gone = new Set(ids.filter((id): id is string => typeof id === "string"));
    const state = await this.loadIndex(Date.now());
    for (const sessionId of gone) unlistSession(state, sessionId);
    for (const [code, entry] of Object.entries(state.codes)) {
      if (gone.has(entry.session_id)) delete state.codes[code];
    }
    await this.saveIndex(state);
    return jsonResponse(200, { ok: true });
  }

  /** Whether passes and grants minted at `iats` still stand, asked at connect. */
  private async handleIndexCheck(request: Request): Promise<Response> {
    const iats = (await this.internalBody(request))?.iats;
    const state = await this.loadIndex(Date.now());
    if (revocationUnreadable(state)) return accountSyncUnavailable();
    if (!Array.isArray(iats) || iats.length === 0 || iats.some((iat) => typeof iat !== "number" || isRevoked(state, iat))) {
      return jsonResponse(401, { error: "identity revoked" });
    }
    return jsonResponse(200, { ok: true });
  }

  /** Internal: `/identity/github/revoke` -- every assertion minted before now is dead. */
  private async handleIndexRevoke(): Promise<Response> {
    const now = Date.now();
    const state = await this.loadIndex(now);
    const notBefore = revokeBefore(state, now);
    await this.saveIndex(state);
    return jsonResponse(200, { not_before: notBefore });
  }

  /**
   * Internal: `/pair/code`, after the Worker has verified the assertion and the proof of
   * possession and so knows `gh_id` is the caller's. In this GitHub id's own index only:
   * revoked sign-in, lockout, throttle -- in that order -- then the lookup, then the session's
   * release. Every way there is nothing to release is the same `404` (INV-42).
   *
   * The attempt is on file before the slow part, and the index is read again after it: the
   * session is another instance and the answer takes a round trip, during which a registration
   * or a second attempt may have changed this one's state. Applying the outcome to the state
   * read before the call would write that change away.
   */
  private async handleIndexResolve(request: Request): Promise<Response> {
    const input = await this.internalBody(request);
    const { code, gh_id: ghId, gh_login: ghLogin, iat, device_label: deviceLabel, install_fp: installFp } = input ?? {};
    const noWindow = (): Response => jsonResponse(404, { error: NO_WINDOW_ERROR });
    if (
      !isValidSessionCode(code) ||
      typeof ghId !== "number" ||
      typeof ghLogin !== "string" ||
      typeof iat !== "number" ||
      !isValidDeviceLabel(deviceLabel)
    ) {
      return noWindow();
    }

    const now = Date.now();
    const state = await this.loadIndex(now);
    if (isRevoked(state, iat)) return jsonResponse(401, { error: "identity revoked" });
    const admission = admitAttempt(state, now);
    await this.saveIndex(state);
    if (!admission.admitted) return throttledResponse("too many attempts", admission.retryAfterS);

    const entry = state.codes[code];
    let released: Record<string, unknown> | null = null;
    // The session keeps its window: a roster release, or one that is not this caller's for now.
    let kept = false;
    if (entry) {
      const answer = await this.env.SESSION.get(this.env.SESSION.idFromName(entry.session_id)).fetch(
        "http://do-internal/code-release",
        {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({
            gh_id: ghId,
            gh_login: ghLogin,
            code,
            device_label: deviceLabel,
            install_fp: installFp,
            iat,
            not_before: state.not_before,
          }),
        }
      );
      if (answer.status === 200) released = (await answer.json()) as Record<string, unknown>;
      kept = answer.status === 409;
    }
    if (released?.keep === true) {
      delete released.keep;
      kept = true;
    }

    const after = await this.loadIndex(Date.now());
    if (entry && !kept) clearEntry(after, code, entry.session_id);
    if (released) recordHit(after);
    else if (!kept) recordMiss(after, Date.now());
    await this.saveIndex(after);
    return released ? jsonResponse(200, released) : noWindow();
  }

  // -- the record role: an `oauth-state:<relay_state>` / `oauth-handoff:<hc>` instance (src/github-oauth.ts) --
  //
  // One record, single use, named by the instance. The Worker owns what is in it and validates
  // every field; this class only keeps it, and only knows `exp`, in epoch seconds, because the
  // alarm and the read both need it.

  /** Internal: stores the record and arms the alarm that reclaims it, `exp` plus the usual grace.
   *  Refuses a body without a numeric `exp`: the one thing this instance cannot do without. */
  private async handleOauthPut(request: Request): Promise<Response> {
    const record = await this.internalBody(request);
    const exp = record?.exp;
    if (record === null || typeof exp !== "number" || !Number.isFinite(exp)) {
      return jsonResponse(400, { error: "invalid oauth record" });
    }
    await this.ctx.storage.put(OAUTH_RECORD_KEY, record);
    await this.armPurgeAlarm(exp * 1000 + PURGE_GRACE_MS);
    return jsonResponse(200, { ok: true });
  }

  /**
   * Internal: the record, once. It is read and deleted in this one request with only storage
   * awaits between -- no network call, no other Durable Object -- so two takes racing for one
   * record cannot both get it: the property both records' single use rests on. It is consumed
   * whatever the caller then does with it, and an aged-out one is deleted and refused all the
   * same: `exp` is checked here on every read, never left to the alarm. A miss answers 404 and
   * writes nothing, so an instance named by a guess stays empty.
   */
  private async handleOauthTake(): Promise<Response> {
    const record = await this.ctx.storage.get<Record<string, unknown>>(OAUTH_RECORD_KEY);
    if (record === undefined) return jsonResponse(404, { error: "no such record" });
    await this.ctx.storage.deleteAll();
    await this.ctx.storage.deleteAlarm();
    if (typeof record.exp !== "number" || record.exp * 1000 <= Date.now()) {
      return jsonResponse(404, { error: "no such record" });
    }
    return jsonResponse(200, record);
  }

  /** An internal call's JSON body as an object, or null: these callers are this relay's own
   *  Worker and instances, but a body that is not what they send is refused like any other. */
  private async internalBody(request: Request): Promise<Record<string, unknown> | null> {
    try {
      const parsed: unknown = await request.json();
      return typeof parsed === "object" && parsed !== null && !Array.isArray(parsed)
        ? (parsed as Record<string, unknown>)
        : null;
    } catch {
      return null;
    }
  }

  /**
   * Every message on either WebSocket leg, routed by the socket's tag: an hmd
   * socket's go to `handleHmdSocketMessage`, everything else is the phone's.
   *
   * The phone leg's inbound path — and, before the 2026-09-24 audit, the
   * relay's single most dangerous line: it re-serialized anything that passed
   * a *structural* check straight into hmd's stream. Four gates now stand
   * between a phone socket and that stream, in cost order.
   */
  async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
    if (this.isHmdSocket(ws)) {
      this.handleHmdSocketMessage(ws, message);
      return;
    }
    if (typeof message !== "string") return;

    // Per-socket state, read once: the session id for the log lines below that
    // are written before the record is read (see DeviceSocketAttachment.sid —
    // a freshly woken instance has no cached id), and the token expiry for
    // gate 4.
    const attachment = socketAttachment(ws);
    const sessionId =
      typeof attachment.sid === "string" ? attachment.sid : (this.cachedSessionId ?? "unknown");

    // 1. INV-16, the half that was only ever enforced on `POST /frames`
    //    (finding 8). Checked before `JSON.parse` so an oversize message is
    //    never parsed, and length-first (see `exceedsEnvelopeCap`) so the
    //    encode inside it is itself bounded.
    if (exceedsEnvelopeCap(message)) {
      logEvent("frame_rejected", {
        session_id: sessionId,
        leg: "device",
        reason: "envelope_exceeds_size_cap",
      });
      this.closeSocket(ws, CLOSE_MESSAGE_TOO_BIG, "frame exceeds size cap");
      return;
    }

    let envelope: unknown;
    try {
      envelope = JSON.parse(message);
    } catch {
      return;
    }

    // 2. Provenance (finding 1). `command` is the only frame a device
    //    originates; `sender:"relay"` control frames forwarded from here were
    //    a full end-to-end break, since hmd re-derives its session key from
    //    any `device_bound` it reads off its stream.
    if (!isDeviceFrame(envelope)) {
      const rejected = envelope as Record<string, unknown>;
      logEvent("frame_rejected", {
        session_id: sessionId,
        leg: "device",
        reason: "sender_or_type_not_device_originated",
        frame_sender: loggableSender(rejected.sender),
        frame_type: loggableType(rejected.type),
      });
      return;
    }

    // 3. INV-9/INV-10 (finding 9): the session's current state, re-read per
    //    frame rather than cached as "this connection was trusted at upgrade".
    //    A `close()` that threw or raced — `handleRevoke`'s catch swallows one
    //    — otherwise leaves a socket whose frames are still forwarded.
    const record = await this.loadRecord();
    if (!record || record.status !== "bound") {
      logEvent("frame_rejected", {
        session_id: record?.session_id ?? sessionId,
        leg: "device",
        reason: "session_not_bound",
      });
      this.closeSocket(ws, CLOSE_SESSION_ENDED, "session ended");
      return;
    }

    // 4. And the token's own expiry, which nothing re-checked once a socket
    //    was open: a phone that never drops would have kept a 30-day
    //    credential working indefinitely.
    const tokenExp = attachment.token_exp;
    if (typeof tokenExp === "number" && Date.now() / 1000 > tokenExp) {
      logEvent("frame_rejected", {
        session_id: record.session_id,
        leg: "device",
        reason: "device_token_expired",
      });
      this.closeSocket(ws, CLOSE_TOKEN_REJECTED, "device token expired");
      return;
    }

    if (this.writeToHmd(JSON.stringify(envelope) + "\n")) return;

    // hmd's leg is down (mid-reconnect, or gone). The frame is dropped,
    // not queued — the same fire-once semantics `POST /frames` reports as
    // `delivered: false` when the phone is absent (relay/README.md's "no
    // persisted frame buffering"). The phone's own `ack` timeout is what
    // surfaces this to the operator (INV-28); the relay does not invent a
    // retry path it has no test for.
    logEvent("frame_undelivered", {
      session_id: record.session_id,
      reason: "no_hmd_stream_connected",
    });
  }

  /**
   * An hmd socket's message. hmd POSTs every frame it sends over HTTP
   * (`POST /frames`), so the only thing it ever sends on this socket is the text
   * `ping`, which the runtime answers itself and which never reaches this
   * handler. What does reach it is therefore either a message that is too big
   * (INV-16, the same cap and the same close as the phone's) or one this relay
   * does not take on this leg — dropped and logged, never forwarded anywhere:
   * hmd is not a source of frames for the phone over this socket.
   */
  private handleHmdSocketMessage(ws: WebSocket, message: string | ArrayBuffer): void {
    if (typeof message !== "string") return;
    const attachment = socketAttachment(ws);
    const sessionId =
      typeof attachment.sid === "string" ? attachment.sid : (this.cachedSessionId ?? "unknown");
    if (exceedsEnvelopeCap(message)) {
      logEvent("frame_rejected", {
        session_id: sessionId,
        leg: "hmd",
        reason: "envelope_exceeds_size_cap",
      });
      this.closeSocket(ws, CLOSE_MESSAGE_TOO_BIG, "frame exceeds size cap");
      // The relay closed hmd's leg itself: the phone is told, whether or not the runtime also
      // reports this close to `webSocketClose` (a repeat is harmless).
      this.announceHmdSocketGone(ws, attachment.sid ?? this.cachedSessionId);
      return;
    }
    logEvent("frame_rejected", {
      session_id: sessionId,
      leg: "hmd",
      reason: "ws_message_unsupported",
    });
  }

  /** The tags `acceptWebSocket` gave `ws` — which leg it is. A socket the
   * runtime no longer knows throws; that reads as "no tags", never as an
   * exception out of a message or close handler. */
  private socketTags(ws: WebSocket): string[] {
    try {
      return this.ctx.getTags(ws);
    } catch {
      return [];
    }
  }

  private isHmdSocket(ws: WebSocket): boolean {
    return this.socketTags(ws).includes(HMD_TAG);
  }

  /** Ends a socket the relay has decided to stop serving, on either leg. Never
   * throws past this boundary: a socket already closing or gone is exactly the
   * state the caller wanted, and a throw here would take its `return` with it. */
  private closeSocket(socket: WebSocket, code: number, reason: string): void {
    try {
      socket.close(code, reason);
    } catch {
      // Already closing or gone — the frame is dropped either way.
    }
  }

  /**
   * Storage reclamation (finding 7). Before this, `SessionDO` wrote its record
   * at bind and deleted it on no path at all — not on revoke, not on pairing
   * expiry — so every `/pair/init`, including one from an unauthenticated
   * abuse loop, left a persistent row behind forever.
   *
   * The deadlines, re-derived from the record on every pass rather than
   * trusted from whenever the alarm was set:
   * - unclaimed → purge once the pairing window plus grace has passed;
   * - unclaimed and listed (roster) → end once hmd has been away 900 s;
   * - bound → keep until the `device_token` that could reconnect it expires;
   * - ended → purge, the short grace having been the alarm's own schedule.
   *
   * A Durable Object instance holding a `/pair/init` throttle bucket rather
   * than a session has no record, and falls through to the same `deleteAll`.
   */
  async alarm(): Promise<void> {
    const record = await this.ctx.storage.get<SessionRecord>(RECORD_KEY);
    const now = Date.now();

    if (record) {
      if (record.status === "bound") {
        const expMs = (record.device_token_exp ?? 0) * 1000;
        // A record written before `device_token_exp` existed gives no honest
        // deadline, so it gets a full TTL from now rather than an early purge
        // — a live paired phone must never lose its session to this pass.
        if (expMs === 0) {
          await this.armPurgeAlarm(now + DEVICE_TOKEN_TTL_S * 1000);
          return;
        }
        if (now < expMs) {
          await this.armPurgeAlarm(expMs + PURGE_GRACE_MS);
          return;
        }
      } else if (record.status === "pending" && this.rosterActive(record, now)) {
        // A listed session does not close on the pairing clock: it goes once hmd has been away
        // ROSTER_OFFLINE_TTL_MS, and until then it is looked at again.
        const live = await this.hmdLiveness(now);
        if (await this.expireAbandoned(record, live, now)) return;
        const since = live.offline_since === null ? now : live.offline_since * 1000;
        await this.armPurgeAlarm(Math.min(since, now) + ROSTER_OFFLINE_TTL_MS);
        return;
      } else if (record.status === "pending" && now <= record.pair_exp) {
        await this.armPurgeAlarm(record.pair_exp + PURGE_GRACE_MS);
        return;
      }

      logEvent("session_purged", { session_id: record.session_id, status: record.status });
      for (const socket of this.ctx.getWebSockets(DEVICE_TAG)) {
        this.closeSocket(socket, CLOSE_SESSION_ENDED, "session ended");
      }
      // hmd is told why before its stream goes (INV-38). Without it, a session
      // nobody bound ended as a bare EOF followed by a 404 — see endHmdStream.
      this.endHmdStream(record.session_id, purgeEndReason(record.status));
      const listedUnder = record.roster?.gh_id ?? record.account?.gh_id;
      if (listedUnder !== undefined) {
        await this.forgetSession(record.session_id, { window: record.code_window, listedUnder });
      }
    } else {
      // An `oauth-state:` / `oauth-handoff:` instance: one record and nothing else. It goes once
      // its `exp` and the grace have passed; an alarm that fires before that (the platform may run
      // one early, and a test does) only re-arms, so a record that is still good is never reclaimed.
      const oauth = await this.ctx.storage.get<{ exp?: unknown }>(OAUTH_RECORD_KEY);
      if (oauth !== undefined) {
        const deadline = typeof oauth.exp === "number" ? oauth.exp * 1000 + PURGE_GRACE_MS : 0;
        if (now < deadline) {
          await this.armPurgeAlarm(deadline);
          return;
        }
      }
      // A `code-index:<gh_id>` instance: not a session, but not a throttle bucket either, and
      // it must not be wiped while it still holds an open window, a lockout or a revoke. What
      // has lapsed goes; the rest stays, with the alarm set for when it too is of no use.
      const index = await this.ctx.storage.get<CodeIndexState>(CODE_INDEX_KEY);
      if (index) {
        pruneIndex(index, now);
        const deadline = lastDeadline(index);
        if (deadline !== null) {
          await this.ctx.storage.put(CODE_INDEX_KEY, index);
          await this.armPerCallerPurgeAlarm(deadline + PURGE_GRACE_MS);
          return;
        }
      }
    }

    await this.ctx.storage.deleteAll();
  }

  async webSocketClose(
    ws: WebSocket,
    code: number,
    _reason: string,
    wasClean: boolean
  ): Promise<void> {
    const record = await this.loadRecord();
    const hmd = this.isHmdSocket(ws);
    if (hmd) await this.stampHmdSeen(this.ctx.getWebSocketAutoResponseTimestamp(ws)?.getTime() ?? Date.now());
    logEvent(hmd ? "hmd_socket_closed" : "device_socket_closed", {
      session_id: record?.session_id ?? "unknown",
      code,
      wasClean,
    });
    // hmd's socket closed with no revoke — a laptop that slept, rebooted or lost its network. Only
    // while the session is bound: a revoke or an end has already told the phone, and closed it.
    if (hmd && record?.status === "bound") this.announceHmdSocketGone(ws, record.session_id);
  }

  async webSocketError(ws: WebSocket, _error: unknown): Promise<void> {
    const record = await this.loadRecord();
    const hmd = this.isHmdSocket(ws);
    if (hmd) await this.stampHmdSeen(this.ctx.getWebSocketAutoResponseTimestamp(ws)?.getTime() ?? Date.now());
    logEvent(hmd ? "hmd_socket_error" : "device_socket_error", {
      session_id: record?.session_id ?? "unknown",
    });
    if (hmd && record?.status === "bound") this.announceHmdSocketGone(ws, record.session_id);
  }
}
