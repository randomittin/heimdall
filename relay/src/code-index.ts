// One GitHub id's index of open code windows (pair-by-session-code, spec 5.3 / 5.4) and, for
// GitHub auto-login, its roster: the sessions its laptops have registered for its phones to see
// and claim (docs/superpowers/specs/2026-12-26-github-auto-login.md).
//
// The state below lives in a Durable Object named `code-index:<gh_id>` -- the same SessionDO
// class every throttle bucket uses, for the same reason (a new class needs a migration, and a
// migration is a risk to live sessions for no behavioural gain). The class's handlers read and
// write it; every decision is a pure function of it in this file, so the rules are one place
// and a test can drive them without a Worker.
//
// What the namespacing buys: a code is only ever looked up inside the verified caller's own
// index. A stranger's GitHub id can reach nothing of anyone else's, so there is no existence
// oracle (INV-42) and a 5-character code needs no secrecy of its own. What the index does NOT
// decide is whether a window may be released -- the window's own session does that (INV-40) --
// so an entry here is a hint that is always re-checked behind it.
//
// Retention (INV-41): an entry lives exactly as long as its window (a listed roster session's as
// long as its laptop's grant), counters live a minute or ten, and once they have lapsed the only
// thing left for a GitHub id is `not_before`, and that only until every assertion and grant it
// kills has expired anyway.

import { GH_ASSERTION_TTL_S, LAPTOP_GRANT_TTL_S, recordAttempt } from "./pairing";

export interface IndexEntry {
  session_id: string;
  /** Epoch ms after which the entry means nothing: the window's session's `pair_exp`, or for a
   *  listed roster session its laptop grant's expiry. */
  exp: number;
  /** The roster slot that registered the code, so that the same checkout registering again takes
   *  it over from its older session. Absent on an ordinary window. */
  slot?: string;
}

/** What the account's phones are told about a session a laptop registered. */
export interface RosterEntry {
  slot: string;
  repo_ref: string;
  laptop_id: string;
  /** Epoch seconds. */
  registered_at: number;
  /** Epoch ms: the laptop grant's expiry. */
  until: number;
}

export interface CodeIndexState {
  codes: Record<string, IndexEntry>;
  /** By session id. Absent until a laptop registers one, as are the two counters below, so an
   *  account that never uses auto-login stores exactly what it did before. */
  roster?: Record<string, RosterEntry>;
  /** Epoch seconds. A pass or grant minted before it is revoked (`iat < not_before`). */
  not_before?: number;
  /** Epoch ms of consecutive misses (404s), oldest first, at most `MISS_LOCKOUT_COUNT`. */
  miss_streak: number[];
  /** Epoch ms of recent attempts: the sliding window behind the per-id throttle. */
  attempts: number[];
  /** As `attempts`, for `/account/sessions` and `/account/claim`: each its own budget, and
   *  neither touches the miss lockout. */
  list_attempts?: number[];
  claim_attempts?: number[];
}

/** 10 attempts a minute per GitHub id. */
export const INDEX_ATTEMPTS_MAX = 10;
export const INDEX_ATTEMPTS_WINDOW_MS = 60_000;
export const INDEX_THROTTLE_RETRY_AFTER_S = 60;

/** 10 consecutive misses lock the id out until 600 s after the last of them. */
export const MISS_LOCKOUT_COUNT = 10;
export const MISS_LOCKOUT_MS = 600_000;

/** Contract `account-sessions` constants. */
export const ROSTER_MAX_ENTRIES = 32;
export const ACCOUNT_LIST_MAX_PER_MIN = 60;
export const ACCOUNT_CLAIM_MAX_PER_MIN = 30;
export const ACCOUNT_RETRY_AFTER_S = 15;
const ACCOUNT_WINDOW_MS = 60_000;

/** How long a revoke has to be remembered: the longest life of anything it kills. */
const REVOCATION_RETENTION_S = Math.max(GH_ASSERTION_TTL_S, LAPTOP_GRANT_TTL_S);

export function emptyIndex(): CodeIndexState {
  return { codes: {}, miss_streak: [], attempts: [] };
}

