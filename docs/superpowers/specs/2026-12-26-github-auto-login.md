# GitHub auto-login: every live hmd session on the phone, no code

Date: 2026-12-26. Repos: heimdall (relay + laptop), hmdapp (app). Status: design, not implemented.
Wire truth: `relay/contract/account-sessions.json` (version 1). hmdapp keeps a byte copy in `relay/contract/`.

Operator requirement, verbatim: "in hmdapp -- all the sessions with same github ID should be loggedin automatically, synced and shown in the app as working sessions without extra validation -- the extra validation will be there where github signin isn't working -- get it done end to end".

## 0. Summary

- Smallest change: reuse pair-by-code (commitment, `key_reveal`, `--no-confirm`, identity check) and the per-account `code-index:<gh_id>` Durable Object. Replace "type the code" with "list, then claim". No new DO class, no migration, no new secret.
- The laptop exchanges its `gh` token once per 30 days for a relay-issued **laptop grant** bound to the GitHub numeric id.
- The laptop keeps one unbound **roster session** open per repo. Each phone claims it; the laptop opens the next.
- The phone polls `POST /account/sessions` every 15 s while Home is visible and claims what it does not hold.
- Every failure to prove identity on either side leads to the existing code / QR / confirm path. Nothing binds on an unverified identity.

"Session" in the app keeps its current meaning: one (laptop, repo checkout). Several Claude sessions in one repo stay one card (the app merges by `haid|repo basename`, and `hmd ui` serves per repo).

## 1. Source of truth and deployment of the relay

- `heimdall/relay/` is the source (its `package.json`: moved from `hmdapp/relay`, owned by heimdall).
- `hmdapp/relay/` is a stale vendored copy (`session.ts` 1305 lines against 2284, no code-pair or GitHub files). Do not edit or deploy it. Only `hmdapp/relay/contract/` is live, as read-only copies; `code-pair.json` and `wire.json` there currently differ from heimdall's and `github-oauth.json` is absent.
- Deployed by `.github/workflows/relay-deploy.yml`: a push to heimdall `main` touching `relay/**` (or `workflow_dispatch`) runs CI, deploys canary, health-checks, then production. Whoever pushes deploys. This includes pushing only the contract file from this design.

## 2. Decisions

### 2.1 Staying discoverable without re-sending the token

- `POST /identity/github/laptop {gh_token, laptop_id}` returns a `laptop_grant` (HMAC with `RELAY_IDENTITY_SECRET`, role `laptop`, numeric `gh_id`, 30 days). `verifyGhAssertion` already rejects other roles, and the new verifier rejects role `device`, so neither pass works as the other.
- `laptop_id`: random 16 bytes, base64url, created once per machine.
- Grant storage: Keychain or 0600 file under the account's own `~/.heimdall` (never `HEIMDALL_HOME` inside a git tree), keyed by relay origin, sent only to the default or an approved relay. Stored beside SHA-256 of the gh token that produced it.
- Discoverability for the session's life = the grant registers it, and the session's DO stays while hmd's leg is attached. No periodic renewal, no token resend. An unbound roster session offline for 900 s is purged; the laptop registers a new one with the grant when it returns.
- Binding is on `gh_id` end to end. `login` is display only.
- `hmd app identity revoke` (existing) sets `not_before`, which now also kills laptop grants.

Rejected: keeping today's 360 s window and re-sending the token each renewal (operator already refused this); a new account Durable Object class (needs a migration and holds nothing `code-index:<gh_id>` cannot).

### 2.2 Routes, live updates, expiry, revocation, limits

Exact shapes, order of checks and every error code are in the contract JSON.

| Route | Caller | Purpose |
|---|---|---|
| `POST /identity/github/laptop` | laptop | token once -> grant |
| `POST /session/:id/code` (extended) | laptop | accepts `laptop_grant` + `roster` instead of `gh_token` |
| `POST /account/sessions` | phone | signed list |
| `POST /account/claim` | phone | signed claim -> `pairing_code`, `hmd_commit` |
| `POST /session/:id/leave` | phone | sign-out / forget |

