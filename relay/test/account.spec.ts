// GitHub auto-login, the relay's side (design: docs/superpowers/specs/2026-12-26-github-auto-login.md,
// wire: relay/contract/account-sessions.json), driven end to end through the real Worker and Durable
// Objects in workerd. GitHub is faked in-process (code-pair-helpers.ts); nothing else is. The `R<n>`
// blocks are the scenarios of spec section 5; the rest hold the rules around them: the kill switch,
// missing secrets, unreadable revocation state, neither pass standing in for the other, and nothing
// secret in a log line.
//
// Real clocks throughout: time that has to pass is arranged by back-dating stored state.

import { SELF, listDurableObjectIds, runDurableObjectAlarm } from "cloudflare:test";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import worker from "../src/worker";
import { base64UrlEncode, installFingerprint } from "../src/pairing";
import type { Env } from "../src/types";
import {
  accountRecord,
  alarmAt,
  claimAndBind,
  claimMessage,
  claimOk,
  claimSession,
  claimsOfGrant,
  contract,
  expectContract,
  fetchGrant,
  installFp,
  leaveSession,
  listMessage,
  listOk,
  listSessions,
  newDigest,
  newLaptopId,
  newRoster,
  openRosterSession,
  patchIndex,
  patchRecord,
  postCode,
  requestGrant,
  rosterIds,
  setHmdSeen,
  setSessionSwitch,
  signGrant,
  signWith,
  storedAccountIndex,
  upgradePhone,
  type Listing,
} from "./account-helpers";
import {
  BASE,
  FakeGitHub,
  HmdLines,
  TEST_DEVICE_PUBKEY,
  claimSocket,
  dumpStorage,
  expectRow,
  freshIp,
  newCommitment,
  newPhone,
  newUser,
  nowS,
  pairCode,
  pairInit,
  randomCode,
  reconnectSocket,
  registerWindow,
  sessionStub,
  signIn,
  sleep,
  typedEnv,
  type FakeUser,
} from "./code-pair-helpers";
import { openHmdSocket, waitFor, withRelayLog, type HmdSocket } from "./hmd-socket";

// Several tests here run a whole flow -- sign-in, grant, registration, claim, bind -- or fill a
// per-minute limit with dozens of requests, each a few Durable Object hops in a real workerd.
vi.setConfig({ testTimeout: 30_000 });

const fake = new FakeGitHub();
beforeEach(() => fake.install());
afterEach(() => fake.uninstall());

/** A laptop with one roster session and the same account's phone, signed in. */
async function ready(user: FakeUser = newUser()) {
  const identity = await signIn(fake, user);
  const session = await openRosterSession(fake, user);
  return { user, identity, session };
}

/** Fills the account's roster, so the next grant registration cannot be listed. */
async function fillRoster(user: FakeUser): Promise<void> {
  await patchIndex(user.id, (index) => {
    index.roster = Object.fromEntries(
      Array.from({ length: contract.constants.ROSTER_MAX_ENTRIES }, () => [
        crypto.randomUUID(),
        {
          slot: newDigest(),
          repo_ref: newDigest(),
          laptop_id: newLaptopId(),
          registered_at: nowS(),
          until: Date.now() + 3_600_000,
        },
      ])
    );
  });
}

/** A grant registration past the roster limit: an ordinary code window, listed nowhere. */
async function openUnlistedSession(user: FakeUser, deny: string[] = []) {
  await fillRoster(user);
  const grant = await fetchGrant(fake, user);
  const init = await pairInit();
  const code = randomCode();
  const res = await postCode(init, registration(grant.laptop_grant, { code, roster: newRoster(deny) }));
  expect(((await res.json()) as { account: boolean }).account, "listed").toBe(false);
  return { init, code };
}

/** The next frame of `type` on hmd's leg, skipping any other; null when none comes. */
async function nextOfType(hmd: HmdSocket, type: string, withinMs = 3000): Promise<Record<string, unknown> | null> {
  const deadline = Date.now() + withinMs;
  for (;;) {
    const frame = await hmd.nextJson(Math.max(0, deadline - Date.now()));
    if (frame === null || frame.type === type) return frame;
  }
}

const payloadOf = (frame: Record<string, unknown> | null): Record<string, unknown> =>
  (frame?.payload ?? {}) as Record<string, unknown>;

const ids = (listing: Listing): string[] => listing.sessions.map((session) => session.session_id);

/** `not_before` is a whole second and only what was minted before it dies: let the second turn. */
async function revokeIdentity(user: FakeUser): Promise<void> {
  await sleep(1100);
  const res = await SELF.fetch(`${BASE}/identity/github/revoke`, {
    method: "POST",
    headers: { "content-type": "application/json", "CF-Connecting-IP": freshIp() },
    body: JSON.stringify({ gh_token: fake.laptopToken(user) }),
  });
  expect(res.status, "identity revoke").toBe(200);
}

/** The Worker's env with some bindings replaced, the way code-pair.spec.ts's config gate does it. */
function envWith(over: Record<string, unknown>): Env {
  return {
    SESSION: typedEnv.SESSION,
    RELAY_SIGNING_SECRET: typedEnv.RELAY_SIGNING_SECRET,
    GITHUB_CLIENT_ID: typedEnv.GITHUB_CLIENT_ID,
    GITHUB_CLIENT_SECRET: typedEnv.GITHUB_CLIENT_SECRET,
    RELAY_IDENTITY_SECRET: typedEnv.RELAY_IDENTITY_SECRET,
    GITHUB_API_BASE: typedEnv.GITHUB_API_BASE,
    ACCOUNT_SYNC: "1",
    ...over,
  } as Env;
}

const post = (path: string, body: unknown): Request =>
  new Request(`${BASE}${path}`, {
    method: "POST",
    headers: { "content-type": "application/json", "CF-Connecting-IP": freshIp() },
    body: JSON.stringify(body),
  });

const ACCOUNT_REQUESTS: [string, () => Request][] = [
  ["laptop grant", () => post("/identity/github/laptop", { gh_token: "gho_x", laptop_id: newLaptopId() })],
  ["account list", () => post("/account/sessions", { gh_assertion: "x", ts: nowS(), sig: "x" })],
  [
    "account claim",
    () =>
      post("/account/claim", {
        gh_assertion: "x",
        ts: nowS(),
        sig: "x",
        session_id: crypto.randomUUID(),
        device_label: "Pixel 9",
      }),
  ],
];