/** Drops what has lapsed. A full streak is a lockout and is judged by its newest miss; a
 *  shorter one is a run of misses that stops counting once it is older than the lockout. */
export function pruneIndex(state: CodeIndexState, nowMs: number): void {
  for (const [code, entry] of Object.entries(state.codes)) {
    if (entry.exp <= nowMs) delete state.codes[code];
  }
  for (const [sessionId, entry] of Object.entries(state.roster ?? {})) {
    if (entry.until <= nowMs) unlistSession(state, sessionId);
  }
  state.attempts = state.attempts.filter((at) => nowMs - at < INDEX_ATTEMPTS_WINDOW_MS);
  for (const field of ["list_attempts", "claim_attempts"] as const) {
    const held = state[field]?.filter((at) => nowMs - at < ACCOUNT_WINDOW_MS);
    if (held && held.length > 0) state[field] = held;
    else delete state[field];
  }
  if (state.miss_streak.length < MISS_LOCKOUT_COUNT) {
    state.miss_streak = state.miss_streak.filter((at) => nowMs - at < MISS_LOCKOUT_MS);
  } else if (nowMs - (state.miss_streak[state.miss_streak.length - 1] as number) >= MISS_LOCKOUT_MS) {
    state.miss_streak = [];
  }
  // A revoke matters only until everything it kills has expired by itself: whatever was minted
  // before `not_before` lapses by `not_before + REVOCATION_RETENTION_S`. After that the marker
  // protects nothing and goes. Kept, `lastDeadline` would go on answering a moment that has
  // passed, and the storage alarm re-armed from it would be due at once and fire again, for ever.
  // An unreadable marker is never dropped: it goes on refusing until a new revoke replaces it.
  if (
    state.not_before !== undefined &&
    !revocationUnreadable(state) &&
    nowMs >= (state.not_before + REVOCATION_RETENTION_S) * 1000
  ) {
    delete state.not_before;
  }
}

/** Opens `code` for `sessionId`. Refused only when ANOTHER session of this GitHub id holds it,
 *  its window has not lapsed and it is not the same roster `slot` (a checkout that starts a new
 *  session takes its own code over); the same session registering again just renews its entry. */
export function registerEntry(
  state: CodeIndexState,
  code: string,
  sessionId: string,
  expMs: number,
  nowMs: number,
  slot?: string
): boolean {
  const held = state.codes[code];
  const sameSlot = slot !== undefined && held?.slot === slot;
  if (held && held.session_id !== sessionId && held.exp > nowMs && !sameSlot) return false;
  state.codes[code] = slot === undefined ? { session_id: sessionId, exp: expMs } : { session_id: sessionId, exp: expMs, slot };
  return true;
}

/** Whether the roster has a place for `sessionId`: it is on it already, or there is room. */
export function canList(state: CodeIndexState, sessionId: string): boolean {
  return state.roster?.[sessionId] !== undefined || Object.keys(state.roster ?? {}).length < ROSTER_MAX_ENTRIES;
}

export function listSession(state: CodeIndexState, sessionId: string, entry: RosterEntry): void {
  state.roster = { ...state.roster, [sessionId]: entry };
}

export function unlistSession(state: CodeIndexState, sessionId: string): void {
  if (!state.roster) return;
  delete state.roster[sessionId];
  if (Object.keys(state.roster).length === 0) delete state.roster;
}

/** Counts one `/account/sessions` or `/account/claim` against this GitHub id; false when it is
 *  over its minute's budget. */
export function admitAccount(state: CodeIndexState, kind: "list" | "claim", nowMs: number): boolean {
  const field = kind === "list" ? "list_attempts" : "claim_attempts";
  const max = kind === "list" ? ACCOUNT_LIST_MAX_PER_MIN : ACCOUNT_CLAIM_MAX_PER_MIN;
  const { attempts, throttled } = recordAttempt(state[field] ?? [], nowMs, ACCOUNT_WINDOW_MS, max);
  state[field] = attempts;
  return !throttled;
}

