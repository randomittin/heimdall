# Switch model and AI of a running hmd session from the phone

Date: 2026-12-29. Repos: heimdall (laptop, base `92e708b`), hmdapp (app). Status: built (tasks T0-T5, branches `feat/phone-model-ai-switch`) with the recommended defaults of section 10; where the build differs from the design the text says "As built".

Operator requirement, verbatim: "auto pairing by github along iwht model switch and AI switch from app itself is needed too". Auto pairing is designed and built (`2026-12-26-github-auto-login.md`). It is out of scope here; nothing below may change it.

## 0. Summary

- Cloud model changes and cloud <-> local changes: the launcher's supervisor (`bin/lib/hmd_supervise.sh`) ends its own `claude` child at an idle boundary and starts a new one with `--resume <id>`, the chosen `--model` and the chosen backend. No launcher re-exec: the same shell swaps the child command, so rollback is "start the previous command again".
- Local -> local (auto / fast / strong): live. The session gateway reads a strategy file on each request. No restart.
- The target is proved before the old session is touched (local server started and probed; one cloud probe call). A failed preflight changes nothing.
- One new phone action, `session-switch`; one new state block, `ai_switch`; capability `switch-v1`.
- "AI" in v1 means Claude (cloud) or local models. Cursor, Codex, agy and Grok are not switchable from the phone (section 9).

## 1. What can change in a running session (from code)

| Change | How | Why |
|---|---|---|
| Cloud model | relaunch with `--resume <id> --model <m>` | No external API changes a live TUI's model. `/model` is typed by a person; phone messages arrive as hook context (`bin/heimdall-inbox-deliver`), never as slash commands. `select_model` (`bin/heimdall`) passes no flag today. |
| Cloud <-> local | relaunch | Routing is the child's environment plus `--settings`, fixed at spawn (`bin/lib/hmd_local_session.py` `run`). |
| Local strategy | live | `Engine.handle` (`bin/lib/hmd_local_strategy.py`) reads the strategy per request. Only the conversation pins (`_pins`) need clearing. Tool requests (most of a Claude Code session) always go to one model, so `auto` and `fast` differ little. |
| Another CLI | not possible with the same conversation | `bin/heimdall --resume` gives other backends a transcript or checkpoint preamble, not the session. Their hooks also differ, so the phone could lose the way back. |

### 1.1 Moving a conversation between cloud and local

| Direction | Known | Not yet known |
|---|---|---|
| Claude -> Claude, other model | The API drops thinking blocks the new model cannot read; the request does not fail (Anthropic preserved-thinking docs, "Switching models mid-conversation"). | E2 |
| Cloud -> local | Measured 2026-12-29: `llama-server` `/v1/messages` with a signed `thinking` block in history answered 200, correctly. | E3 (through Claude Code, with tool calls) |
| Local -> cloud | Measured: `llama-server` emits `thinking` blocks with `"signature":""`, and local transcripts on this laptop hold them, with `"model":"qwen"` / `"muse"`. The API rejects a bad signature with 400. Claude Code 2.1.358 contains a strip-and-retry path for rejected thinking signatures. | E1 (does that path cover `""`) |

The "Not yet known" points were settled by E1-E3 (section 8), run 2026-12-29: passed.

The transcript records the model that answered, so every relaunch passes `--model` (never leaves resume to restore `qwen`).

As built (measured offline, 2.1.358): a resume without `--model` does not restore `qwen`; it goes on with the model the last turn asked for (`requestedModel` in the transcript; `message.model` is who signed the answer) or, when that is not recorded or is retired, with the configured one. `--model default` is the built-in default, whatever the person has configured. So a relaunch onto a choice passes `--model`, the way back mostly goes without it (4.1 step 7), and `claude:default` passes the configured model: `ANTHROPIC_MODEL` (an `env` block of the settings before the environment), then `model`, each from the folder's `.claude/settings.local.json`, its `.claude/settings.json`, `~/.claude/settings.json`; only with none of them `default`. Managed settings are not read.

### 1.2 Sizes

Measured on this laptop: `qwen` (fast) ctx 131072, `muse` (strong) ctx 32768. hmd's own prompt takes about 37,000 tokens in a cloud session and about 5,000 in a local one (its lean prompt, the default there since 2026-12-30). Claude Code compacts no earlier than 100,000 (`MIN_COMPACT_WINDOW`), and the gateway reserves 31,072 for the answer.