/** A roster registration with a grant, everything else defaulted. */
const registration = (grant: string, over: Record<string, unknown> = {}): Record<string, unknown> => ({
  code: randomCode(),
  hmd_commit: newCommitment().commit,
  laptop_grant: grant,
  roster: newRoster(),
  ...over,
});

// ============================================================================================
// The contract's derivations
// ============================================================================================

describe("contract derivations", () => {
  it("install_fp is the vector: unpadded base64url SHA-256 of the raw install public key", async () => {
    const vector = contract.derivations.install_fp.vector;
    const raw = new Uint8Array(32);
    expect(await installFingerprint(base64UrlEncode(raw))).toBe(vector.out);
    expect(installFp({ seed: raw, pub: base64UrlEncode(raw) })).toBe(vector.out);
  });

  it("the signed messages are the vectors", () => {
    const { list_pop_message: list, claim_pop_message: claim } = contract.derivations;
    expect(new TextDecoder().decode(listMessage(list.vector.ts))).toBe(list.vector.out);
    expect(new TextDecoder().decode(claimMessage(claim.vector.session_id, claim.vector.ts))).toBe(claim.vector.out);
  });
});

// ============================================================================================
// The laptop grant
// ============================================================================================

describe("POST /identity/github/laptop", () => {
  it("answers a 30-day grant bound to the numeric GitHub id, after exactly one GET /user", async () => {
    const user = newUser();
    const laptopId = newLaptopId();
    const token = fake.laptopToken(user);
    const res = await requestGrant({ gh_token: token, laptop_id: laptopId });
    const body = await expectContract(res, "laptop_grant", 200);
    expect(body).toMatchObject({ gh_id: user.id, gh_login: user.login });

    const claims = claimsOfGrant(body.laptop_grant as string);
    const { iat, exp } = claims as { iat: number; exp: number };
    expect(claims).toEqual({
      v: 1,
      role: "laptop",
      gh_id: user.id,
      gh_login: user.login,
      laptop_id: laptopId,
      iat,
      exp,
    });
    expect(Object.keys(claims).sort()).toEqual(Object.keys(contract.laptop_grant.grant_claims).sort());
    expect(Math.abs(iat - nowS())).toBeLessThanOrEqual(5);
    expect(exp - iat).toBe(contract.constants.LAPTOP_GRANT_TTL_S);
    expect(body.exp).toBe(exp);
    expect(fake.calls.map((call) => `${call.method} ${call.path}`)).toEqual(["GET /user"]);
    expect(fake.calls[0]?.authorization).toBe(`Bearer ${token}`);
  });

  it.each([
    ["a laptop_id that is not 16 bytes of base64url", { laptop_id: "short" }, "invalid laptop_id"],
    ["no laptop_id", { laptop_id: undefined }, "invalid laptop_id"],
    ["no gh_token", { gh_token: undefined }, "gh_token required"],
    ["an empty gh_token", { gh_token: "" }, "gh_token required"],
  ])("refuses %s with 400, before asking GitHub", async (_label, over, error) => {
    const res = await requestGrant({ gh_token: fake.laptopToken(newUser()), laptop_id: newLaptopId(), ...over });
    await expectContract(res, "laptop_grant", 400, error);
    expect(fake.calls).toHaveLength(0);
  });

  it("answers 401 for a token GitHub does not know and 502 when GitHub fails", async () => {
    await expectContract(await requestGrant({ gh_token: "gho_nobody_issued_this", laptop_id: newLaptopId() }), "laptop_grant", 401);
    fake.networkErrorOnce("user");
    await expectContract(
      await requestGrant({ gh_token: fake.laptopToken(newUser()), laptop_id: newLaptopId() }),
      "laptop_grant",
      502
    );
  });

  it("shares the identity bucket with the phone's sign-in: the 11th request a minute from one address is 429", async () => {
    const ip = freshIp();
    for (let i = 0; i < 5; i++) {
      await requestGrant({}, ip);
      await SELF.fetch(`${BASE}/identity/github`, {
        method: "POST",
        headers: { "content-type": "application/json", "CF-Connecting-IP": ip },
        body: "{}",
      });
    }
    await expectContract(await requestGrant({ gh_token: fake.laptopToken(newUser()), laptop_id: newLaptopId() }, ip), "laptop_grant", 429);
    expect(fake.calls).toHaveLength(0);
  });

  it("is POST only", async () => {
    expect((await SELF.fetch(`${BASE}/identity/github/laptop`)).status).toBe(404);
  });
});

// ============================================================================================
// Registration with a grant
// ============================================================================================