/** Removes `code`'s entry, but only if it still points at `sessionId`: a renewal may have
 *  handed the code to a newer session in the meantime, and that entry is not this caller's. */
export function clearEntry(state: CodeIndexState, code: string, sessionId: string): void {
  if (state.codes[code]?.session_id === sessionId) delete state.codes[code];
}

export type Admission = { admitted: true } | { admitted: false; retryAfterS: number };

/** Whether this GitHub id may make an attempt now, and the attempt recorded if so. The
 *  lockout is answered first: a locked-out id's further attempts are not counted, so they
 *  neither extend the lockout nor wear out the minute's budget behind it. */
export function admitAttempt(state: CodeIndexState, nowMs: number): Admission {
  if (state.miss_streak.length >= MISS_LOCKOUT_COUNT) {
    const lockedUntil = (state.miss_streak[state.miss_streak.length - 1] as number) + MISS_LOCKOUT_MS;
    if (nowMs < lockedUntil) return { admitted: false, retryAfterS: Math.ceil((lockedUntil - nowMs) / 1000) };
    state.miss_streak = [];
  }
  const { attempts, throttled } = recordAttempt(state.attempts, nowMs, INDEX_ATTEMPTS_WINDOW_MS, INDEX_ATTEMPTS_MAX);
  state.attempts = attempts;
  if (throttled) return { admitted: false, retryAfterS: INDEX_THROTTLE_RETRY_AFTER_S };
  return { admitted: true };
}

export function recordMiss(state: CodeIndexState, nowMs: number): void {
  state.miss_streak = [...state.miss_streak, nowMs].slice(-MISS_LOCKOUT_COUNT);
}

export function recordHit(state: CodeIndexState): void {
  state.miss_streak = [];
}

/** `not_before` becomes the current second, never earlier than it already was. */
export function revokeBefore(state: CodeIndexState, nowMs: number): number {
  const held = revocationUnreadable(state) ? 0 : (state.not_before ?? 0);
  state.not_before = Math.max(held, Math.floor(nowMs / 1000));
  return state.not_before;
}

/** The stored revocation marker is there but is not a time: nobody can say what it revoked. */
export function revocationUnreadable(state: CodeIndexState): boolean {
  return state.not_before !== undefined && !Number.isFinite(state.not_before);
}

/** A pass or grant minted before the last revoke is dead; one minted at or after it is not. With
 *  the marker unreadable every one of them is: nothing is granted on a doubt. */
export function isRevoked(state: CodeIndexState, iat: number): boolean {
  if (state.not_before === undefined) return false;
  return revocationUnreadable(state) || iat < state.not_before;
}

/**
 * The last moment anything in `state` still matters, epoch ms, or `null` when nothing does and
 * the whole object can be reclaimed. The storage alarm is set to this plus a grace.
 */
export function lastDeadline(state: CodeIndexState, nowMs: number = Date.now()): number | null {
  const deadlines: number[] = [];
  for (const entry of Object.values(state.codes)) deadlines.push(entry.exp);
  for (const entry of Object.values(state.roster ?? {})) deadlines.push(entry.until);
  const lastMiss = state.miss_streak[state.miss_streak.length - 1];
  if (lastMiss !== undefined) deadlines.push(lastMiss + MISS_LOCKOUT_MS);
  const lastAttempt = state.attempts[state.attempts.length - 1];
  if (lastAttempt !== undefined) deadlines.push(lastAttempt + INDEX_ATTEMPTS_WINDOW_MS);
  for (const counter of [state.list_attempts, state.claim_attempts]) {
    const last = counter?.[counter.length - 1];
    if (last !== undefined) deadlines.push(last + ACCOUNT_WINDOW_MS);
  }
  if (state.not_before !== undefined) {
    // An unreadable marker is kept (see pruneIndex), so it is re-visited rather than computed with.
    const from = revocationUnreadable(state) ? Math.floor(nowMs / 1000) : state.not_before;
    deadlines.push((from + REVOCATION_RETENTION_S) * 1000);
  }
  return deadlines.length === 0 ? null : Math.max(...deadlines);
}