- A choice is available only when `context - 31072 >= max(session_tokens, room)`. `room` is 16,000 for a local model whose sessions get the lean prompt, else 40,000.
- `local:fast` / `local:auto` use the fast model's context. Today: sessions up to 100,000 tokens.
- `local:strong` is unavailable with a 32768 strong model (`context-too-small`); in a session it would overflow to the fast model anyway (`Engine._fit`).
- Claude window: opus, sonnet (`sonnet[1m]`), fable 1,000,000; haiku taken as 200,000 (conservative, `bin/heimdall-model-resolve`).
- `session_tokens` = `input + cache_read + cache_creation + output` of the last non-sidechain assistant `usage` in `~/.claude/projects/*/<sessionId>.jsonl`, read from the tail and cached by size and mtime. No assistant turn = 0. Transcript unreadable = local choices `session-size-unknown`.

## 2. Approaches

| | Approach | Trade-off |
|---|---|---|
| A (chosen) | Supervisor swaps the child with `--resume`; local strategy live | Reuses the supervisor, restart gate, resume, gateway. Costs a few seconds and, on cloud, an uncached first request. |
| B | One permanent hmd gateway in front of both cloud and local, routing live | No restart, but hmd would proxy cloud credentials and rewrite models under Claude Code (compaction window, thinking binding, cache). It would also weaken "local means local". Rejected. |
| C | Type `/model` into the terminal via tmux | Works only with a configured tmux target, cannot change backend, gives no confirmation. Rejected. |

## 3. Sessions that cannot be switched

The supervisor only runs for an interactive `hmd` with a TTY and `HMD_AUTO_RESTART` not `off`. It publishes a record; no record means not switchable. The phone is told through `ai_switch`:

| `reason` | When | App text |
|---|---|---|
| `unsupervised` | plain `claude`, the `claude` shell shim (`hmd route claude`), `-p`, pipe, `--team`, `HMD_AUTO_RESTART=off` | "This session was not started with `hmd` in a terminal, so the phone cannot switch it." |
| `multiple-sessions` | two or more live supervised launchers in this repo | "Several hmd sessions are running in this repo." |
| `backend-unsupported` | launcher runs agy / cursor / codex / grok | "Switching works for Claude and local sessions." |

`supported:false` carries no choices, and `session-switch` is absent from `controls.actions`; a forced command is refused with the same code.

## 4. Behaviour

### 4.1 Sequence

`queued` -> `preparing` (old session fully usable) -> waits for a safe moment (`queued` with `blocked`) -> `switching` -> `done` | `rolled-back` | `failed`. Also `expired` (900 s) and `cancelled`.

1. **Preflight, local target.** `bin/heimdall-local start` in the background, stdin `/dev/null`, output to a log (nothing may write to the TTY the TUI owns; same for step 2) (starts the server when `serve` is configured, loads models; up to 2 min start, 10 min per model), require the target role's model, re-check its context against `session_tokens`, then one `max_tokens:1` request to it. Down and no `serve`: the choice is already `local-down`. Loading: phone shows `preparing`.
2. **Preflight, cloud target.** `claude --safe-mode -p "Reply OK" --model <m> --tools "" --no-session-persistence`, 60 s, with the environment the new child will get. Catches not signed in, no model access, no network. Costs one tiny call.
3. **Safe moment.** `heimdall-restart-gate --for switch`: supervised; claude `status == idle` for 3 s; no live subagents, sweeps or background tasks; keyboard quiet 30 s. Skips the update-only conditions (opt-out file, pending update, Stop timing, loop guard, git mid-operation). Two SAFE answers, as today. The gate's reason token is shown as `blocked`.
4. **Busy turn.** Nothing is interrupted. The request waits; the app offers the existing Stop turn button. Choosing the current choice cancels a waiting request. A different choice replaces it. From `switching` on: `switch-in-progress`.
5. **Swap.** Size re-check, one TERM to the supervisor's own child, tty restore, start the new child. If the conversation has no transcript yet, start without `--resume`. As built there is no `heimdall-checkpoint write` here (an update restart runs one): it also writes `.planning/settings.json`, which would break I8. Claude's own SessionEnd hook, which runs when the TERM ends it, saves a checkpoint as on any exit (that one stamps phase and time there, never the choice).
6. **Ready.** New claude's `~/.claude/sessions/<pid>.json` shows `idle` within 90 s (180 s local). Then `done`.
7. **Rollback.** Child exits before ready, or not ready in time: the new command never gets the `--continue` / fresh fallback. Start the previous command with the same session id (which keeps that fallback), report `rolled-back` with a reason. One rollback; if that dies too, print the command that opens that conversation again: `hmd via claude-code --resume <id>` or `hmd via local --resume <id>`. As built `hmd --resume <id>` passes a conversation id to claude (before, it picked only a background session and otherwise continued the last conversation).
8. **TERM ignored** 20 s: `failed` / `term-ignored`, session left alone. A later exit 143 restarts the **previous** command.