describe("POST /session/:id/code with a laptop grant and a roster", () => {
  it("lists the session, keeps its code for the grant's life and arms the 900 s roster alarm", async () => {
    const user = newUser();
    const laptopId = newLaptopId();
    const grant = await fetchGrant(fake, user, laptopId);
    const init = await pairInit();
    const code = randomCode();
    const roster = newRoster();
    const res = await postCode(init, registration(grant.laptop_grant, { code, roster }));
    const body = await expectContract(res, "session_code_register", 200);
    expect(body).toEqual({ code, gh_login: user.login, gh_id: user.id, exp: grant.exp, account: true });

    const index = await storedAccountIndex(user.id);
    expect(index?.codes[code]).toMatchObject({ session_id: init.session_id, exp: grant.exp * 1000 });
    expect(index?.roster?.[init.session_id]).toMatchObject({ slot: roster.slot, repo_ref: roster.repo_ref, laptop_id: laptopId });
    expect((await accountRecord(init.session_id))?.roster).toMatchObject({ gh_id: user.id, slot: roster.slot });

    const alarm = (await alarmAt(init.session_id)) as number;
    expect(alarm - Date.now()).toBeGreaterThan(890_000);
    expect(alarm - Date.now()).toBeLessThanOrEqual(900_000);
  });

  it("outlives the pairing window that ends an ordinary session", async () => {
    const { identity, session } = await ready();
    await patchRecord(session.init.session_id, (record) => {
      record.pair_exp = Date.now() - 1000;
    });
    expect(ids(await listOk(identity))).toEqual([session.init.session_id]);
    await claimAndBind(identity, session.init.session_id);
  });

  it("takes no QR pairing_code: only a released reservation connects", async () => {
    const { session } = await ready();
    expect((await upgradePhone(session.init.session_id, session.init.pairing_code)).status).toBe(401);
    expect((await accountRecord(session.init.session_id))?.status).toBe("pending");
  });

  it.each([
    ["both gh_token and laptop_grant", { gh_token: "gho_x" }, "one of gh_token or laptop_grant required"],
    ["neither, with a roster", { laptop_grant: undefined }, "one of gh_token or laptop_grant required"],
    ["a laptop_grant that is not a string", { laptop_grant: 5 }, "one of gh_token or laptop_grant required"],
    ["a grant without a roster", { roster: undefined }, "invalid roster"],
    ["a gh_token with a roster", { laptop_grant: undefined, gh_token: "gho_x" }, "invalid roster"],
    ["a slot that is not a digest", { roster: { ...newRoster(), slot: "x" } }, "invalid roster"],
    ["a roster without repo_ref", { roster: { ...newRoster(), repo_ref: undefined } }, "invalid roster"],
    ["a roster without deny_installs", { roster: { ...newRoster(), deny_installs: undefined } }, "invalid roster"],
    ["17 denied installs", { roster: newRoster(Array.from({ length: 17 }, newDigest)) }, "invalid roster"],
    ["a denied install that is not a digest", { roster: newRoster(["x"]) }, "invalid roster"],
  ])("refuses %s with 400, keeping nothing", async (_label, over, error) => {
    const user = newUser();
    const grant = await fetchGrant(fake, user);
    const init = await pairInit();
    const before = fake.calls.length;
    await expectContract(await postCode(init, registration(grant.laptop_grant, over)), "session_code_register", 400, error);
    expect(fake.calls).toHaveLength(before);
    expect((await accountRecord(init.session_id))?.roster).toBeUndefined();
    expect(await rosterIds(user.id)).toEqual([]);
  });

  it("still answers the old row when neither a token nor a grant is sent", async () => {
    const init = await pairInit();
    const res = await postCode(init, { code: randomCode(), hmd_commit: newCommitment().commit });
    await expectRow(res, "session_code.missing_gh_token");
  });

  it("moves the code to a newer session of the same slot and refuses it to another slot", async () => {
    const user = newUser();
    const identity = await signIn(fake, user);
    const first = await openRosterSession(fake, user);
    const other = await pairInit();
    await expectContract(
      await postCode(other, registration(first.grant.laptop_grant, { code: first.code })),
      "session_code_register",
      409
    );
    expect((await accountRecord(other.session_id))?.roster).toBeUndefined();
    expect(await rosterIds(user.id)).toEqual([first.init.session_id]);

    const second = await openRosterSession(fake, user, { grant: first.grant, roster: first.roster, code: first.code });
    const released = (await (await pairCode(identity, first.code)).json()) as { session_id: string };
    expect(released.session_id).toBe(second.init.session_id);
  });

  it("refuses a session that has already bound a phone with 410", async () => {
    const { identity, session } = await ready();
    await claimAndBind(identity, session.init.session_id);
    const res = await postCode(session.init, registration(session.grant.laptop_grant, { code: session.code }));
    await expectContract(res, "session_code_register", 410);
  });

  it("past 32 listed sessions the code still works but the session is not listed (account:false)", async () => {
    const user = newUser();
    await fillRoster(user);
    const grant = await fetchGrant(fake, user);
    const init = await pairInit();
    const code = randomCode();
    const body = await expectContract(await postCode(init, registration(grant.laptop_grant, { code })), "session_code_register", 200);
    const record = await accountRecord(init.session_id);
    expect(body).toEqual({ code, gh_login: user.login, gh_id: user.id, exp: Math.floor((record?.pair_exp ?? 0) / 1000), account: false });
    expect(record?.roster).toBeUndefined();
    expect(await rosterIds(user.id)).toHaveLength(contract.constants.ROSTER_MAX_ENTRIES);
    expect((await pairCode(await signIn(fake, user), code)).status).toBe(200);
  });

  it("goes back to an ordinary window when the laptop registers with a token again", async () => {
    const { user, identity, session } = await ready();
    const res = await registerWindow(session.init, {
      code: session.code,
      gh_token: fake.laptopToken(user),
      hmd_commit: newCommitment().commit,
    });
    expect(res.status).toBe(200);
    expect(await rosterIds(user.id)).toEqual([]);
    expect((await listOk(identity)).sessions).toEqual([]);
    const record = await accountRecord(session.init.session_id);
    expect(record?.roster).toBeUndefined();
    expect(await alarmAt(session.init.session_id)).toBe((record?.pair_exp ?? 0) + 60_000);
  });
});

// ============================================================================================
// The scenarios of spec section 5
// ============================================================================================

