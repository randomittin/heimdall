// GitHub auto-login (docs/superpowers/specs/2026-12-26-github-auto-login.md; wire:
// relay/contract/account-sessions.json): the Worker's half. `POST /identity/github/laptop` turns a
// laptop's GitHub token, once, into a grant; `POST /account/sessions` and `POST /account/claim`
// are the phone's list and claim. The session's side (register, view, reserve, leave) is
// src/session.ts; the account's roster, revocation and rate limits are src/code-index.ts.
//
// Nothing here is granted on a doubt: the switch off, a secret missing, a pass or signature that
// does not verify, or revocation state that cannot be read all end in a refusal. No token, grant,
// assertion, pairing code or slot is logged.

import {
  BUCKET_RETRY_AFTER_S,
  IDENTITY_MAX_PER_WINDOW,
  POP_SKEW_S,
  codePairConfig,
  disabledResponse,
  githubFailureResponse,
  indexStub,
  isValidDeviceLabel,
  overIpBucket,
  readJsonObject,
  throttledResponse,
} from "./code-pair";
import { ACCOUNT_RETRY_AFTER_S } from "./code-index";
import { isPlausibleGithubToken, verifyLaptopToken } from "./github";
import { jsonResponse } from "./http";
import { logEvent } from "./logging";
import {
  LAPTOP_GRANT_TTL_S,
  LAPTOP_ID_RE,
  installFingerprint,
  mintLaptopGrant,
  verifyGhAssertion,
  verifyInstallSignature,
  type GhAssertionClaims,
} from "./pairing";
import type { Env } from "./types";

/** The kill switch (`ACCOUNT_SYNC` in wrangler.toml): exactly "1" is on, anything else is off. */
export const accountSyncEnabled = (env: Env): boolean => env.ACCOUNT_SYNC === "1";
export const accountSyncDisabled = (): Response => jsonResponse(503, { error: "account sync disabled" });
/** The account's state could not be read, so nothing is answered from it. */
export const accountSyncUnavailable = (): Response => jsonResponse(503, { error: "account sync unavailable" });

const ACCOUNT_IP_MAX_PER_MIN = 120;
const POLL_AFTER_S = 15;
const SESSION_ID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

const invalidRequest = (): Response => jsonResponse(400, { error: "invalid request" });

/** What the phone's install key signs for each account route: the route, its argument and a
 *  timestamp, so a signature is no use for another route, session or moment. */
const listPopMessage = (ts: number): Uint8Array => new TextEncoder().encode(`hmd-account-list-v1\n${ts}`);
const claimPopMessage = (sessionId: string, ts: number): Uint8Array =>
  new TextEncoder().encode(`hmd-account-claim-v1\n${sessionId}\n${ts}`);

// --------------------------------------------------------------------------------------------
// POST /identity/github/laptop
// --------------------------------------------------------------------------------------------

/** The laptop's GitHub token proves who it is once (and is neither stored nor logged); what the
 *  laptop keeps is a grant naming the numeric id and this machine. */
export async function handleLaptopGrant(request: Request, env: Env): Promise<Response> {
  if (!accountSyncEnabled(env)) return accountSyncDisabled();
  const config = codePairConfig(env);
  if (!config) return disabledResponse();
  // The identity bucket, shared with the phone's sign-in: both make the relay call GitHub for an
  // anonymous caller.
  if (await overIpBucket(env, request, "identity-throttle", IDENTITY_MAX_PER_WINDOW)) {
    return throttledResponse("too many identity requests", BUCKET_RETRY_AFTER_S);
  }

  const read = await readJsonObject(request);
  if (!read.ok) return read.response;
  const { gh_token: ghToken, laptop_id: laptopId } = read.body;
  if (typeof laptopId !== "string" || !LAPTOP_ID_RE.test(laptopId)) {
    return jsonResponse(400, { error: "invalid laptop_id" });
  }
  if (typeof ghToken !== "string" || ghToken.length === 0) {
    return jsonResponse(400, { error: "gh_token required" });
  }
  if (!isPlausibleGithubToken(ghToken)) return githubFailureResponse("rejected");

  const verdict = await verifyLaptopToken(env, ghToken);
  if (!verdict.ok) return githubFailureResponse(verdict.reason);

  const { id, login } = verdict.user;
  const iat = Math.floor(Date.now() / 1000);
  const exp = iat + LAPTOP_GRANT_TTL_S;
  const grant = await mintLaptopGrant(config.identitySecret, {
    v: 1,
    role: "laptop",
    gh_id: id,
    gh_login: login,
    laptop_id: laptopId,
    iat,
    exp,
  });
  return jsonResponse(200, { laptop_grant: grant, gh_id: id, gh_login: login, exp });
}

// --------------------------------------------------------------------------------------------
// POST /account/sessions, POST /account/claim
// --------------------------------------------------------------------------------------------

/** The checks the phone's two routes share, in the contract's order: switch, secrets, address
 *  bucket, body, pass, timestamp, signature. `parse` reads a route's own fields. */