As built:
- Step 5 first looks at every file that the new and the previous command need. One missing: `failed` / `start-failed`, old child untouched.
- Steps 7 and 8: the previous command comes back on the model that was running: with the `--model` it had been given while it had not answered yet, afterwards without one (1.1), and with its last model named when the failed child had answered in between. A `/model` typed with no answer after it is not in the conversation and is not brought back, as with any resume.
- Step 8: a later exit 143 restarts the command that child ran: the previous one, or, when it was the new child that was not ready and would not end, the new one with the local model chosen since.

A phone-started side run (quick ask, launch) may stay local after a switch to cloud if the relay client was started from a local session (`bin/lib/hmd_local_context.py`); that errs safe and is left alone.

The claude pid of a local child is a grandchild (launcher -> gateway python -> claude). The supervisor resolves it: `sessions/<child>.json`, else the child of that pid that has one.

### 4.2 Telling the person in the session

The supervisor prints `[heimdall] phone switched this session: <from> -> <to> - same conversation`. A locked hook (`bin/heimdall-switch-notice`, SessionStart + UserPromptSubmit + Stop) consumes a one-shot notice file and returns `systemMessage` plus `additionalContext`, so it is visible in the TUI and the model knows. Failures and rollbacks say so too.

### 4.3 Invariants (the ledger every task reads)

| Id | Invariant |
|---|---|
| I1 | A session on local goes to cloud only through an accepted phone command with `confirm:true` (and, if its origin is local, the laptop consent), or through a rollback to the cloud config it came from. |
| I2 | If the chosen backend is local and cannot be applied (supervisor setup fails, after an update restart), nothing is launched. Never fall back to cloud. |
| I3 | `origin` (backend the launcher first started on) and the current choice survive update restarts: env `HMD_SWITCH_ORIGIN` / `HMD_SWITCH_CHOICE`, honoured only when `HMD_LAUNCHER_PID == $$`. |
| I4 | A failed preflight leaves the old child, its pid and its transcript untouched. |
| I5 | The supervisor signals only its own child, TERM only. |
| I6 | No phone byte reaches argv, env or a path: a choice id is looked up in a fixed table; both sides validate it. |
| I7 | Pairing, relay session and session code are unchanged by a switch. |
| I8 | A switch never changes `.planning/settings.json`, `ai-backend` or `local.json`. It is for this launcher's lifetime. |
| I9 | Switches do not consume `HMD_RESTART_MAX`. |

## 5. Wire contract

### 5.1 Capability

`switch-v1` in hmd's `caps`, listed only while `ai_switch.supported` is true. Conditional on purpose: the exact cap lists in existing tests and `relay/contract/wire.json` stay byte-identical, so nothing under `relay/**` changes (a push touching it deploys the relay). The app needs no new entry in `APP_CAPS`.

### 5.2 Action

Sealed relay command, registered by a new module in `ACTION_MODULES`. Class `risky-write`.

```
{"action":"session-switch","params":{"choice":"<id>","confirm"?:true,"rid"?:"..."}}
ack ok  {"ok":true,"of_seq":N,"id":"w-<8 hex>","result":{"choice":"local:auto","effective":"at-idle"|"next-request"}}
        detail: unchanged | cancelled
```

Choice ids (closed table, at most 8): `claude:default`, `claude:opus`, `claude:sonnet`, `claude:haiku`, `claude:fable` (listed only when `heimdall-model-resolve fable` exits 0), `local:auto`, `local:fast`, `local:strong`. `local:auto` = the configured strategy when it is `ensemble`/`route`/`waterfall`, else the default (`waterfall`).