describe("R1: a roster session is listed, claimed and connected with nothing typed", () => {
  it("shows it open and online, releases pairing_code and hmd_commit, and binds via account", async () => {
    const { user, identity, session } = await ready();

    const listing = await listOk(identity);
    expect(listing).toEqual({
      gh_id: user.id,
      gh_login: user.login,
      poll_after_s: contract.constants.POLL_AFTER_S,
      sessions: [
        {
          session_id: session.init.session_id,
          laptop_id: session.laptopId,
          slot: session.roster.slot,
          repo_ref: session.roster.repo_ref,
          state: "open",
          online: true,
          offline_since: null,
          registered_at: expect.any(Number),
        },
      ],
    });
    expect(Math.abs((listing.sessions[0]?.registered_at ?? 0) - nowS())).toBeLessThanOrEqual(5);

    const before = nowS();
    const res = await claimSession(identity, session.init.session_id);
    const claim = (await expectContract(res, "account_claim", 200)) as { pairing_code: string; exp: number };
    expect(claim).toEqual({
      session_id: session.init.session_id,
      pairing_code: expect.any(String),
      hmd_commit: session.commit,
      exp: expect.any(Number),
    });
    expect(claim.pairing_code).not.toBe(session.init.pairing_code);
    expect(claim.exp - before).toBeGreaterThanOrEqual(contract.constants.CLAIM_RESERVATION_S - 1);
    expect(claim.exp - before).toBeLessThanOrEqual(contract.constants.CLAIM_RESERVATION_S + 1);

    const phone = await claimSocket(session.init.session_id, claim.pairing_code);
    expect((await phone.next())?.type).toBe("device_bound");

    const toHmd = await nextOfType(session.hmd, "device_bound");
    expect(payloadOf(toHmd)).toEqual({
      device_pubkey: TEST_DEVICE_PUBKEY,
      bound_at: expect.any(Number),
      via: "account",
      device_label: "Pixel 9",
      gh_login: user.login,
      gh_id: user.id,
      install_fp: installFp(identity.phone),
    });
    expect(Object.keys(payloadOf(toHmd)).sort()).toEqual(Object.keys(contract.hmd_frames.device_bound.payload).sort());
  });

  it("counts an NDJSON stream as online, and logs which transport registered", async () => {
    const user = newUser();
    const identity = await signIn(fake, user);
    const grant = await fetchGrant(fake, user);
    const init = await pairInit();
    const stream = await HmdLines.open(init);
    const log = await withRelayLog(async () => {
      expect((await postCode(init, registration(grant.laptop_grant))).status).toBe(200);
    });
    expect(log.events("roster_registered")).toEqual([expect.objectContaining({ session_id: init.session_id, transport: "ndjson" })]);
    expect((await listOk(identity)).sessions[0]?.online).toBe(true);
    await stream.close();
  });
});

describe("R2: another account sees nothing and can claim nothing", () => {
  it("lists empty and answers 404 to the other account's claim, which changes nothing", async () => {
    const { identity, session } = await ready();
    const stranger = await signIn(fake, newUser());
    expect((await listOk(stranger)).sessions).toEqual([]);
    await expectContract(await claimSession(stranger, session.init.session_id), "account_claim", 404);
    await expectContract(await claimSession(stranger, crypto.randomUUID()), "account_claim", 404);
    expect((await accountRecord(session.init.session_id))?.reservation).toBeUndefined();
    await claimOk(identity, session.init.session_id);
  });

  it("stays shut when the other account's own index names the session: the session checks the id too", async () => {
    const { session } = await ready();
    const stranger = await signIn(fake, newUser());
    await patchIndex(stranger.user.id, (index) => {
      index.roster = {
        [session.init.session_id]: {
          slot: session.roster.slot,
          repo_ref: session.roster.repo_ref,
          laptop_id: session.laptopId,
          registered_at: nowS(),
          until: Date.now() + 3_600_000,
        },
      };
    });
    await expectContract(await claimSession(stranger, session.init.session_id), "account_claim", 404);
    expect((await listOk(stranger)).sessions).toEqual([]);
  });
});

describe("R3: a bound session is `yours` to its phone and invisible to another", () => {
  it("shows it yours to phone A, nothing to phone B, and lets neither claim it", async () => {
    const { user, identity, session } = await ready();
    const other = await signIn(fake, user, newPhone());
    await claimAndBind(identity, session.init.session_id);

    expect((await listOk(identity)).sessions.map((s) => [s.session_id, s.state])).toEqual([[session.init.session_id, "yours"]]);
    expect((await listOk(other)).sessions).toEqual([]);
    await expectContract(await claimSession(other, session.init.session_id), "account_claim", 404);
    await expectContract(await claimSession(identity, session.init.session_id), "account_claim", 404);
    await expectRow(await pairCode(other, session.code), "pair_code.no_window");
  });
});

describe("R4: a claim is a 60 s reservation for one install", () => {
  it("keeps others out while it lives, frees itself after 60 s and kills the abandoned code", async () => {
    const { user, identity, session } = await ready();
    const other = await signIn(fake, user, newPhone());
    const abandoned = await claimOk(identity, session.init.session_id);

    await expectContract(await claimSession(other, session.init.session_id), "account_claim", 409, "session busy");
    expect((await listOk(other)).sessions.map((s) => s.state)).toEqual(["open"]);

    await patchRecord(session.init.session_id, (record) => {
      (record.reservation as { exp_ms: number }).exp_ms = Date.now() - 1;
    });
    expect((await upgradePhone(session.init.session_id, abandoned.pairing_code)).status).toBe(401);
    const next = await claimOk(other, session.init.session_id);
    expect(next.pairing_code).not.toBe(abandoned.pairing_code);
    expect((await upgradePhone(session.init.session_id, abandoned.pairing_code)).status).toBe(401);

    const phone = await claimSocket(session.init.session_id, next.pairing_code);
    expect((await phone.next())?.type).toBe("device_bound");
    expect(payloadOf(await nextOfType(session.hmd, "device_bound")).install_fp).toBe(installFp(other.phone));
  });

  it("gives the same install a new code each time it claims, and only the newest connects", async () => {
    const { identity, session } = await ready();
    const first = await claimOk(identity, session.init.session_id);
    const second = await claimOk(identity, session.init.session_id);
    expect(second.pairing_code).not.toBe(first.pairing_code);
    expect((await upgradePhone(session.init.session_id, first.pairing_code)).status).toBe(401);
    expect((await (await claimSocket(session.init.session_id, second.pairing_code)).next())?.type).toBe("device_bound");
  });

  it("gives one of two simultaneous claims the reservation and tells the other it is busy", async () => {
    const { user, identity, session } = await ready();
    const other = await signIn(fake, user, newPhone());
    const [a, b] = await Promise.all([
      claimSession(identity, session.init.session_id),
      claimSession(other, session.init.session_id),
    ]);
    expect([a.status, b.status].sort()).toEqual([200, 409]);
  });
});

