// Shared tooling for relay/test/account.spec.ts (GitHub auto-login, relay/contract/account-sessions.json):
// the laptop's two calls (grant, roster registration), the phone's three (list, claim, leave), direct
// looks at the Durable Object state they leave, and the contract file's rows as assertions. The GitHub
// fake, the sign-in and the socket helpers are code-pair-helpers.ts's.
//
// Not a spec: vitest only collects *.spec.ts / *.test.ts, so this file is imported, never run.
//
// The signed messages, the install fingerprint and the grant's construction are spelled out here from
// the contract, not imported from the relay: a relay that signs or hashes something else fails.

import { SELF, runInDurableObject } from "cloudflare:test";
import { ed25519 } from "@noble/curves/ed25519.js";
import { sha256 } from "@noble/hashes/sha2.js";
import { expect } from "vitest";
import contractJson from "../contract/account-sessions.json";
import { base64UrlDecode, base64UrlEncode } from "../src/pairing";
import type { Env } from "../src/types";
import {
  BASE,
  TEST_DEVICE_PUBKEY,
  claimSocket,
  freshIp,
  indexStub,
  newCommitment,
  nowS,
  pairInit,
  randomCode,
  sessionStub,
  typedEnv,
  type FakeGitHub,
  type FakeUser,
  type Identity,
  type PairInit,
  type Phone,
  type PhoneSocket,
} from "./code-pair-helpers";
import { openHmdSocket, type HmdSocket } from "./hmd-socket";

// --------------------------------------------------------------------------------------------
// The contract file, as assertions
// --------------------------------------------------------------------------------------------

interface Row {
  status: number;
  body: Record<string, unknown>;
  when?: string;
}

interface AccountContract {
  constants: Record<string, number>;
  derivations: {
    install_fp: { vector: { raw_hex: string; out: string } };
    list_pop_message: { vector: { ts: number; out: string } };
    claim_pop_message: { vector: { ts: number; session_id: string; out: string } };
  };
  bindings: Record<string, { match: string; example: string }>;
  errors_common: Row[];
  laptop_grant: { grant_claims: Record<string, unknown>; responses: Row[] };
  session_code_register: { responses: Row[] };
  account_list: { responses: Row[] };
  account_claim: { responses: Row[] };
  session_leave: { responses: Row[] };
  hmd_frames: { device_bound: { payload: Record<string, unknown> } };
}

export const contract = contractJson as unknown as AccountContract;

export type Section =
  | "laptop_grant"
  | "session_code_register"
  | "account_list"
  | "account_claim"
  | "session_leave"
  | "errors_common";

/** Asserts `res` is the section's row with this status (and `error`, where several share it):
 *  an error body is compared whole, a success body by its keys. Returns the parsed body. */
export async function expectContract(
  res: Response,
  section: Section,
  status: number,
  error?: string
): Promise<Record<string, unknown>> {
  const rows = section === "errors_common" ? contract.errors_common : contract[section].responses;
  const candidates = rows.filter((row) => row.status === status && (error === undefined || row.body.error === error));
  expect(candidates.length, `${section} ${status} ${error ?? ""} is a contract row`).toBeGreaterThan(0);
  expect(res.status, `${section}: status`).toBe(status);
  const body = (await res.json()) as Record<string, unknown>;
  if (status === 200) {
    const shapes = candidates.map((row) => Object.keys(row.body).sort().join(","));
    expect(shapes, `${section} ${status} keys`).toContain(Object.keys(body).sort().join(","));
  } else {
    expect(body, `${section} ${status} body`).toEqual(candidates[0]?.body);
  }
  return body;
}

// --------------------------------------------------------------------------------------------
// The laptop
// --------------------------------------------------------------------------------------------

export const newDigest = (): string => base64UrlEncode(crypto.getRandomValues(new Uint8Array(32)));
export const newLaptopId = (): string => base64UrlEncode(crypto.getRandomValues(new Uint8Array(16)));

export interface Grant {
  laptop_grant: string;
  gh_id: number;
  gh_login: string;
  exp: number;
}

export function requestGrant(body: unknown, ip: string = freshIp()): Promise<Response> {
  return SELF.fetch(`${BASE}/identity/github/laptop`, {
    method: "POST",
    headers: { "content-type": "application/json", "CF-Connecting-IP": ip },
    body: typeof body === "string" ? body : JSON.stringify(body),
  });
}

export async function fetchGrant(fake: FakeGitHub, user: FakeUser, laptopId: string = newLaptopId()): Promise<Grant> {
  const res = await requestGrant({ gh_token: fake.laptopToken(user), laptop_id: laptopId });
  expect(res.status, "laptop grant").toBe(200);
  return (await res.json()) as Grant;
}

/** A grant signed the way the relay signs them, with claims of the test's choosing. */
export async function signGrant(
  claims: Record<string, unknown>,
  secret: string = typedEnv.RELAY_IDENTITY_SECRET as string
): Promise<string> {
  const payload = base64UrlEncode(new TextEncoder().encode(JSON.stringify(claims)));
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, [
    "sign",
  ]);
  const signature = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(payload));
  return `${payload}.${base64UrlEncode(new Uint8Array(signature))}`;
}