- **Poll, not push.** A push socket per phone adds a second hibernating DO protocol for a list that changes a few times a day. Poll on foreground, then every 15 s while Home is visible, never in background.
- **Index state.** `roster: {session_id: {slot, repo_ref, laptop_id, registered_at}}`, cap 32 per account. A list call asks each listed session DO (`/account-view {gh_id, install_fp}` -> `open | yours | hidden | gone`, `online`, `offline_since`); `gone` is pruned. Index purge must not delete state while `roster` is non-empty. At most 32 internal subrequests per call; the free plan allows 1,000 to internal services and 50 external (https://developers.cloudflare.com/workers/platform/limits/; that page does not say that Durable Object calls are "internal services", so that reading is UNVERIFIED, and 32 is under either limit).
- **Online** = hmd's ndjson stream open, or an hmd WebSocket whose last ping auto-response (`getWebSocketAutoResponseTimestamp(ws): Date | null`, https://developers.cloudflare.com/durable-objects/api/state/) or message is under 90 s old.
- **Expiry.** Roster pending: alarm every 900 s, purge if offline 900 s, else rearm. Bound: unchanged (`device_token_exp`). Claim reservation: 60 s. Grant: 30 days.
- **Reservation replaces one-shot release** for roster sessions, on both `/account/claim` and `/pair/code`: each release mints a fresh `pairing_code` for one `install_fp` for 60 s. An abandoned claim frees itself. The WS upgrade accepts only the live reservation's code. Non-roster windows keep today's one-shot rule.
- **Revocation.** `hmd app disconnect [--device]` (session revoke, existing), `hmd app identity revoke` (all passes and grants), `POST /session/:id/leave` (phone), env `ACCOUNT_SYNC` not `"1"` (kill switch: list, claim, laptop grant answer 503). Existing bound sessions keep working under the kill switch.
- **Rate limits.** Per IP: laptop grant shares `identity-throttle` (10/min); account routes 120/min. Per `gh_id`: list 60/min, claim 30/min. Account routes never touch the code-miss lockout.

### 2.3 Key agreement, and what is trusted

Same exchange as code pairing with `--no-confirm`: laptop sends `hmd_commit` at registration; phone generates an ephemeral X25519 key and connects; hmd posts `key_reveal`; phone checks the commitment; both derive the key. The laptop compares the claimer's numeric `gh_id` with its own before revealing anything.

**Stated plainly: with no code and no number compare, the relay operator and GitHub are trusted.** A malicious relay can sit in the middle, or report a fake phone as yours. The commitment only stops the relay from swapping hmd's key after release to an honest phone; it does not stop a relay that lies from the start. Exposure is longer than before: a session stays claimable while the laptop is online, not 360 s.

Who can get in without the relay misbehaving:

- **A fake phone** needs a `gh_assertion`, which needs a token issued to the hmd GitHub App (`consumePhoneToken` uses check-token and then deletes it). A random third-party token does not work. GitHub device-flow phishing against hmd's public client id would. Today the 5-character code is a second barrier; this design removes it.
- **A fake laptop** needs only any GitHub token of the user (`verifyLaptopToken` is `GET /user`). A tool holding such a token could register a session that appears on the phone by itself. Today the user would have to type its code.

Mitigations, all required: laptop notice per new phone in the Claude session (INBOX) and statusline (existing `_leave_pairing_traces`, wording says "signed in as <login>, no code"); app banner the first time a `laptop_id` appears ("New laptop on your account"), with a "Remove" action; 4-device cap; the revokes above; `--confirm` never registers a roster.

**No fail-open rules (each needs a test):**
1. The `--code-only` client accepts `device_bound` only with `via` `account` or `code` and a matching `gh_id` (`code` from an old relay without `gh_id`: matching login, today's rule). Any other or missing `via` is refused and the session revoked. Today's `_handle_envelope` sends every non-`code` value down the QR path, which pairs with no identity check; adding `account` without this would be a bypass.
2. Grant invalid or `gh_id` unknown: no roster, fall back to code / QR.
3. Relay grants nothing on `ACCOUNT_SYNC` off, missing identity secrets, or unreadable revocation state.

### 2.4 Many phones, many sessions, life-cycle events

| Case | Behaviour |
|---|---|
| Several phones | After a bind the supervisor launches the next unbound roster client while devices < 4. A phone sees its own bound session (`yours`) and the spare (`open`); it ignores `open` for a `slot` it holds. |
| Several repos / laptops | One roster entry per slot. App cap rises 8 -> 32 sessions. |
| Same repo basename in two checkouts | Distinct `slot`. The app claims by `slot` from a persisted ledger, so identity merging cannot cause a claim loop. The two still show as one card (existing behaviour). |
| Same slot registers again | The code moves to the newer session. Old entries die by purge. |
| App restart / reconnect | Ledger plus stored binding: no claim. |
| Reinstall | New `install_fp`, claims afresh. Old record occupies a device slot until eviction. |
| Phone holds no key for a `yours` entry | Claim the `open` entry of that slot; the laptop supersedes the older record with the same `install_fp`. |
| Device limit full | Laptop disconnects the account-bound record with the oldest `last_delivered_at` if older than 24 h. QR-paired records are never auto-evicted. |
| Laptop sleep | `online:false` after 90 s -> card "Laptop offline". Unbound entry purged at 900 s; bound session kept and resumes. |
| Claude session ends | No bound phone: client stops, session revoked, leaves the list. Bound phone: held (existing), state carries `session.attended:false` -> card "No Claude session". |
| `disconnect --device` | Session revoked AND that `install_fp` added to the repo's denylist, else the phone rejoins in 15 s. `hmd app connect` / `add-device` clears the repo's denylist. |
| Laptop `gh` signed out | Stop offering new roster sessions and delete the grant. Existing pairings stay (keeps today's rule: signing out costs no paired phone). See question Q2. |
| Laptop `gh` switches account | Revoke every `account`- or `code`-bound pairing whose `gh_id` differs; get a new grant. QR pairings stay. |
| Phone signs out an account | `leave` on each session bound to it (best effort), forget them, clear its ledger. |
| Phone switches active account (both signed in) | Nothing is revoked; each account lists and shows its own. |
| User forgets a session on the phone | `leave`; `slot` marked dismissed; "Restore hidden sessions" clears it. |

Laptop change detection: every 60 s the supervisor compares SHA-256 of `gh auth token` with the grant's. "Signed out" only on gh's explicit no-token answer twice; a timeout or other error changes nothing.

### 2.5 When GitHub sign-in fails, and recovery

| Where | Shown | Fallback | Recovery |
|---|---|---|---|
| Laptop: no `gh` / signed out | existing stderr line "code pairing off ... Scan the QR."; `hmd app status`: `account sync: off (gh signed out)` | QR | supervisor now stays running and retries every 60 s; grant and roster appear without a new session start |
| Laptop: token rejected / GitHub down | status `off (github rejected token | github unavailable)` | QR, or existing code if registered | backoff 60 s doubling to 600 s |
| Relay old or kill switch | status `off (relay has no account sync)` | today's code window | recheck at next window |
| Phone: never signed in, sign-in fails | sign-in screen shows the error plus "Pair by QR instead" | QR (see Q1) | after sign-in succeeds, list starts at once |
| Phone: pass expired or revoked (401) | existing sign-in screen; bound sessions stay stored | QR | after sign-in |
| Phone: GitHub down with a valid 30-day pass | nothing; relay verifies the pass without GitHub | not needed | - |
| Phone: list 404 / 503 | Home shows code entry as today | code | recheck every 10 min |

Empty list while signed in: "No live sessions for <login>. On your laptop run `gh auth login` with this account." plus "Use a code instead".

A supervisor started without `gh` changes today's "starts nothing" behaviour; existing laptop tests asserting it must be updated deliberately.

### 2.6 Compatibility and switches

| Combination | Result |
|---|---|
| old laptop + new app | nothing listed; typed code works |
| new laptop + old app | code still works (now for the laptop's whole online time) |
| new laptop + new app + old relay | grant route 404 -> today's one-shot code window; app list 404 -> code path |
| old laptop + old app + new relay | unchanged |

Rollout order: 1 relay, 2 heimdall release, 3 app release. Each step is safe alone. Sessions already running pick this up at their next SessionStart or `hmd app connect`.

Off switches still win, and none of them can turn anything on: repo switched off (`hmd app disconnect`, `connect --no-code`) -> no roster; `HMD_PAIR_WINDOW=0`, disabled hooks, unattended sessions -> no supervisor; new `HMD_ACCOUNT_SYNC=0` -> supervisor behaves exactly as today. Unapproved relay -> no token, no grant.

### 2.7 Reuse

Reused unchanged: `key_reveal` + commitment, `claimByCode`, `gh_assertion` + install-key PoP, `code-index:<gh_id>`, identity revoke, `not_before`, session revoke, pairing notices, device records, session-login resume. Not reusable alone: pair-by-code still needs a typed code; `hmd app add-device` needs a laptop action per phone; `HMD_PAIR_WINDOW_RENEW=1` resends the token and still needs typing.

## 3. Contract for the three coders

The JSON is authoritative; these are the obligations around it.

### 3.1 Relay

- New `src/account.ts`: handlers for the laptop grant, list, claim. `worker.ts` routes them; adds `leave` to `PUBLIC_SESSION_SUBPATHS`.
- `pairing.ts`: `mintLaptopGrant` / `verifyLaptopGrant`.
- Roster lifetime: a registered roster session ignores `pair_exp` and its code entry in the index does not expire with the 360 s TTL (stored `exp` = grant expiry; removed when the session binds or ends). The register response's `exp` is the grant expiry.
- `session.ts`: `/code` accepts grant + roster; `/account-view`, `/account-claim`, `/leave`; reservation; roster alarm rule; `device_bound` carries `via`, `gh_id`, `install_fp`, `device_label`, `gh_login`. `handleIndexResolve`'s release path records `install_fp` and `gh_id` too. `handleStream` (`GET /session/:id/stream`): when the record is `ended` (within `ENDED_GRACE_MS` before purge) and the bearer check fails, still returns HTTP `401` but with `{"error": "session ended"}` so the app's unauthenticated stream probe immediately learns the session is gone instead of waiting 5-10 minutes for purge; non-ended failed-bearer responses stay `{"error": "missing or invalid bearer token"}`.
- `code-index.ts`: `roster`, cap, prune, list/claim rate buckets, same-slot code supersede, revocation check for grants.
- `types.ts`: `ACCOUNT_SYNC`. `wrangler.toml`: `ACCOUNT_SYNC = "1"` in `[vars]` AND `[env.canary.vars]` (vars are not inherited).
- Never log tokens, grants, assertions, pairing codes, slots.

### 3.2 Laptop

`bin/lib/hmd_account_sync.py` (stdlib only, loadable by path) is the interface between the two other laptop tasks:

```
laptop_id() -> str
repo_ref(haid: str, repo: str) -> str
slot(repo: str) -> str
grant_load(relay: str) -> dict | None      # {laptop_grant, gh_id, gh_login, exp, token_sha256}
grant_save(relay: str, grant: dict) -> None
grant_delete(relay: str) -> None
grant_fetch(relay: str, gh_token: str) -> (dict | None, reason)   # reason: ok|unsupported|disabled|rejected|unavailable|rate-limited; file lock per relay
denied(repo) -> list[str]; deny(repo, install_fp); clear_denied(repo)
evictable(records: list[dict], now: int) -> str | None            # device id
enabled() -> bool                                                  # False on HMD_ACCOUNT_SYNC=0|off|false|no
```
CLI: `python3 bin/lib/hmd_account_sync.py status --relay URL --repo DIR` prints `{"enabled":bool,"grant":bool,"gh_login":str|null,"reason":str}`.

Client (`heimdall-relay-client`):
- New flag `--account`, used with `--code X --no-confirm --code-only`. stdin still carries the token; it is used only when no valid grant for the same token hash exists.
- Registers with grant + `roster`; on `unsupported`/`disabled`/`rejected`/`unavailable` falls back to the `gh_token` registration and emits `{"event":"account_unavailable","reason":...}`.
- `.heimdall/app/registered-<code>.json` gains `"account": true|false`.
- When the answer is `account:true`: no window deadline and no scheduled renewal (the supervisor passes a 300 s `HMD_RELAY_CODE_WINDOW_S` today, which would otherwise end the client). On `session_ended` while unbound, open a new session and register with the grant. If no valid grant remains, exit so the supervisor restarts it with a token.
- On `401 laptop grant invalid`: delete grant, fetch once, retry once.
- Applies the no-fail-open rule of 2.3; refuses a bind whose `install_fp` is denied.
- Device record gains `install_fp`, `gh_id`, `via:"account"`, `last_delivered_at` (set only when a frame answers `delivered:true`).
- `session_ended` reason `device_left` on a bound client needs no new code: the existing end path removes the record and discards the stored login (`bin/heimdall-relay-client`, `_remove_pairing_traces()` then `_discard_login()`).

Supervisor (`heimdall-app`):
- Account mode = `enabled()` and repo on. In it: start even without gh; pass `--account`; when the current client has bound a phone, detach it and launch the next (instead of `offered=true`); never exceed the device limit; evict per `evictable`; 60 s gh check; denylist on `disconnect --device`; clear on `connect`/`add-device`.
- If the client's marker says `account:false`, keep today's one-registration behaviour.
- `hmd app status` prints one `account sync:` line.
- `sentinels/hmd-ui.py` `collect_state`: new top-level key `session: {attended}` (true when the repo has a recorded Claude session with a live pid). No existing slice reports it.

### 3.3 App

- `signWithInstallKey`: add domains `hmd-account-list-v1`, `hmd-account-claim-v1`.
- `src/account/api.ts`: `listSessions(accountId)`, `claimSession(accountId, sessionId)`, `leaveSession(route)`; results are tagged unions including `unsupported`, `signed-out`, `rate-limited`, `unreachable`, `gone`. A 404 `no such session` is `gone`; only any other 404 is `unsupported`. Only the configured relay origin, `redirect:'error'` (as `relayApi.ts`).
- `src/account/ledger.ts`: persisted `{accountId: {slot: {sessionId, repoRef, laptopId, dismissed}}}`.
- `src/account/sync.ts`: pure planner `plan(listing, ledger, bindings, now)` -> `{claim[], markOffline[], newLaptops[]}` plus the runner. Claim only `open && online`, not dismissed, no live binding for the slot or (legacy) for `repo_ref` computed from a stored identity; newest `registered_at` per slot; at most 3 claims at once; `retry_after_s` honoured.
- A claim: ephemeral keypair, `claimByCode` (now also returns the first decrypted state), add session bound to that account with `origin:'account'`, `slot`, identity from the state.
- Home: run per signed-in account while focused and foregrounded. Card states "Laptop offline", "No Claude session" (`attended === false`; absent means unknown).
- `MAX_SESSIONS` 32.

## 4. File-disjoint tasks

Waves: R1, L1, A1 in parallel (wave 1); L2, L3, A2 (wave 2; they code to the interfaces above); A3 (wave 3).
Agent `hmd:coder`, model `sonnet`, for all; review and verification on `opus`.

| Task | Repo | Files |
|---|---|---|
| R1 relay | heimdall | `relay/src/{account.ts(new),worker.ts,session.ts,code-index.ts,pairing.ts,types.ts}`, `relay/wrangler.toml`, `relay/README.md`, `relay/test/{account.spec.ts,account-helpers.ts}` (new). Contract file: fix only if wrong, and tell L and A. |
| L1 lib | heimdall | `bin/lib/hmd_account_sync.py`(new), `bin/lib/hmd_devices.py`, `test/account-sync-lib.test.sh`(new) |
| L2 client | heimdall | `bin/heimdall-relay-client`, `test/lib/fake_relay_code.py`, `test/lib/app_account_sync_cases.py`(new), `test/app-account-sync.test.sh`(new) |
| L3 supervisor | heimdall | `bin/heimdall-app`, `sentinels/hmd-ui.py`, `test/use-cases/journeys/12_sessions_follow_your_github.sh`(new), `test/use-cases/mutants.list`, `DATA.md`, `README.md`, `test/lib/app_pair_code_app_cases.py` and `test/app-pair-*.test.sh`, only where 2.5 changes an expectation |
| A1 wire | hmdapp | `relay/contract/account-sessions.json`(copy), `src/account/{api.ts,ledger.ts}`(new) + their `__tests__`, `src/auth/identity.ts` |
| A2 engine | hmdapp | `src/account/sync.ts`(new) + `__tests__`, `src/relay/codeClaim.ts`, `src/store/{pairing.ts,sessions.ts}`, `src/auth/accounts.ts`, `src/profile/useProfileData.ts` |
| A3 screens | hmdapp | `src/home/{HomeScreen.tsx,sessionView.ts,SessionCard.tsx}`, `src/session/sections/confirmForget.ts`, `src/auth/projectScope.ts`, `app/_layout.tsx`, `app/sign-in.tsx`, `src/account/useAccountSync.ts`(new), their `__tests__` |

L1 also owns `release/runtime-files.txt`, regenerated with `bin/heimdall-runtime-closure list > release/runtime-files.txt` after adding the lib. L2 and L3 merge in that order: journey 12 drives L2's client against L2's `fake_relay_code.py`, which must answer the account routes exactly as the contract says.

## 5. Use-case scenarios

Fakes only at the network and GitHub boundaries.

**Relay** (`relay/test/account.spec.ts`; real Worker and DOs, fake GitHub):
- R1 Given a laptop grant and a registered roster session, when a phone of the same `gh_id` lists and claims, then it gets `pairing_code` and `hmd_commit`, its WS binds, and hmd receives `device_bound via account`.
- R2 Given accounts 1 and 2, when 2 lists or claims 1's session, then empty list and 404.
- R3 Given phone A bound, when phone B lists, then A sees `yours`, B does not see it.
- R4 Given a claim never followed by a WS, when 61 s pass, then another install can claim, and the old `pairing_code` is refused.
- R5 Given `identity revoke`, then the old grant registers 401 and the old pass lists 401.
- R6 Given hmd silent for 900 s, then `online:false`, then the unbound entry disappears.
- R7 Given `leave`, then hmd gets `session_ended device_left` and the entry is gone.
- R8 Given a laptop grant used as `gh_assertion` (and the reverse), then 401.
- R9 Given `ACCOUNT_SYNC="0"`, then 503 on grant, list, claim.
- R10 Given a roster session, when its code is typed (`/pair/code`), then it binds `via code` (old app).

**Laptop** (`test/app-account-sync.test.sh`, journey 12; real client and `hmd app`, fake relay and fake gh):
- L1 A developer signed in starts a session; their phone lists and claims with nothing typed; status lists it; the session got a notice. The token left the laptop once across two repos.
- L2 Second phone joins without any laptop action.
- L3 A claim with another `gh_id`, or `via` missing or unknown, is refused and nothing is sealed.
- L4 `disconnect --device`, then the same phone claims again: refused. After `add-device`: accepted.
- L5 gh signed out: nothing offered, QR hint, pairing kept; signs in: roster appears without restarting.
- L6 gh switches account: account-bound pairings revoked.
- L7 Old relay (404): one code registration, today's behaviour.
- L8 Repo off, `HMD_PAIR_WINDOW=0`, `HMD_ACCOUNT_SYNC=0`: no grant request, no roster.
- Mutants: the `via` refusal removed; the denylist not sent; the off switch ignored. Each must turn journey 12 red.

**App** (jest; real stores and engine, fake `fetch` and relay socket):
- A1 Signed in, two laptop sessions listed: both cards appear with no input.
- A2 A third appears on the next poll; one goes offline and says so; a removed one is marked ended.
- A3 Forget a card: `leave` sent, not reclaimed; restore brings it back.
- A4 Sign out: `leave` per session, cards gone. Second account's cards untouched.
- A5 Relay without account routes: code entry works as today, no error loop.
- A6 401: sign-in screen, then recovery lists again.
- A7 Never signed in, GitHub fails: QR reachable and pairs.
- A8 First session from an unknown `laptop_id` shows the new-laptop banner once.
- A9 Commitment mismatch: nothing stored.

## 6. Acceptance criteria

Each task runs only its own tests, once.

| Task | Commands (exit 0) |
|---|---|
| R1 | `cd relay && npm ci && npx tsc --noEmit && npx vitest run test/account.spec.ts`; `grep -q 'ACCOUNT_SYNC' relay/wrangler.toml` |
| L1 | `bash test/account-sync-lib.test.sh` (asserts every `derivations` vector of the contract) |
| L2 | `bash test/app-account-sync.test.sh`; `grep -q 'hmd_account_sync' bin/heimdall-relay-client` |
| L3 | `bash test/use-cases/run.sh --only 12_sessions_follow_your_github`; `grep -q 'account sync:' bin/heimdall-app` |
| A1 | `npx jest src/account/__tests__/api src/account/__tests__/ledger && npx tsc --noEmit`; `cmp relay/contract/account-sessions.json <heimdall>/relay/contract/account-sessions.json` |
| A2 | `npx jest src/account/__tests__/sync src/store/__tests__ && npx tsc --noEmit` |
| A3 | `npx jest src/home app/__tests__ && npx tsc --noEmit && npm run lint` |

Falsifiability: every no-fail-open rule has a mutant or a RED-first test. Oracle: the relay and laptop both assert the contract's vectors and response rows; no code author writes the other side's expected values.

Release gate (recommend to the developer immediately before the final merge, never start unasked): heimdall `bash test/use-cases/run.sh` for a push (about minutes; no model tokens); a release needs `bash test/run-all.sh` (45-60 min) for `release/ship.sh`. hmdapp: `npm run lint && npm test`.

## 7. Deployment and app release

Presence checked on this machine 2026-12-26, values never read.

**Relay.** Merge to heimdall `main` and push -> CI, canary, production. Needs GitHub environments `relay-canary` and `relay-production` with secret `CLOUDFLARE_API_TOKEN` and variable `CLOUDFLARE_ACCOUNT_ID`: present in both. Worker secrets `RELAY_SIGNING_SECRET`, `GITHUB_CLIENT_SECRET`, `RELAY_IDENTITY_SECRET`: not checked (would contact Cloudflare); code pairing working today implies the last two exist in production, UNVERIFIED. Manual fallback `cd relay && npm ci && npx wrangler deploy`: `wrangler` on PATH and a wrangler login file present; `relay/node_modules` wrangler not installed. Rollback: set `ACCOUNT_SYNC="0"` and push, or `wrangler rollback`.

**heimdall (npm + GitHub Release).** `release/ship.sh --dry-run`, then `release/ship.sh`. Needs a green full-sweep receipt at HEAD, `gh` signed in (yes), npm auth in `~/.npmrc` (token lines present, validity not checked), `minisign` (present) and `~/.heimdall/signing/heimdall-signing.key` (present).

**App.** Bump `version`, iOS `buildNumber`, android `versionCode` in `app.json` (now 1.2.0 / 14 / 20). Android: `bundle exec fastlane android internal` then `promote`. Upload keystore, Keychain item `hmdapp-android-upload`, `~/.config/hmdapp/google-services.json`: present. `HMDAPP_PLAY_JSON_KEY`, `GOOGLE_SERVICES_JSON`: unset in this shell (the Play key file location is unverified). iOS: `bundle exec fastlane ios beta` then `release`; `APPLE_TEAM_ID`, `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_PATH`: unset; no `.p8` in `~/.hmdapp-release` (other places not searched). `eas` is not installed and not needed.

## 8. Risks

| Risk | Prob | Impact | Mitigation | Owner |
|---|---|---|---|---|
| Relay compromise or lie pairs an attacker silently | low | high | per-phone notice, kill switch, revokes; stated to users in DATA.md | L3 |
| Third-party GitHub token registers a fake laptop | low | high | new-laptop banner with Remove; Q3 | A3 |
| Device-flow phishing yields a phone pass | low | high | laptop notice naming the device; `identity revoke` | L3 |
| New `via` value falls into the unauthenticated QR branch | med | high | refusal rule + mutant | L2 |
| Phone claims in a loop (merge, dismiss, error) | med | med | ledger keyed by slot, backoff, planner unit tests | A2 |
| Device slots fill with dead installs | med | low | same-`install_fp` supersede, 24 h eviction | L1/L3 |
| Extra idle relay sessions cost DO duration | med | med | roster legs use the default hibernatable WebSocket; a session on the ndjson fallback keeps its DO resident, so R1 logs the leg type at registration for the operator to see the share | R1 |
| Spare-session gap after a bind delays a second phone | high | low | 5 s supervisor poll + 15 s app poll | L3 |
| Locked Keychain read as sign-out | low | med | only explicit no-token twice; sign-out revokes nothing | L3 |
| Pushing the contract file deploys production | high | low | say so before the push | merger |

## 9. Questions for the operator

Defaults are written into the design; coders proceed unless told otherwise.

- **Q1.** Phone cannot sign in to GitHub: (a, default) sign-in screen offers "Pair by QR instead" after a failure (changes login-gate decision D7); (b) keep the gate, no phone use until sign-in works.
- **Q2.** Laptop runs `gh auth logout`: (a, default) paired phones stay, no new ones; (b) revoke every account-bound pairing.
- **Q3.** A laptop the phone has never seen: (a, default, per the requirement) binds by itself with a banner; (b) one tap "Trust this laptop" once per laptop.

## 10. Verification status

Read in source: relay routes and DO handlers, identity verification, client bind path and end path, supervisor loop, app pairing and stores. Two Cloudflare pages fetched (2.2). UNVERIFIED: whether DO calls count as internal services; how `handleIndexResolve` leaves the code entry after a release today; Worker secrets; Play key location. No test suite was run; the live relay was not contacted; this plan has had no separate reviewer pass (no agent-spawn tool in the authoring session).

## OUT OF SCOPE

- Push channel for the session list; background polling or push notification for new sessions.
- Organisation or team sharing; sessions of other GitHub accounts; non-GitHub identity.
- Re-keying or changing the E2E scheme; defeating a malicious relay (would need a compare or a phone key pinned on the laptop).
- One card per Claude session.
- Syncing `hmdapp/relay` source with `heimdall/relay` (delete-the-stale-copy is a separate task).
- Removing code, QR or confirm pairing.
- Performing any deploy or release.