describe("R5: identity revoke kills grants and phone passes", () => {
  it("refuses the old grant at registration and the old pass at list, claim and typed code", async () => {
    const { user, identity, session } = await ready();
    await revokeIdentity(user);
    const init = await pairInit();
    await expectContract(await postCode(init, registration(session.grant.laptop_grant)), "session_code_register", 401);
    await expectContract(await listSessions(identity), "account_list", 401, "identity revoked");
    await expectContract(await claimSession(identity, session.init.session_id), "account_claim", 401, "identity revoked");
    expect((await pairCode(identity, session.code)).status).toBe(401);
  });

  it("ends a session registered with a revoked grant the first time the next sign-in looks, so the laptop registers again", async () => {
    const { user, session } = await ready();
    await revokeIdentity(user);
    const fresh = await signIn(fake, user);
    expect((await listOk(fresh)).sessions).toEqual([]);
    expect(payloadOf(await nextOfType(session.hmd, "session_ended")).reason).toBe("ended");
    await expectContract(await claimSession(fresh, session.init.session_id), "account_claim", 404);

    const again = await openRosterSession(fake, user);
    expect(ids(await listOk(fresh))).toEqual([again.init.session_id]);
  });

  it("does not let a claim made before the revoke connect after it", async () => {
    const { user, identity, session } = await ready();
    const claim = await claimOk(identity, session.init.session_id);
    await revokeIdentity(user);
    expect((await upgradePhone(session.init.session_id, claim.pairing_code)).status).toBe(401);
    expect((await accountRecord(session.init.session_id))?.status).toBe("pending");
  });
});

describe("R6: a silent laptop goes offline, then its unbound entry disappears", () => {
  it("shows online:false after 90 s without a sign of life and drops the session after 900 s", async () => {
    const { user, identity, session } = await ready();
    await setHmdSeen(session.init.session_id, 91_000);
    const [silent] = (await listOk(identity)).sessions;
    expect(silent?.online).toBe(false);
    expect(nowS() - (silent?.offline_since ?? 0)).toBeGreaterThanOrEqual(90);
    await expectContract(await claimSession(identity, session.init.session_id), "account_claim", 409, "laptop offline");

    await setHmdSeen(session.init.session_id, 901_000);
    expect((await listOk(identity)).sessions).toEqual([]);
    expect(await rosterIds(user.id)).toEqual([]);
    expect((await accountRecord(session.init.session_id))?.status).toBe("ended");
  });

  it("counts an hmd WebSocket ping as a sign of life", async () => {
    const { identity, session } = await ready();
    await setHmdSeen(session.init.session_id, 91_000);
    session.hmd.send("ping");
    expect(await waitFor(() => session.hmd.received.includes("pong"))).toBe(true);
    expect((await listOk(identity)).sessions[0]).toMatchObject({ online: true, offline_since: null });
  });

  it("counts a closed socket from the moment it closed", async () => {
    const { identity, session } = await ready();
    session.hmd.socket.close(1000, "bye");
    await sleep(300);
    const [entry] = (await listOk(identity)).sessions;
    expect(entry?.online).toBe(false);
    expect(nowS() - (entry?.offline_since ?? 0)).toBeLessThanOrEqual(5);
  });

  it("purges from its own 900 s alarm, keeping a session whose laptop is live", async () => {
    const { user, session } = await ready();
    expect(await runDurableObjectAlarm(sessionStub(session.init.session_id))).toBe(true);
    expect((await accountRecord(session.init.session_id))?.status).toBe("pending");
    expect((await alarmAt(session.init.session_id) as number) - Date.now()).toBeGreaterThan(800_000);

    await setHmdSeen(session.init.session_id, 901_000);
    expect(await runDurableObjectAlarm(sessionStub(session.init.session_id))).toBe(true);
    expect((await accountRecord(session.init.session_id))?.status).toBe("ended");
    expect(await rosterIds(user.id)).toEqual([]);
    expect(payloadOf(await nextOfType(session.hmd, "session_ended")).reason).toBe("pairing-expired");
  });
});

describe("R7: POST /session/:id/leave", () => {
  it("tells hmd device_left, closes the phone's socket and takes the entry out", async () => {
    const { user, identity, session } = await ready();
    const bound = await claimAndBind(identity, session.init.session_id);
    const phoneClosed = new Promise<number>((resolve) => {
      bound.phone.socket.addEventListener("close", (event) => resolve((event as CloseEvent).code));
    });
    await expectContract(await leaveSession(session.init.session_id, bound.deviceToken), "session_leave", 200);

    expect(payloadOf(await nextOfType(session.hmd, "session_ended")).reason).toBe("device_left");
    expect(await session.hmd.closed()).toMatchObject({ code: 4001 });
    expect(await Promise.race([phoneClosed, sleep(3000).then(() => null)])).toBe(4001);
    expect((await listOk(identity)).sessions).toEqual([]);
    expect(await rosterIds(user.id)).toEqual([]);
    expect((await accountRecord(session.init.session_id))?.status).toBe("ended");
    await expectContract(await leaveSession(session.init.session_id, bound.deviceToken), "session_leave", 200);
  });

  it("holds device_left for an hmd that is away", async () => {
    const { identity, session } = await ready();
    const bound = await claimAndBind(identity, session.init.session_id);
    session.hmd.socket.close(1000, "bye");
    await sleep(300);
    await expectContract(await leaveSession(session.init.session_id, bound.deviceToken), "session_leave", 200);
    const back = await openHmdSocket(BASE, session.init);
    expect(payloadOf(await nextOfType(back, "session_ended")).reason).toBe("device_left");
  });

  it("answers only the session's own device token, and POST only", async () => {
    const first = await ready();
    const second = await ready();
    const mine = await claimAndBind(first.identity, first.session.init.session_id);
    const theirs = await claimAndBind(second.identity, second.session.init.session_id);
    const sessionId = first.session.init.session_id;
    for (const token of [theirs.deviceToken, first.session.init.relay_session_token, "garbage", ""]) {
      await expectContract(await leaveSession(sessionId, token), "session_leave", 401);
    }
    await expectContract(await leaveSession(crypto.randomUUID(), mine.deviceToken), "session_leave", 404);
    expect((await leaveSession(sessionId, mine.deviceToken, "GET")).status).toBe(404);
    expect((await accountRecord(sessionId))?.status).toBe("bound");
  });

  it("works for a QR-paired session too, kill switch or not", async () => {
    const init = await pairInit();
    const hmd = await openHmdSocket(BASE, init);
    const phone = await claimSocket(init.session_id, init.pairing_code);
    const deviceToken = payloadOf(await phone.next()).device_token as string;
    await setSessionSwitch(init.session_id, "0");
    await expectContract(await leaveSession(init.session_id, deviceToken), "session_leave", 200);
    expect(payloadOf(await nextOfType(hmd, "session_ended")).reason).toBe("device_left");
  });
});