Refusals, in this order: `controls-off`, `bad-params`, `unsupervised` | `multiple-sessions` | `backend-unsupported`, `unknown-id`, `choice-unavailable`, `not-allowed` (cloud from a local-origin session without laptop consent), `confirm-required` (every `claude:*` that changes something), `switch-in-progress`, `rate-limited` (+`retry_after_s`), `unavailable`, `write-failed`, `timeout`.

### 5.3 State

Additive key on `/api/state` and every state frame. Absent = the laptop is too old.

```json
"ai_switch": {
  "v": 1, "supported": true, "reason": null,
  "origin": "claude",
  "current": {"ai": "claude", "choice": "claude:default", "model": "claude-opus-5-6"},
  "session_tokens": 48211,
  "choices": [{"id":"local:auto","ai":"local","label":"Local models (auto)","available":true,"reason":null,"confirm":false}],
  "pending": {"id":"w-1a2b3c4d","choice":"local:auto","status":"queued","blocked":"not-idle","requested_at":0,"expires_at":0},
  "last": {"id":"w-0f0e0d0c","choice":"claude:opus","outcome":"done","reason":null,"at":0}
}
```

- `ai`: `claude` | `local` | `third-party` (launched under `hmd fallback` switch routing). `model` signed the conversation's last answer, matched against `[A-Za-z0-9._\[\]-]{1,64}`, else null; null too from a switch to the first answer after it, when the last one is still the previous model's (the app shows only the AI's name then).
- `status`: `queued` | `preparing` | `switching`. `outcome`: `done` | `rolled-back` | `failed` | `expired` | `cancelled`.
- Choice `reason`: `session-too-large`, `session-size-unknown`, `context-too-small`, `local-down`, `not-signed-in`, `fallback-switch-on`, `laptop-consent-needed`.
- `last.reason`: `local-start-failed`, `local-model-missing`, `cloud-probe-failed`, `session-too-large`, `start-failed`, `ready-timeout`, `term-ignored`.
- `local-down` means unreachable with no `serve`. Down with `serve` stays available. The probe is loopback, 1 s, cached 10 s.

### 5.4 Compatibility

| | old app | new app |
|---|---|---|
| old laptop | today | no `ai_switch` -> card says "Update hmd on your laptop to switch from here." |
| new laptop | ignores `ai_switch`; drops the unknown action name; never sends it | full feature |

### 5.5 Files between phone side and launcher

In `$HEIMDALL_HOME/restart/<launcher_pid>/` (0700, files 0600, atomic rename): `launcher.json` (pid, process start time, repo realpath, child pid, ai, choice, origin, cloud_ready, routed, and what the child was started with: model, session, mark = the transcript's size then), `switch.json` (request), `switch-status.json`, `local-strategy`, `notice.json`, `preamble` (the supervisor's copy of the launcher's temp preamble, given to every child: macOS empties `/tmp` after three idle days). After writing `switch.json` the phone side sends `USR1` only when the recorded pid's start time still matches, and re-sends while a request stays unacknowledged for 5 s. The supervisor writes `launcher.json` only after its trap is installed and removes it before any exec or exit. It touches `<repo>/.heimdall/ui/switch.rev` on each status change (added to `WATCH_SOURCES`).

## 6. Security

- Closed list computed on the laptop; I6.
- Class `risky-write`; `confirm:true` for every cloud target (it sends the conversation to a cloud provider and can cost money). App also runs the device check (`guardConsequential`) for cloud targets.
- Local-origin sessions: cloud needs `hmd app remote-cloud on`, typed at a terminal (same writer and tty rule as `companion_remote_switches.py`). Refused inside a local session by `hmd_local_guard`; run it as `hmd via claude-code app remote-cloud on`. The supervisor checks it again before the swap.
- Kill switch (`hmd app controls off`), audit line in `controls-audit.jsonl` (new allowed field `choice`), rate limits `((3, 3/60), (10, 10/3600))` (3 a minute, 10 an hour) on top of the global bucket.
- With fallback state `switch`, a cloud child would go to a third party: cloud choices are `fallback-switch-on`, and a launcher already routed reports `ai:"third-party"`.
- Trust boundary, unchanged: a process running as the same user (the session's own agent included) can write these files. It can already start a cloud `claude` itself. This is not a sandbox.

## 7. App UI

A card "AI and model" on the Status tab under Controls (`app/(tabs)/session.tsx`), relay route only.

| State | Shows |
|---|---|
| hidden | demo session, no live relay route, or no `controls` block |
| unsupported laptop | `controls` but no `ai_switch`: update text |
| not switchable | `supported:false`: the text of section 3 |
| current | "Claude - claude-opus-5-6" or "Local models - qwen", and size in tokens |
| choices | list; unavailable rows disabled with the reason in words |
| confirm | cloud only: "Sends this whole conversation (about N tokens) to Anthropic and can cost money." then device check |
| pending | "Waiting for the turn to finish" / "Preparing local models" / "Switching", with Cancel while `queued` or `preparing` |
| done / failed | from `last`, once: "Switched to X" or "Could not switch: reason. Still on Y." |
| unknown | ack wait ran out: the existing "Sent, waiting for confirmation" with Retry on the same `rid` |

No optimistic state: what is shown as current comes from the state frame. All laptop strings render as `Text`.

## 8. Experiments (they spend cloud calls): E1-E3 run 2026-12-29, all passed

As built, E1 passing means T3 needed no transcript copy. To run them again, in an empty directory. `S=$(uuidgen | tr A-Z a-z)` before each; `L=/Users/rally/src/heimdall-wt-switch/bin/heimdall-local`.

E1, local -> cloud (gates task T3):
```
$L run -- claude -p "Remember the word PINEAPPLE. Reason briefly, then say ok." --session-id $S
claude -p --resume $S --model sonnet "Which word? One word." --output-format json | jq '{is_error,result,session_id}'
```
Pass: `is_error:false`, `PINEAPPLE`, same id. Fail: T3 also copies the transcript without empty-signature thinking blocks to a new session id before a cloud start and resumes that copy; re-run E1 against the copy.

E2, resume with a model:
```
claude -p "say hi" --session-id $S --model opus
claude -p --resume $S --model default "which model are you" --output-format json | jq '{is_error,session_id,modelUsage}'
```
Pass: same id; `default` accepted. Then, in a spare terminal, `claude --resume <id of a session over 150k tokens> --model sonnet`: note whether a "Resume from summary" dialog appears. If it does, T3 must find the setting that suppresses it; until then that case reports `ready-timeout` and rolls back.

E3, cloud -> local with tool calls:
```
claude -p "Run: echo PINEAPPLE with Bash" --session-id $S --dangerously-skip-permissions
$L run -- claude -p --resume $S --model default "What did the command print?" --output-format json | jq '{is_error,result}'
```
Pass: `is_error:false`, `PINEAPPLE`.

## 9. Left out on purpose

Cursor / Codex / agy / Grok from the phone; effort level; choosing individual local model files or editing `local.json`; automatic compaction before a switch; switching unsupervised or background sessions; choosing among several sessions of one repo; saving the choice for the next launch; direct (non-relay) route; rollback after a successful start when a later turn errors (switch back from the phone).

Found while reading, not fixed here: update restarts never fire for local sessions, because `bin/heimdall-restart-request` requires claude's parent to be the launcher and in a local session it is the gateway.

## 10. Decisions needed from the operator

| | Question | Recommended default |
|---|---|---|
| D1 | May the phone move a session that started `via local` to cloud with only its confirm? | No: also require `hmd app remote-cloud on` once at the laptop. Sessions that started on cloud need only the confirm, including the return from local. |
| D2 | Must "switch AI" include Cursor / Codex / agy / Grok? | Not in v1. It would be a new conversation from a summary, and the phone may lose control of the session. |
| D3 | A conversation too big for local models (today over 100,000 tokens): refuse, or compact automatically (one more cloud call, lossy)? | Refuse with the reason; `/compact` at the laptop. |
| D4 | Run E1-E3 (a few cloud calls)? | Yes, before T3. Run 2026-12-29: passed. |

## 11. Tasks

`decompose` was run; its graph assumed a new supervisor and unverified paths, so the split below follows the existing code instead. All in worktrees, never the live checkout. Each task's Read first: this file (sections 4.3 and 5) plus the files listed.

### T0: journey and expected traces (written from this spec, not by an implementer)
- Wave 1. Dependencies: none. Agent: `hmd:test-runner`. Model: `sonnet`, default.
- Read first: `test/use-cases/lib.sh`, journeys `08_pair_a_phone.sh`, `10_update_lands_and_session_returns.sh`, `test/fixtures/fake-claude/fake-claude.sh`, `test/lib/fake-relay.py`.
- Files: create `test/use-cases/journeys/13_phone_switches_model_and_ai.sh`, `test/fixtures/switch-trace/*.expected`, `test/lib/fake_llama.py` (loopback `/v1/models`, `/v1/messages`); modify `test/fixtures/fake-claude/fake-claude.sh` (answer `-p` probes, record `--model` and whether a gateway URL is set).
- Scenarios, each a normalised trace (child starts: ai, model flag, resume id) diffed against its `.expected`:
  1. Given a busy cloud session with a paired phone, when the phone picks `local:auto`, then nothing restarts until the turn ends, the same conversation continues on local, the session says the phone switched it, and the relay session and code are unchanged.
  2. Given a cloud session and a local server that exits on start, when the phone picks local, then the same cloud child keeps running and the phone reads `failed` / `local-start-failed`.
  3. Given a session started `via local`, when the phone picks cloud: `not-allowed`; after consent: `confirm-required`; with confirm: it switches, then switches back.
  4. Given the new child dies on start, then the previous one comes back on the same conversation and the phone reads `rolled-back`.
  5. Given a plain `claude` session, then the phone reads `unsupervised` and a forced command is refused.
  6. Given a switched-to-local session, when an update restart happens, then it comes back on local.
- Done when: the journey exists and fails on `main` for the missing feature.

### T1: shared protocol module
- Wave 1. Dependencies: none. Agent: `hmd:coder`. Model: `sonnet`, default.
- Read first: `bin/lib/companion_remote_switches.py`, `hmd_local_llama.py`, `hmd_local_server.py`, `hmd_local_session.py`, `hmd_private_state.py`, `bin/heimdall-model-resolve`.
- Files: create `bin/lib/hmd_session_switch.py` (choice table, record read/write, session id -> transcript model and tokens, availability, state block builder, preflight, argv/env for a choice; CLI verbs for the bash supervisor), `test/session-switch-protocol.test.sh`.
- Acceptance:
  - [ ] `bash test/session-switch-protocol.test.sh` exits 0, covering: every choice id maps to fixed argv; an unknown id is refused; the size rule at 100,000 / 100,001 tokens; 32768 gives `context-too-small`; dead pid record ignored; two records give `multiple-sessions`; a symlinked record is refused.
  - [ ] `grep -q "claude:default" bin/lib/hmd_session_switch.py`
- Verify: `bash test/session-switch-protocol.test.sh`

### T2: phone app
- Wave 1. Dependencies: none (contract is section 5). Agent: `hmd:coder`. Model: `sonnet`, default. Repo: hmdapp.
- Read first: `CLAUDE.md`, `src/controls/*`, `src/contract/types.ts` (~580), `src/contract/guards.ts` (`parseControls`), `src/relay/protocol.ts` (`ControlCommand`), `src/security/actions.ts`, `src/security/__tests__/noShell.test.ts`.
- Files: create `src/controls/aiSwitch.ts`, `src/controls/AiSwitchSection.tsx`, `src/controls/__tests__/aiSwitch.usecase.test.tsx`; modify `src/contract/types.ts`, `src/contract/guards.ts`, `src/relay/protocol.ts`, `src/controls/model.ts`, `src/controls/useControls.ts`, `src/security/actions.ts` (`ai-switch`, gated for `claude:*`), `src/security/__tests__/noShell.test.ts`, `src/demo/useDemoSession.ts` and `src/demo/DemoTransport.ts` (only as the wider command union requires), `app/(tabs)/session.tsx`. Byte-copied relay contracts are not touched.
- Scenarios: pick local on a busy session -> waiting -> switched; pick cloud -> confirm and device check -> sent with `confirm:true`; failed switch says why and what it is still on; old laptop shows the update text; an unreadable `ai_switch` block offers nothing; cancel while waiting.
- Acceptance:
  - [ ] `npx jest src/controls src/contract src/security` exits 0
  - [ ] `npx tsc --noEmit` exits 0
  - [ ] `npm run lint` exits 0
  - [ ] `grep -q "session-switch" src/security/__tests__/noShell.test.ts`
- Verify: `npx jest src/controls/__tests__/aiSwitch.usecase.test.tsx`

### T3: launcher side
- Wave 2. Dependencies: T1; E1-E3 results. Agent: `hmd:coder`. Model: `opus`, high (session-ending code).
- Read first: `bin/lib/hmd_supervise.sh`, `hmd_restart_gate.py`, `hmd_local_strategy.py`, `hmd-local-launch.sh`, `bin/heimdall` lines 271-283, 2339-2348, 4975-5036, 7030-7055.
- Files: create `bin/lib/hmd_supervise_switch.sh`, `bin/heimdall-switch-notice`, `test/supervise-switch.test.sh`; modify `bin/lib/hmd_supervise.sh` (publish record, serve `switch.json`, normalise the local `run -- claude` prefix, strip `--resume`/`--continue`/`--model`/positional prompt, swap, ready, rollback, I2), `bin/lib/hmd_restart_gate.py` (`--for switch`), `bin/lib/hmd_local_strategy.py` (strategy file from `HMD_LOCAL_STRATEGY_FILE`, closed set, clear pins on change), `hooks/hooks.json`, `hooks/hooks.metadata.json` (locked, `remote_toggle:false`), and `bin/lib/hmd_session_switch.py` only if E1 fails. `bin/heimdall` is not edited.
- Acceptance:
  - [ ] `bash test/supervise-switch.test.sh` exits 0 (swap, rollback, TERM ignored, no transcript, I2, I3, I9, live strategy change)
  - [ ] `bash test/supervise-restart.test.sh` exits 0
  - [ ] `bash test/restart-gate.test.sh` exits 0
  - [ ] `bash test/hmd-local.test.sh` exits 0
  - [ ] `bash test/hooks-metadata-drift.test.sh` exits 0
- Verify: `bash test/supervise-switch.test.sh`

### T4: laptop phone side
- Wave 2. Dependencies: T1. Agent: `hmd:coder`. Model: `sonnet`, default.
- Read first: `bin/lib/companion_ui_controls.py`, `companion_quick_ask.py` (`register_actions`), `companion_remote_switches.py`, `bin/heimdall-relay-client` `_feature_caps`, `sentinels/hmd-ui.py` `collect_launch` and `WATCH_SOURCES`, `test/heimdall-controls-relay.test.sh`.
- Files: create `bin/lib/companion_session_switch.py`, `test/companion-session-switch.test.sh`; modify `bin/lib/companion_ui_controls.py` (`ACTION_MODULES`, `CLASS_RISKY_WRITE` in the kit, `choice` audit field), `bin/lib/companion_remote_switches.py` (`cloud` switch, `remote-cloud`), `bin/heimdall-app` (delegate), `bin/heimdall-relay-client` (conditional cap), `sentinels/hmd-ui.py` (`ai_switch`, `switch.rev`, HTTP status for the new codes).
- Acceptance:
  - [ ] `bash test/companion-session-switch.test.sh` exits 0 through the real relay client: every refusal of 5.2 in order, audit line, kill switch, rate limit, I1
  - [ ] `bash test/heimdall-controls.test.sh` exits 0
  - [ ] `bash test/heimdall-controls-relay.test.sh` exits 0
  - [ ] `bash test/heimdall-remote-switches.test.sh` exits 0
  - [ ] `bash test/relay-contract-fixtures.test.sh` exits 0
  - [ ] `test -z "$(git diff --name-only origin/main -- relay/)"`
- Verify: `bash test/companion-session-switch.test.sh`

### T5: wire the gate, ship list, docs
- Wave 3. Dependencies: T0, T3, T4. Agent: `hmd:coder` (graded afterwards by `hmd:verifier`). Model: `sonnet`, default.
- Read first: `test/use-cases/run.sh`, `test/use-cases/mutants.list`, `bin/heimdall-runtime-closure`.
- Files: modify `test/use-cases/mutants.list`, `release/runtime-files.txt` (regenerated by `bin/heimdall-runtime-closure`), `README.md` (phone section). As built also `bin/heimdall` and `bin/lib/hmd_supervise_switch.sh` (`--resume <id>`, section 4.1 step 7) and `CHANGELOG.md`.
- Mutants that must go RED on journey 13: preflight result ignored; `--resume` dropped on swap; cloud accepted without `confirm`; rollback starts the new command instead of the previous; update restart forgets the choice.
- Oracle gate: no domain in `evals/oracles/registry.json` matches. `gate_type: trace-diff`, `independent: true`: the expected traces come from T0's author, who writes no product code. Falsifiable through the mutants.
- Acceptance:
  - [ ] `bash test/use-cases/run.sh --only 13_phone_switches_model_and_ai` exits 0 with every mutant killed
  - [ ] `bash test/lean-runtime-closure.test.sh` exits 0
- Verify: `bash test/use-cases/run.sh --only 13_phone_switches_model_and_ai`
- Done when: journey green, mutants red.

### Per-task skills, patterns, done

| Task | Skills | Pattern to follow | Done when |
|---|---|---|---|
| T0 | `superpowers:test-driven-development` | `test/use-cases/journeys/10_update_lands_and_session_returns.sh` | journey fails on `main` only for the missing feature |
| T1 | `superpowers:test-driven-development` | `bin/lib/companion_remote_switches.py` (`switch_enabled`, fail-closed reads); `bin/lib/hmd_local_session.py:31` | protocol test green |
| T2 | `superpowers:test-driven-development` | `src/controls/ControlsSection.tsx`, `src/controls/useControls.ts` | scenarios, types, lint green |
| T3 | `superpowers:test-driven-development`, `superpowers:systematic-debugging` | `bin/lib/hmd_supervise.sh` (`_hmd_sv_decide`, `_hmd_sv_relaunch`) | swap and rollback tests green, old suites green |
| T4 | `superpowers:test-driven-development` | `bin/lib/companion_ui_controls.py:807` (`register_action`), `bin/lib/companion_quick_ask.py` (`register_actions`) | relay-client test green, `relay/` untouched |
| T5 | `superpowers:verification-before-completion` | existing lines of `test/use-cases/mutants.list` | journey green, mutants red |

Task risks are in section 13 by owner. No wave is dispatched before the decisions in section 10; T3 also waits for E1-E3.

Before the final merge, recommend (run only on the developer's say-so): heimdall `bash test/use-cases/run.sh` (all journeys and mutants; its receipt is what the push gate reads; minutes); hmdapp `npm run typecheck && npm run lint && bash scripts/e2e/account-sync.sh`.

## 12. Coverage

| Subsystem | In scope | Gate | Expected |
|---|---|---|---|
| Cloud model switch | yes | journey 13, T3 | green |
| Cloud <-> local | yes | journey 13 (doubles), E1/E3 (real) | green |
| Live local strategy | yes | `supervise-switch` | green |
| Phone action, state, security | yes | `companion-session-switch` | green |
| App card | yes | app use-case test | green |
| Other CLIs | descoped | none; `backend-unsupported` asserted in T1 | n/a |
| Local update restarts | descoped (existing gap) | none | unchanged |

## 13. Risks

| Risk | Prob. | Impact | Mitigation | Owner |
|---|---|---|---|---|
| Cloud rejects local thinking blocks | med | high | E1 passed 2026-12-29: no transcript copy built | T3 |
| Resume dialog blocks the new child | med | med | E2; ready timeout and rollback | T3 |
| Uncached full-context request on every cloud switch | high | med | size shown in the confirm sheet | T2 |
| Local model handles a long cloud conversation badly or slowly | med | med | size rule, probe, one tap back | T1 |
| TERM kills work the gate cannot see | low | high | same gate as updates, keyboard quiet, claude's SessionEnd checkpoint | T3 |
| Supervisor regression breaks update restarts | med | high | existing suites in T3 acceptance, journey 13 scenario 6 | T3 |
| Silent cloud after a failure or restart | low | high | I1-I3 with tests and mutants | T3, T5 |
| A running background shell keeps claude's status at `shell`, so a switch waits | med | low | `blocked` shown, 900 s expiry | T3 |

## 14. Unverified, settle before the task that needs it

| Claim | Task | Command that settles it |
|---|---|---|
| How `release/runtime-files.txt` is regenerated | T5 | settled: `bin/heimdall-runtime-closure list > release/runtime-files.txt` |
| Self-review only: no independent reviewer agent has read this plan | before dispatch | spawn `hmd:reviewer` on this file |

## OUT OF SCOPE

- Auto pairing, the relay Worker and anything under `relay/**`.
- Everything in section 9.
- Releasing, versioning, app store builds.
- Changing how local models are served or chosen beyond the live strategy.