async function verifyPhone<T>(
  request: Request,
  env: Env,
  parse: (body: Record<string, unknown>) => T | Response,
  popMessage: (fields: T, ts: number) => Uint8Array
): Promise<{ claims: GhAssertionClaims; fields: T } | Response> {
  if (!accountSyncEnabled(env)) return accountSyncDisabled();
  const config = codePairConfig(env);
  if (!config) return disabledResponse();
  if (await overIpBucket(env, request, "account-throttle", ACCOUNT_IP_MAX_PER_MIN)) {
    return throttledResponse("too many account requests", ACCOUNT_RETRY_AFTER_S);
  }

  const read = await readJsonObject(request);
  if (!read.ok) return read.response.status === 400 ? invalidRequest() : read.response;
  const { gh_assertion: assertion, ts, sig } = read.body;
  if (typeof assertion !== "string" || typeof ts !== "number" || !Number.isInteger(ts) || typeof sig !== "string") {
    return invalidRequest();
  }
  const fields = parse(read.body);
  if (fields instanceof Response) return fields;

  const nowMs = Date.now();
  const claims = await verifyGhAssertion(config.identitySecret, assertion, nowMs);
  if (!claims) return jsonResponse(401, { error: "identity expired" });
  if (Math.abs(Math.floor(nowMs / 1000) - ts) > POP_SKEW_S) return jsonResponse(401, { error: "stale timestamp" });
  if (!(await verifyInstallSignature(claims.install_pubkey, popMessage(fields, ts), sig))) {
    return jsonResponse(401, { error: "bad signature" });
  }
  return { claims, fields };
}

/** Asks the account's index. Its refusals (revoked, no such session, over rate) are the phone's
 *  answer as they stand; anything else that is not a 200 means its state could not be used. */
async function askIndex(env: Env, ghId: number, path: string, body: Record<string, unknown>): Promise<Response> {
  const res = await indexStub(env, ghId).fetch(`http://do-internal/${path}`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
  return res.ok || res.status === 401 || res.status === 404 || res.status === 429 ? res : accountSyncUnavailable();
}

function askSession(env: Env, sessionId: string, path: string, body: Record<string, unknown>): Promise<Response> {
  return env.SESSION.get(env.SESSION.idFromName(sessionId)).fetch(`http://do-internal/${path}`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

interface ListedSession {
  session_id: string;
  laptop_id: string;
  slot: string;
  repo_ref: string;
  registered_at: number;
}

interface SessionView {
  view: "open" | "yours" | "hidden" | "gone";
  online: boolean;
  offline_since: number | null;
}

export async function handleAccountSessions(request: Request, env: Env): Promise<Response> {
  const phone = await verifyPhone(request, env, () => ({}), (_fields, ts) => listPopMessage(ts));
  if (phone instanceof Response) return phone;
  const { claims } = phone;

  const listed = await askIndex(env, claims.gh_id, "index-list", { iat: claims.iat });
  if (!listed.ok) return listed;
  const { entries, not_before: notBefore } = (await listed.json()) as { entries: ListedSession[]; not_before?: number };

  // Each listed session answers for itself: whether it is still there, whose it is and whether its
  // laptop is. One that cannot be asked is left out of this answer and stays on the roster.
  const installFp = await installFingerprint(claims.install_pubkey);
  const views = await Promise.all(
    entries.map(async (entry) => {
      const res = await askSession(env, entry.session_id, "account-view", {
        gh_id: claims.gh_id,
        install_fp: installFp,
        not_before: notBefore,
      }).catch(() => null);
      if (!res?.ok) {
        logEvent("account_view_failed", { session_id: entry.session_id });
        return { entry, state: null };
      }
      return { entry, state: (await res.json()) as SessionView };
    })
  );
  const gone = views.filter((v) => v.state?.view === "gone").map((v) => v.entry.session_id);
  if (gone.length > 0) await askIndex(env, claims.gh_id, "index-prune", { session_ids: gone });

  const sessions = views.flatMap(({ entry, state }) =>
    state?.view === "open" || state?.view === "yours"
      ? [
          {
            session_id: entry.session_id,
            laptop_id: entry.laptop_id,
            slot: entry.slot,
            repo_ref: entry.repo_ref,
            state: state.view,
            online: state.online,
            offline_since: state.offline_since,
            registered_at: entry.registered_at,
          },
        ]
      : []
  );
  return jsonResponse(200, { gh_id: claims.gh_id, gh_login: claims.gh_login, poll_after_s: POLL_AFTER_S, sessions });
}

export async function handleAccountClaim(request: Request, env: Env): Promise<Response> {
  const phone = await verifyPhone(
    request,
    env,
    (body) => {
      const { session_id: sessionId, device_label: deviceLabel } = body;
      if (typeof sessionId !== "string" || !SESSION_ID_RE.test(sessionId)) return invalidRequest();
      if (!isValidDeviceLabel(deviceLabel)) return jsonResponse(400, { error: "invalid device_label" });
      return { sessionId, deviceLabel };
    },
    (fields, ts) => claimPopMessage(fields.sessionId, ts)
  );
  if (phone instanceof Response) return phone;
  const { claims, fields } = phone;

  // The index first: it holds the revocation, the rate limit and whether this account lists the
  // session at all. The session then checks the same id itself before it releases anything.
  const allowed = await askIndex(env, claims.gh_id, "index-claim", { iat: claims.iat, session_id: fields.sessionId });
  if (!allowed.ok) return allowed;
  const { not_before: notBefore } = (await allowed.json()) as { not_before?: number };

  return askSession(env, fields.sessionId, "account-claim", {
    gh_id: claims.gh_id,
    gh_login: claims.gh_login,
    install_fp: await installFingerprint(claims.install_pubkey),
    device_label: fields.deviceLabel,
    pass_iat: claims.iat,
    not_before: notBefore,
  });
}