describe("R8: a laptop grant is not a phone pass, and the reverse", () => {
  it("refuses a grant as gh_assertion at list, claim and /pair/code", async () => {
    const { identity, session } = await ready();
    const grant = session.grant.laptop_grant;
    await expectContract(await listSessions(identity, { assertion: grant }), "account_list", 401, "identity expired");
    await expectContract(
      await claimSession(identity, session.init.session_id, { assertion: grant }),
      "account_claim",
      401,
      "identity expired"
    );
    expect((await pairCode({ ...identity, assertion: grant }, session.code)).status).toBe(401);
  });

  it("refuses a phone pass as laptop_grant at registration", async () => {
    const identity = await signIn(fake, newUser());
    const init = await pairInit();
    await expectContract(await postCode(init, registration(identity.assertion)), "session_code_register", 401);
  });

  it("refuses a grant that is forged, expired, of the wrong role or ill-typed", async () => {
    const user = newUser();
    const iat = nowS();
    const good = { v: 1, role: "laptop", gh_id: user.id, gh_login: user.login, laptop_id: newLaptopId(), iat, exp: iat + 3600 };
    // the control: a grant built this way is accepted, so each refusal below is its one change
    expect((await postCode(await pairInit(), registration(await signGrant(good)))).status).toBe(200);
    const bad: [string, string][] = [
      ["another secret", await signGrant(good, "some-other-secret")],
      ["expired", await signGrant({ ...good, exp: iat - 1 })],
      ["role device", await signGrant({ ...good, role: "device" })],
      ["gh_id as text", await signGrant({ ...good, gh_id: String(user.id) })],
      ["no laptop_id", await signGrant({ ...good, laptop_id: undefined })],
      ["not a grant", "nonsense"],
    ];
    for (const [label, grant] of bad) {
      const res = await postCode(await pairInit(), registration(grant));
      expect(res.status, label).toBe(401);
      expect(await res.json(), label).toEqual({ error: "laptop grant invalid" });
    }
  });
});

describe("R9: ACCOUNT_SYNC other than '1' grants nothing", () => {
  it.each([undefined, "", "0", "true"])("answers 503 to grant, list and claim when it is %j", async (value) => {
    for (const [route, make] of ACCOUNT_REQUESTS) {
      const res = await worker.fetch(make(), envWith({ ACCOUNT_SYNC: value }));
      expect(res.status, route).toBe(503);
      expect(await res.json(), route).toEqual({ error: "account sync disabled" });
    }
    expect(fake.calls).toHaveLength(0);
  });

  it.each(["GITHUB_CLIENT_ID", "GITHUB_CLIENT_SECRET", "RELAY_IDENTITY_SECRET"])(
    "answers 503 when %s is missing",
    async (name) => {
      for (const [route, make] of ACCOUNT_REQUESTS) {
        const res = await worker.fetch(make(), envWith({ [name]: undefined }));
        expect(res.status, route).toBe(503);
        expect(await res.json(), route).toEqual({ error: "code pairing disabled" });
      }
      expect(fake.calls).toHaveLength(0);
    }
  );

  it("leaves a session registered before the switch went off inert", async () => {
    const { user, identity, session } = await ready();
    const claim = await claimOk(identity, session.init.session_id);
    await setSessionSwitch(session.init.session_id, "0");
    await expectRow(await pairCode(identity, session.code), "pair_code.no_window");
    expect((await upgradePhone(session.init.session_id, claim.pairing_code)).status).toBe(401);
    expect((await upgradePhone(session.init.session_id, session.init.pairing_code)).status).toBe(401);

    const init = await pairInit();
    await setSessionSwitch(init.session_id, "0");
    await expectContract(
      await postCode(init, registration(session.grant.laptop_grant)),
      "errors_common",
      503,
      "account sync disabled"
    );
    // the token window the laptop falls back to is unaffected
    const fallback = await registerWindow(init, {
      code: randomCode(),
      gh_token: fake.laptopToken(user),
      hmd_commit: newCommitment().commit,
    });
    expect(fallback.status).toBe(200);
  });

  it("keeps an already bound session working", async () => {
    const { identity, session } = await ready();
    const bound = await claimAndBind(identity, session.init.session_id);
    await setSessionSwitch(session.init.session_id, "0");
    const again = await reconnectSocket(session.init.session_id, bound.deviceToken);
    // a refused upgrade closes at once (README "A refused upgrade says why"): this one stays open
    const closed = new Promise<string>((resolve) => again.socket.addEventListener("close", () => resolve("closed")));
    expect(await Promise.race([closed, sleep(500).then(() => "open")])).toBe("open");
  });
});

describe("R10: an old app types the code of a roster session", () => {
  it("binds via code, with the same identity fields as via account, and then the entry is gone", async () => {
    const { user, identity, session } = await ready();
    const res = await pairCode(identity, session.code, { device_label: "Galaxy" });
    expect(res.status).toBe(200);
    const released = (await res.json()) as { pairing_code: string };
    expect(released).toEqual({
      session_id: session.init.session_id,
      pairing_code: expect.any(String),
      hmd_commit: session.commit,
      exp: expect.any(Number),
    });
    expect((await (await claimSocket(session.init.session_id, released.pairing_code)).next())?.type).toBe("device_bound");
    expect(payloadOf(await nextOfType(session.hmd, "device_bound"))).toEqual({
      device_pubkey: TEST_DEVICE_PUBKEY,
      bound_at: expect.any(Number),
      via: "code",
      device_label: "Galaxy",
      gh_login: user.login,
      gh_id: user.id,
      install_fp: installFp(identity.phone),
    });
    await expectRow(await pairCode(identity, session.code), "pair_code.no_window");
    expect((await listOk(identity)).sessions.map((s) => s.state)).toEqual(["yours"]);
  });

  it("releases again to the same phone, and holds the code from another while the reservation lives", async () => {
    const { user, identity, session } = await ready();
    const first = (await (await pairCode(identity, session.code)).json()) as { pairing_code: string };
    const second = (await (await pairCode(identity, session.code)).json()) as { pairing_code: string };
    expect(second.pairing_code).not.toBe(first.pairing_code);
    expect((await upgradePhone(session.init.session_id, first.pairing_code)).status).toBe(401);

    const other = await signIn(fake, user, newPhone());
    await expectRow(await pairCode(other, session.code), "pair_code.no_window");
    const index = await storedAccountIndex(user.id);
    expect(index?.codes[session.code]?.session_id).toBe(session.init.session_id);
    expect(index?.miss_streak).toEqual([]);
  });
});