export const claimsOfGrant = (grant: string): Record<string, unknown> =>
  JSON.parse(new TextDecoder().decode(base64UrlDecode(grant.split(".")[0] as string))) as Record<string, unknown>;

export interface Roster {
  slot: string;
  repo_ref: string;
  deny_installs: string[];
}

export const newRoster = (deny: string[] = []): Roster => ({ slot: newDigest(), repo_ref: newDigest(), deny_installs: deny });

/** `POST /session/:id/code` with whatever body the test names, under the session's bearer. */
export function postCode(init: PairInit, body: Record<string, unknown>): Promise<Response> {
  return SELF.fetch(`${BASE}/session/${init.session_id}/code`, {
    method: "POST",
    headers: { Authorization: `Bearer ${init.relay_session_token}`, "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

export interface RosterSession {
  init: PairInit;
  grant: Grant;
  code: string;
  roster: Roster;
  commit: string;
  laptopId: string;
  hmd: HmdSocket;
}

export interface RosterOptions {
  grant?: Grant;
  laptopId?: string;
  roster?: Roster;
  code?: string;
}

/** A laptop with hmd's WebSocket leg attached and a roster registration the relay accepted. */
export async function openRosterSession(fake: FakeGitHub, user: FakeUser, options: RosterOptions = {}): Promise<RosterSession> {
  const laptopId = options.laptopId ?? newLaptopId();
  const grant = options.grant ?? (await fetchGrant(fake, user, laptopId));
  const init = await pairInit();
  const hmd = await openHmdSocket(BASE, init);
  const code = options.code ?? randomCode();
  const roster = options.roster ?? newRoster();
  const commit = newCommitment().commit;
  const res = await postCode(init, { code, hmd_commit: commit, laptop_grant: grant.laptop_grant, roster });
  expect(res.status, "roster registration").toBe(200);
  expect(((await res.json()) as { account: boolean }).account, "listed").toBe(true);
  return { init, grant, code, roster, commit, laptopId, hmd };
}

// --------------------------------------------------------------------------------------------
// The phone
// --------------------------------------------------------------------------------------------

export const listMessage = (ts: number): Uint8Array => new TextEncoder().encode(`hmd-account-list-v1\n${ts}`);

export const claimMessage = (sessionId: string, ts: number): Uint8Array =>
  new TextEncoder().encode(`hmd-account-claim-v1\n${sessionId}\n${ts}`);

export const signWith = (phone: Phone, message: Uint8Array): string => base64UrlEncode(ed25519.sign(message, phone.seed));

export const installFp = (phone: Phone): string => base64UrlEncode(sha256(base64UrlDecode(phone.pub)));

export interface PhoneRequest {
  ts?: number;
  sig?: string;
  assertion?: string;
  deviceLabel?: unknown;
  ip?: string;
  rawBody?: string;
}

function phonePost(path: string, body: unknown, ip: string | undefined, rawBody?: string): Promise<Response> {
  return SELF.fetch(`${BASE}${path}`, {
    method: "POST",
    headers: { "content-type": "application/json", "CF-Connecting-IP": ip ?? freshIp() },
    body: rawBody ?? JSON.stringify(body),
  });
}

export function listSessions(identity: Identity, request: PhoneRequest = {}): Promise<Response> {
  const ts = request.ts ?? nowS();
  return phonePost(
    "/account/sessions",
    { gh_assertion: request.assertion ?? identity.assertion, ts, sig: request.sig ?? signWith(identity.phone, listMessage(ts)) },
    request.ip,
    request.rawBody
  );
}

export interface ListedSession {
  session_id: string;
  laptop_id: string;
  slot: string;
  repo_ref: string;
  state: string;
  online: boolean;
  offline_since: number | null;
  registered_at: number;
}

export interface Listing {
  gh_id: number;
  gh_login: string;
  poll_after_s: number;
  sessions: ListedSession[];
}

export async function listOk(identity: Identity): Promise<Listing> {
  const res = await listSessions(identity);
  expect(res.status, "list").toBe(200);
  return (await res.json()) as Listing;
}

export function claimSession(identity: Identity, sessionId: string, request: PhoneRequest = {}): Promise<Response> {
  const ts = request.ts ?? nowS();
  return phonePost(
    "/account/claim",
    {
      gh_assertion: request.assertion ?? identity.assertion,
      ts,
      sig: request.sig ?? signWith(identity.phone, claimMessage(sessionId, ts)),
      session_id: sessionId,
      device_label: "deviceLabel" in request ? request.deviceLabel : "Pixel 9",
    },
    request.ip,
    request.rawBody
  );
}

export interface Claim {
  session_id: string;
  pairing_code: string;
  hmd_commit: string;
  exp: number;
}

export async function claimOk(identity: Identity, sessionId: string): Promise<Claim> {
  const res = await claimSession(identity, sessionId);
  expect(res.status, "claim").toBe(200);
  return (await res.json()) as Claim;
}

/** The phone-leg upgrade as the raw response, for the refusals `claimSocket` cannot express. */
export function upgradePhone(sessionId: string, pairingCode: string, devicePubkey: string = TEST_DEVICE_PUBKEY): Promise<Response> {
  return SELF.fetch(`${BASE}/session/${sessionId}/ws?pairing_code=${pairingCode}&device_pubkey=${devicePubkey}`, {
    headers: { Upgrade: "websocket" },
  });
}

export interface Bound {
  phone: PhoneSocket;
  claim: Claim;
  deviceToken: string;
}

/** Claim, connect with the claimed pairing code, and read the phone's `device_bound`. */
export async function claimAndBind(identity: Identity, sessionId: string): Promise<Bound> {
  const claim = await claimOk(identity, sessionId);
  const phone = await claimSocket(sessionId, claim.pairing_code);
  const frame = await phone.next();
  expect(frame?.type, "the phone's device_bound").toBe("device_bound");
  return { phone, claim, deviceToken: (frame?.payload as { device_token: string }).device_token };
}

export function leaveSession(sessionId: string, deviceToken: string, method = "POST"): Promise<Response> {
  return SELF.fetch(`${BASE}/session/${sessionId}/leave`, {
    method,
    headers: { Authorization: `Bearer ${deviceToken}`, "content-type": "application/json" },
    body: method === "POST" ? "{}" : undefined,
  });
}

// --------------------------------------------------------------------------------------------
// Durable Object state
// --------------------------------------------------------------------------------------------

export interface AccountRecord {
  status: string;
  pair_exp: number;
  code_window?: { code: string; released: boolean };
  roster?: { gh_id: number; slot: string };
  reservation?: { pairing_code: string; exp_ms: number; install_fp: string };
  account?: { gh_id: number; install_fp: string };
}

export const accountRecord = (sessionId: string): Promise<AccountRecord | undefined> =>
  runInDurableObject(sessionStub(sessionId), (_instance, state) => state.storage.get<AccountRecord>("state"));

export const patchRecord = (sessionId: string, patch: (record: AccountRecord) => void): Promise<void> =>
  runInDurableObject(sessionStub(sessionId), async (_instance, state) => {
    const record = (await state.storage.get<AccountRecord>("state")) as AccountRecord;
    patch(record);
    await state.storage.put("state", record);
  });

export interface RosterEntry {
  slot: string;
  repo_ref: string;
  laptop_id: string;
  registered_at: number;
  until: number;
}

export interface AccountIndex {
  codes: Record<string, { session_id: string; exp: number }>;
  roster?: Record<string, RosterEntry>;
  not_before?: unknown;
  list_attempts?: number[];
  claim_attempts?: number[];
  miss_streak: number[];
  attempts: number[];
}

export const storedAccountIndex = (ghId: number): Promise<AccountIndex | undefined> =>
  runInDurableObject(indexStub(ghId), (_instance, state) => state.storage.get<AccountIndex>("code_index"));

export const patchIndex = (ghId: number, patch: (index: AccountIndex) => void): Promise<void> =>
  runInDurableObject(indexStub(ghId), async (_instance, state) => {
    const index = (await state.storage.get<AccountIndex>("code_index")) ?? { codes: {}, miss_streak: [], attempts: [] };
    patch(index);
    await state.storage.put("code_index", index);
  });

export const rosterIds = async (ghId: number): Promise<string[]> => Object.keys((await storedAccountIndex(ghId))?.roster ?? {});

/** hmd was last heard from `msAgo` ago (the session's own note of it). */
export const setHmdSeen = (sessionId: string, msAgo: number): Promise<void> =>
  runInDurableObject(sessionStub(sessionId), async (_instance, state) => {
    await state.storage.put("hmd_seen_at", Date.now() - msAgo);
  });

/** hmd's WebSocket was accepted `msAgo` ago and has said nothing since. */
export const ageHmdSockets = (sessionId: string, msAgo: number): Promise<void> =>
  runInDurableObject(sessionStub(sessionId), (_instance, state) => {
    for (const socket of state.getWebSockets("hmd")) {
      socket.serializeAttachment({ ...(socket.deserializeAttachment() as object), at: Date.now() - msAgo });
    }
  });

/** This one session's Durable Object now runs with the kill switch set to `value`. The other
 *  bindings stay reachable through the prototype. */
export const setSessionSwitch = (sessionId: string, value: string): Promise<void> =>
  runInDurableObject(sessionStub(sessionId), (instance) => {
    const target = instance as unknown as { env: Env };
    const switched = Object.create(target.env) as Env;
    Object.defineProperty(switched, "ACCOUNT_SYNC", { value, enumerable: true });
    target.env = switched;
  });

export const alarmAt = (sessionId: string): Promise<number | null> =>
  runInDurableObject(sessionStub(sessionId), (_instance, state) => state.storage.getAlarm());