describe("a denied install", () => {
  it("does not see the session, cannot claim it and cannot type its code; another install can", async () => {
    const user = newUser();
    const denied = await signIn(fake, user);
    const allowed = await signIn(fake, user, newPhone());
    const session = await openRosterSession(fake, user, { roster: newRoster([installFp(denied.phone)]) });
    expect((await listOk(denied)).sessions).toEqual([]);
    await expectContract(await claimSession(denied, session.init.session_id), "account_claim", 404);
    await expectRow(await pairCode(denied, session.code), "pair_code.no_window");
    expect((await listOk(allowed)).sessions.map((s) => s.state)).toEqual(["open"]);
    await claimOk(allowed, session.init.session_id);
  });
});

describe("a denied install or a revoked grant on a window the account could not list (roster full)", () => {
  it("cannot type the code; the refusal leaves it for an install that is not denied", async () => {
    const user = newUser();
    const denied = await signIn(fake, user);
    const allowed = await signIn(fake, user, newPhone());
    const { code } = await openUnlistedSession(user, [installFp(denied.phone)]);
    await expectRow(await pairCode(denied, code), "pair_code.no_window");
    expect((await pairCode(allowed, code)).status).toBe(200);
  });

  it("dies with its grant: a phone that signs in again after the revoke cannot type the code", async () => {
    const user = newUser();
    const { code } = await openUnlistedSession(user);
    await revokeIdentity(user);
    await expectRow(await pairCode(await signIn(fake, user), code), "pair_code.no_window");
  });

  // The relay derives install_fp from the signed pass, so every /pair/code request has one: this
  // is the session object's own answer to a release that names no install.
  it("refuses a release that names no install while any is denied, and releases it when none is", async () => {
    const release = (sessionId: string, user: FakeUser, code: string): Promise<Response> =>
      sessionStub(sessionId).fetch("http://do-internal/code-release", {
        method: "POST",
        body: JSON.stringify({ gh_id: user.id, gh_login: user.login, code, device_label: "old app", iat: nowS() }),
      });
    const guarded = newUser();
    const held = await openUnlistedSession(guarded, [newDigest()]);
    expect((await release(held.init.session_id, guarded, held.code)).status).toBe(409);
    const unguarded = newUser();
    const open = await openUnlistedSession(unguarded);
    expect((await release(open.init.session_id, unguarded, open.code)).status).toBe(200);
  });
});

describe("a code released on an unlisted grant window is asked about again at connect", () => {
  async function released() {
    const user = newUser();
    const phone = await signIn(fake, user);
    const { init, code } = await openUnlistedSession(user);
    const res = await pairCode(phone, code);
    expect(res.status, "typed code").toBe(200);
    const { pairing_code: pairingCode } = (await res.json()) as { pairing_code: string };
    return { user, init, pairingCode };
  }

  async function refused(res: Response, status: number, error: string, sessionId: string): Promise<void> {
    expect(res.status).toBe(status);
    expect(await res.json()).toEqual({ error });
    expect((await accountRecord(sessionId))?.status, "nothing bound").toBe("pending");
  }

  it("binds the phone when nothing was revoked", async () => {
    const { init, pairingCode } = await released();
    expect((await (await claimSocket(init.session_id, pairingCode)).next())?.type).toBe("device_bound");
  });

  it("refuses a phone released before the revoke, and binds nothing", async () => {
    const { user, init, pairingCode } = await released();
    await revokeIdentity(user);
    await refused(await upgradePhone(init.session_id, pairingCode), 401, "identity revoked", init.session_id);
  });

  it("refuses while the account cannot say what it revoked, and binds nothing", async () => {
    const { user, init, pairingCode } = await released();
    await patchIndex(user.id, (index) => {
      (index as { not_before?: unknown }).not_before = "unreadable";
    });
    await refused(await upgradePhone(init.session_id, pairingCode), 503, "account sync unavailable", init.session_id);
  });
});

describe("a listing whose window lost its copy of what the grant registration said", () => {
  const dropWindowCopy = (sessionId: string): Promise<void> =>
    patchRecord(sessionId, (record) => {
      const window = record.code_window as unknown as Record<string, unknown>;
      delete window.deny_installs;
      delete window.grant_iat;
    });

  it("still holds the typed code to the roster's deny list", async () => {
    const user = newUser();
    const denied = await signIn(fake, user);
    const session = await openRosterSession(fake, user, { roster: newRoster([installFp(denied.phone)]) });
    await dropWindowCopy(session.init.session_id);
    await expectRow(await pairCode(denied, session.code), "pair_code.no_window");
    expect((await pairCode(await signIn(fake, user, newPhone()), session.code)).status).toBe(200);
  });

  it("still holds the typed code to the roster's grant", async () => {
    const user = newUser();
    const session = await openRosterSession(fake, user);
    await dropWindowCopy(session.init.session_id);
    await revokeIdentity(user);
    await expectRow(await pairCode(await signIn(fake, user), session.code), "pair_code.no_window");
  });
});

// ============================================================================================
// What list and claim check before anything else, and their limits
// ============================================================================================

describe("list and claim refuse what they cannot verify", () => {
  it("answers 400 to a body that is not what they take", async () => {
    const { identity, session } = await ready();
    await expectContract(await listSessions(identity, { rawBody: "not json" }), "account_list", 400);
    await expectContract(await listSessions(identity, { rawBody: JSON.stringify({ gh_assertion: identity.assertion }) }), "account_list", 400);
    await expectContract(await claimSession(identity, "not-a-uuid"), "account_claim", 400, "invalid request");
    await expectContract(await claimSession(identity, session.init.session_id, { rawBody: "[]" }), "account_claim", 400, "invalid request");
    for (const deviceLabel of ["", "x".repeat(33), "bad\nlabel", 7]) {
      await expectContract(
        await claimSession(identity, session.init.session_id, { deviceLabel }),
        "account_claim",
        400,
        "invalid device_label"
      );
    }
  });

  it("answers 401 to a forged pass, a stale timestamp and a signature over the other message", async () => {
    const { identity, session } = await ready();
    const sessionId = session.init.session_id;
    await expectContract(await listSessions(identity, { assertion: "a.b" }), "account_list", 401, "identity expired");
    await expectContract(await listSessions(identity, { ts: nowS() - 120 }), "account_list", 401, "stale timestamp");
    await expectContract(await listSessions(identity, { ts: nowS() + 120 }), "account_list", 401, "stale timestamp");
    const ts = nowS();
    await expectContract(
      await listSessions(identity, { ts, sig: signWith(identity.phone, claimMessage(sessionId, ts)) }),
      "account_list",
      401,
      "bad signature"
    );
    await expectContract(
      await claimSession(identity, sessionId, { ts, sig: signWith(identity.phone, listMessage(ts)) }),
      "account_claim",
      401,
      "bad signature"
    );
    await expectContract(
      await claimSession(identity, sessionId, { ts, sig: signWith(newPhone(), claimMessage(sessionId, ts)) }),
      "account_claim",
      401,
      "bad signature"
    );
    await expectContract(
      await claimSession(identity, sessionId, { ts: nowS() - 120 }),
      "account_claim",
      401,
      "stale timestamp"
    );
    expect((await accountRecord(sessionId))?.reservation).toBeUndefined();
  });
});

describe("limits", () => {
  it("answers 429 after 60 lists a minute for one account, with Retry-After", async () => {
    const identity = await signIn(fake, newUser());
    for (let i = 0; i < contract.constants.ACCOUNT_LIST_MAX_PER_MIN; i++) {
      expect((await listSessions(identity)).status).toBe(200);
    }
    const res = await listSessions(identity);
    expect(res.headers.get("Retry-After")).toBe("15");
    await expectContract(res, "account_list", 429);
  });

  it("answers 429 after 30 claims a minute for one account and leaves the code-miss lockout alone", async () => {
    const identity = await signIn(fake, newUser());
    for (let i = 0; i < contract.constants.ACCOUNT_CLAIM_MAX_PER_MIN; i++) {
      expect((await claimSession(identity, crypto.randomUUID())).status).toBe(404);
    }
    await expectContract(await claimSession(identity, crypto.randomUUID()), "account_claim", 429);
    expect((await storedAccountIndex(identity.user.id))?.miss_streak).toEqual([]);
  });

  it("answers 429 after 120 account requests a minute from one address", async () => {
    const identity = await signIn(fake, newUser());
    const ip = freshIp();
    for (let i = 0; i < contract.constants.ACCOUNT_IP_MAX_PER_MIN; i++) {
      await listSessions(identity, { ip, rawBody: "{}" });
    }
    await expectContract(await claimSession(identity, crypto.randomUUID(), { ip }), "account_claim", 429);
  });
});

// ============================================================================================
// Unreadable revocation state, and what is logged and kept
// ============================================================================================

describe("unreadable revocation state grants nothing", () => {
  it("refuses list, claim, registration, connect and the typed code", async () => {
    const { user, identity, session } = await ready();
    const claim = await claimOk(identity, session.init.session_id);
    await patchIndex(user.id, (index) => {
      index.not_before = "not-a-number";
    });
    await expectContract(await listSessions(identity), "errors_common", 503, "account sync unavailable");
    await expectContract(
      await claimSession(identity, session.init.session_id),
      "errors_common",
      503,
      "account sync unavailable"
    );
    const init = await pairInit();
    await expectContract(
      await postCode(init, registration(session.grant.laptop_grant)),
      "errors_common",
      503,
      "account sync unavailable"
    );
    expect((await accountRecord(init.session_id))?.roster).toBeUndefined();
    expect((await upgradePhone(session.init.session_id, claim.pairing_code)).status).toBe(503);
    expect((await accountRecord(session.init.session_id))?.status).toBe("pending");
    expect((await pairCode(identity, session.code)).status).toBe(401);
  });
});

describe("nothing secret is logged or kept", () => {
  it("logs no token, grant, assertion, signature, pairing code, slot, device token or GitHub id, and stores none of the credentials", async () => {
    const user = newUser();
    const secrets: string[] = [];
    const existing = new Set((await listDurableObjectIds(typedEnv.SESSION)).map((id) => id.toString()));
    let sessionId = "";
    const log = await withRelayLog(async () => {
      const identity = await signIn(fake, user);
      const laptopToken = fake.laptopToken(user);
      const grantRes = await requestGrant({ gh_token: laptopToken, laptop_id: newLaptopId() });
      const grant = (await grantRes.json()) as { laptop_grant: string };
      const session = await openRosterSession(fake, user, { grant: { ...grant, gh_id: user.id, gh_login: user.login, exp: nowS() + 60 } });
      sessionId = session.init.session_id;
      await listOk(identity);
      const ts = nowS();
      const sig = signWith(identity.phone, claimMessage(sessionId, ts));
      const claim = (await (await claimSession(identity, sessionId, { ts, sig })).json()) as { pairing_code: string };
      const phone = await claimSocket(sessionId, claim.pairing_code);
      const deviceToken = payloadOf(await phone.next()).device_token as string;
      await leaveSession(sessionId, deviceToken);
      secrets.push(
        laptopToken,
        grant.laptop_grant,
        identity.assertion,
        sig,
        claim.pairing_code,
        session.roster.slot,
        deviceToken,
        session.init.relay_session_token
      );
    });

    const logged = log.lines.join("\n");
    for (const secret of secrets) expect(logged).not.toContain(secret);
    expect(logged).not.toContain(String(user.id));
    // the transport is logged at registration (spec section 8)
    expect(log.events("roster_registered")).toEqual([expect.objectContaining({ session_id: sessionId, transport: "ws" })]);

    let swept = 0;
    for (const id of await listDurableObjectIds(typedEnv.SESSION)) {
      if (existing.has(id.toString())) continue;
      const dump = await dumpStorage(typedEnv.SESSION.get(id));
      // the relay's session token is the session's own credential; the others must never rest anywhere
      for (const secret of secrets.slice(0, 4)) expect(dump).not.toContain(secret);
      swept++;
    }
    expect(swept).toBeGreaterThanOrEqual(3);
  });
});
