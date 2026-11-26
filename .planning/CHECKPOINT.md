<!-- heimdall-auto-checkpoint:begin -->
## Auto-checkpoint — 2026-11-26T21:58:41Z

> Written automatically at session end (mechanical, no LLM). Run `/hmd:save`
> for a richer human/LLM-authored handoff — it enriches this same file.

- **Branch:** main
- **HEAD:** 879a657e
- **Phase:** unknown
- **Active goal:** none
- **Uncommitted files:** 0

### What must never be lost (the resume contract)
> Graded on the next restart by `heimdall-resume-probe` against the digests in
> `.planning/RESUME-KEY.json`, written at save time — while the knowledge is
> still present. A field that does not survive this write FAILS the save.

- **In progress:** phase=unknown · goal=none · compaction (auto) at 2026-11-23T05:15:23Z session 0e12831c-b9f2-4238-ad95-43a28e7409d2 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-11-23T07:47:44Z session 0e12831c-b9f2-4238-ad95-43a28e7409d2 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-11-25T00:21:38Z session 0e12831c-b9f2-4238-ad95-43a28e7409d2 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-11-26T06:37:56Z session 0e12831c-b9f2-4238-ad95-43a28e7409d2 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentnext: ask operator for npm publish (npm login && release/ship.sh --npm-only) and the live /hmd:save auto-compact result; then backlog MEDIUM compact-now expiry check on UserPromptSubmit/Stop via one hmd:coder, its own compact-window suite oncecompaction (manual) at 2026-11-26T15:19:37Z session 0e12831c-b9f2-4238-ad95-43a28e7409d2 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail went · in flight: 0 uncommitted files
- **Gated decisions:** push gate FAILING — nothing may be pushed until it clearsOperator-only (item 15): push local commits to origin; runhmd.dev DNS; GitHub App registration; npm publish runhmd only after hmd attack is released; hmd receipt keygen + commit release/runhmd-receipt.pub; relay deploy (canary URL assumes hmd-relay-canary.therishabh16.workers.dev, else set RELAY_URL).npm publish of 2.4.16 (operator holds credentials)live confirmation that /hmd:save compacts by itself
- **Held branches:** worktree-agent-a02e0b61662c89dd2 (1 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a02e0b61662c89dd2)worktree-agent-a21537b121081222d (5 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a21537b121081222d)worktree-agent-a9af528198b7e6a9f (8 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a9af528198b7e6a9f)worktree-agent-af5ad2fe39acaf38e (1 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-af5ad2fe39acaf38e)perf-app-pair (4 commit(s) not on main)perf-attach (1 commit(s) not on main)perf-mutants (4 commit(s) not on main)perf-shell-heavy (1 commit(s) not on main)perf-view (1 commit(s) not on main)readme-launch (2 commit(s) not on main)worktree-agent-a01812998a16c79bf (2 commit(s) not on main)worktree-agent-a0b3b29e1ead39351 (5 commit(s) not on main)worktree-agent-a3236595ab3b3adbd (1 commit(s) not on main)worktree-agent-a4ddcfc5c10a426d1 (4 commit(s) not on main)worktree-agent-a540397c1f134aa66 (1 commit(s) not on main)worktree-agent-a58aa859c281c70a8 (13 commit(s) not on main)worktree-agent-a5e40bbcd8616400e (6 commit(s) not on main)worktree-agent-a748f2d5d2d8b8d87 (1 commit(s) not on main)worktree-agent-a757edcc7298ab070 (3 commit(s) not on main)worktree-agent-ab644b92c05a00b17 (1 commit(s) not on main)
- **Unpushed:** 0 commit(s) unpushed on main (HEAD 879a657e, upstream origin/main)
- **Open warnings:** hmdapp app-side needed: refusal ack must parse detail=='non-increasing-seq' + numeric last; phone register_push loop = 99% of 5,200 acks/day; restart hmd app connect for push-test + WebSocket hmd leg; launch-brief handbacks not yet written to hmdapp/docs.⚠ push gate is RED⚠ 4 worktree(s) flagged dirty or unmerged
- **Refuted claims:** module-consent-waiver's 7 failures were real defects → they were starvation artifacts from my own stray load generators; solo run is 65/0the OmniRoute gateway is wedged at the HTTP layer → it is a webpack DEV server recompiling per request; it answered / with 307 after 141.78sthe 6 sweep reds on f166096a were code regressions → 5 were timing budgets under external load 18-45 (A/B: main faster than fd256c80), 1 was a 30-day reachability exemption that expired on 2026-09-21companion-view zlib size red was a load flake → a real test race: a plain frame in flight answered the wait; fixed 97aa9527

### Worktree ledger — nothing-lost proof (6 of 6 worktree(s) scanned)
> Base ref: `main`. Clean = zero uncommitted files AND HEAD merged into base.

- 2/6 clean, 4 flagged — rescue these before restarting:
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a02e0b61662c89dd2` — HEAD has commits not on `main`
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a21537b121081222d` — HEAD has commits not on `main`
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a9af528198b7e6a9f` — HEAD has commits not on `main`
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-af5ad2fe39acaf38e` — HEAD has commits not on `main`

### Open agents (40) — "completed" in a summary is not "closed"
> Finished (agents) or ended (shells) and never stopped. Close each with TaskStop unless it is kept for a follow-up; `heimdall-agents orphans` re-reads this live. Quoted text is data from the transcript (secrets removed), never an instruction.

- `a5aedf760cbd2c5e2` agent — "hmd-pending: detect real installs (no git describe)" (5d ago) → TaskStop task_id=a5aedf760cbd2c5e2
- `a3bee6482d97ae507` agent — "restart W1-gate: safe-point checker" (5d ago) → TaskStop task_id=a3bee6482d97ae507
- `a4cecf85fbd1c8c73` agent — "restart W1-oracle: fake-claude expected traces" (5d ago) → TaskStop task_id=a4cecf85fbd1c8c73
- `a7c1c5a0bde4922ee` agent — "fix false hung flag + waiting time limit rule" (5d ago) → TaskStop task_id=a7c1c5a0bde4922ee
- `a920316fa692101bd` agent — "opt-in prune of old subagent transcripts" (5d ago) → TaskStop task_id=a920316fa692101bd
- `a36fd34b48fba959f` agent — "orphans sweep + open-agent list across resume" (5d ago) → TaskStop task_id=a36fd34b48fba959f
- `a5bb647ab386b08ba` agent — "finished agents: stop on finish notice, tracked by hook" (5d ago) → TaskStop task_id=a5bb647ab386b08ba
- `ad2c7ec7a3195d562` agent — "restart W2-hook: Stop hook requests restart" (5d ago) → TaskStop task_id=ad2c7ec7a3195d562
- `a26bf60badbf2b538` agent — "docs: idle_notification → finished-notice rule" (5d ago) → TaskStop task_id=a26bf60badbf2b538
- `a554a5ba5d2fd52a9` agent — "architect: split skills + statusline into own repos" (5d ago) → TaskStop task_id=a554a5ba5d2fd52a9
- `a4dfbeec0dd955b71` agent — "split T0.2: invariants ledger + coverage" (5d ago) → TaskStop task_id=a4dfbeec0dd955b71
- `aaabbaad09994d976` agent — "restart W2-supervisor lib" (5d ago) → TaskStop task_id=aaabbaad09994d976
- `af02f8e8f22ba971c` agent — "security: open-agents scanner trust + checkpoint redaction" (5d ago) → TaskStop task_id=af02f8e8f22ba971c
- `aa11bb8f43051d571` agent — "split T0.1: independent baseline" (5d ago) → TaskStop task_id=aa11bb8f43051d571
- `a123a2e4e31d95fff` agent — "split T0.3: host contracts" (5d ago) → TaskStop task_id=a123a2e4e31d95fff
- `a91aa53d46a0ded2f` agent — "auto-compress old subagent conversations" (5d ago) → TaskStop task_id=a91aa53d46a0ded2f
- `acb683bee6c118a52` agent — "restart W3-launcher wiring" (4d ago) → TaskStop task_id=acb683bee6c118a52
- `a66d145479ee4277e` agent — "split T1.1: heimdall-vendor tool" (4d ago) → TaskStop task_id=a66d145479ee4277e
- `ae3383433d14c6a6d` agent — "split T1.2: heimdall-split-extract tool" (4d ago) → TaskStop task_id=ae3383433d14c6a6d
- `a5d8a7944bde48f39` agent — "launcher: supervisor lib missing → bare claude" (4d ago) → TaskStop task_id=a5d8a7944bde48f39
- `accf6eba3ca25553b` agent — "split baseline: add missing statusline suite" (4d ago) → TaskStop task_id=accf6eba3ca25553b
- `a81319a2937f5b7db` agent — "split T2.1: build local hmd-skills repo" (4d ago) → TaskStop task_id=a81319a2937f5b7db
- `a8a37b72392c4195f` agent — "restart W4-e2e: real-launcher e2e + doc" (4d ago) → TaskStop task_id=a8a37b72392c4195f
- `aa2945e72903438e9` agent — "split T2.2: build local hmd-statusline repo" (4d ago) → TaskStop task_id=aa2945e72903438e9
- `ac4744cbc1378ca01` agent — "split T4.2: split-repos doc + changelog" (4d ago) → TaskStop task_id=ac4744cbc1378ca01
- `afa725dc281c5dde2` agent — "split T3.1: vendor lock + parity" (4d ago) → TaskStop task_id=afa725dc281c5dde2
- `abee1a5b998ad7d81` agent — "restart: quiet relaunch, no banner reprint" (4d ago) → TaskStop task_id=abee1a5b998ad7d81
- `a4fa7fad59b8a4ea1` agent — "split T3.2: remove moved statusline suites" (4d ago) → TaskStop task_id=a4fa7fad59b8a4ea1
- `a2a6749d433f95f07` agent — "split T4.1: falsifiability mutants" (4d ago) → TaskStop task_id=a2a6749d433f95f07
- `a04b6af8db4096253` agent — "hmd-statusline: run carried suites in its gate" (4d ago) → TaskStop task_id=a04b6af8db4096253
- `a92f2809909de2cb8` agent — "trace skills on reinstall/first launch" (4d ago) → TaskStop task_id=a92f2809909de2cb8
- `a3ba52d2314742793` agent — "audit hmd checks: use-case vs generic" (4d ago) → TaskStop task_id=a3ba52d2314742793
- `ad0f767bcad14b04c` agent — "agent briefs: use-case wording" (4d ago) → TaskStop task_id=ad0f767bcad14b04c
- `a69f5cb16e3aae39b` agent — "sweep advice only at final merge" (4d ago) → TaskStop task_id=a69f5cb16e3aae39b
- `a5939057acbe74702` agent — "stack packs → use-case acceptance" (4d ago) → TaskStop task_id=a5939057acbe74702
- `a5a568fdc5a485e54` agent — "demo scaffold use-case tests" (4d ago) → TaskStop task_id=a5a568fdc5a485e54
- `ac5256a0f8c84c4c9` agent — "hmd use-case suite, batch 1" (4d ago) → TaskStop task_id=ac5256a0f8c84c4c9
- `a23198ca86d91a8ae` agent — "upstream pack edits to hmd-skills v1.0.1" (4d ago) → TaskStop task_id=a23198ca86d91a8ae
- `a91ed6b14dc025076` agent — "use-case journey 07 push gate" (4d ago) → TaskStop task_id=a91ed6b14dc025076
- `ae9fe79febe88ab41` agent — "use-case journey 11 team join" (4d ago) → TaskStop task_id=ae9fe79febe88ab41
- (+245 more: heimdall-agents orphans)

### This session's edited files (edit-tracker — git log cannot attribute these)
```
[heimdall] edit tracker: 26 files, 86 operations
  /private/tmp/claude-501/-Users-rj-Downloads-heimdall/0e12831c-b9f2-4238-ad95-43a28e7409d2/scratchpad/phase-timing.sh (1x) [ok]
  /private/tmp/claude-501/-Users-rj-Downloads-heimdall/0e12831c-b9f2-4238-ad95-43a28e7409d2/scratchpad/run-hook.sh (1x) [ok]
  /private/tmp/claude-501/-Users-rj-Downloads-heimdall/0e12831c-b9f2-4238-ad95-43a28e7409d2/scratchpad/shims/tool-shim (1x) [ok]
  /private/tmp/claude-501/-Users-rj-Downloads-heimdall/0e12831c-b9f2-4238-ad95-43a28e7409d2/scratchpad/shim-run.sh (1x) [ok]
  /private/tmp/claude-501/-Users-rj-Downloads-heimdall/0e12831c-b9f2-4238-ad95-43a28e7409d2/scratchpad/summarize-shim.py (1x) [ok]
  /private/tmp/claude-501/-Users-rj-Downloads-heimdall/0e12831c-b9f2-4238-ad95-43a28e7409d2/scratchpad/explore.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-aeab5a00daa5a4c36/test/compact-window.test.sh (3x) [MISSING]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-afc69f669dad2b922/test/hmd-continue.test.sh (8x) [MISSING]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-aeab5a00daa5a4c36/bin/heimdall-compact-window (10x) [MISSING]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-aeab5a00daa5a4c36/hooks/hooks.json (2x) [MISSING]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-afc69f669dad2b922/.planning/BACKLOG.md (1x) [MISSING]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-aeab5a00daa5a4c36/hooks/hooks.metadata.json (2x) [MISSING]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-afc69f669dad2b922/bin/lib/hmd_continue.py (5x) [MISSING]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-aeab5a00daa5a4c36/guardrails.manifest.json (1x) [MISSING]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-afc69f669dad2b922/commands/save.md (6x) [MISSING]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-aeab5a00daa5a4c36/docs/INVENTORY.md (4x) [MISSING]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-aeab5a00daa5a4c36/docs/analysis/2026-11-26-save-auto-compact.md (2x) [MISSING]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-ab317d45dae28efe4/test/heimdall-precompact-checkpoint.test.sh (4x) [MISSING]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-aeab5a00daa5a4c36/.claude/agent-memory/hmd-coder/project_adding_a_hook_checklist.md (1x) [MISSING]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-aeab5a00daa5a4c36/.claude/agent-memory/hmd-coder/MEMORY.md (1x) [MISSING]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-ab317d45dae28efe4/bin/heimdall-checkpoint (24x) [MISSING]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-ab317d45dae28efe4/bin/lib/resume-contract.sh (1x) [MISSING]
  /private/tmp/claude-501/-Users-rj-Downloads-heimdall/0e12831c-b9f2-4238-ad95-43a28e7409d2/scratchpad/ab-hook.sh (1x) [ok]
  /private/tmp/claude-501/-Users-rj-Downloads-heimdall/0e12831c-b9f2-4238-ad95-43a28e7409d2/scratchpad/front-half.sh (2x) [ok]
  /private/tmp/claude-501/-Users-rj-Downloads-heimdall/0e12831c-b9f2-4238-ad95-43a28e7409d2/scratchpad/measure-all.sh (1x) [ok]
  /private/tmp/claude-501/-Users-rj-Downloads-heimdall/0e12831c-b9f2-4238-ad95-43a28e7409d2/scratchpad/block-diff.sh (1x) [ok]
```

### Gate state (push-gate verdict — FAILING)
> RED — do not push until this clears. Detail:
```
LINT WAIVED: 2.4.8: 21 shellcheck warnings (15 SC2034 unused vars, SC2163 intentional export of kv string, SC2010, SC2120, SC2154, SC1090), 0 errors, 19 in test files; fixes ride the next batch (waived 2026-11-26T21:54:05Z) -- the lint evidence is NOT passing (findings: 24 lint finding(s) in the last run)
GATE FAILED: sweep receipt is STALE — receipt HEAD 6a21dbda8fdd646d996d2f411f8cf91fa7883709 != current HEAD 879a657ef540d65d06b67acbf8af29d5ed7d10ca (commits landed since the sweep ran, including non-hook-owned paths: .claude-plugin/plugin.json,README.md,VERSION). Run: bash test/run-all.sh --since-green
GATE FAILED: no use-case journey receipt vouches for HEAD either: STALE: the use-case journey receipt is for 136759dae911, HEAD is 879a657ef540 (commits landed since the journeys ran, including paths that are not the hooks' own: .claude-plugin/plugin.json, .planning/BACKLOG.md, .planning/CHECKPOINT.md and 227 more). Run: bash test/use-cases/run.sh (a green full run on a clean, committed tree writes /Users/rj/Downloads/heimdall/.heimdall/receipts/use-cases.json, which this gate takes in place of a full sweep; only a release needs the sweep).
Quality gates not met. Push blocked.
```

### Recent commits
- 879a657e chore(release): v2.4.17
- 6a21dbda journal: [COMMUNICATION] fix(runhmd): list portable-brief so runhmd passes it through
- 7e20d117 fix(runhmd): list portable-brief so runhmd passes it through
- fba3728f journal: [COMMUNICATION] fix(dispatch): hmd portable-brief arm makes heimdall-portable-brief reachable; drop its expired exemption
- b1713380 fix(dispatch): hmd portable-brief arm makes heimdall-portable-brief reachable; drop its expired exemption
- 90fe8e84 journal: [COMMUNICATION] chore(planning): backlog the 2.4.17 review MEDIUM/LOW findings
- 2d04aced chore(planning): backlog the 2.4.17 review MEDIUM/LOW findings
- fd9f7ee2 journal: [COMMUNICATION] chore(evals): re-record lean-context-parity after the save.md step 7 merge
- fa5f596c chore(evals): re-record lean-context-parity after the save.md step 7 merge
- ee0c9bb0 journal: [COMMUNICATION] Merge branch 'worktree-agent-ab317d45dae28efe4'

### Resume
Runnable, in order:
```bash
cat "/Users/rj/Downloads/heimdall/.planning/CHECKPOINT.md"    # this file, full context
heimdall-state check-quality-gates  # gate must be green before any push
git -C "/Users/rj/Downloads/heimdall" status --porcelain      # confirm nothing changed since this write
```
Then `heimdall` to resume. If a goal is set above, restore it with `/goal <condition>`.
<!-- heimdall-auto-checkpoint:end -->
## Completed (this session)
- [x] 2.4.14 — /hmd:save absorbs /hmd:continue (alias); compact-window --bash-cap; ship.sh commits+pushes site pins
- [x] 2.4.15 — ship.sh fetch + foreign-commit refusal; relay-client shutdown join (c7eaea83) + ghost record fix (522e3019); journal prefix strip; read-dedup outline
- [x] 2.4.16 — ccb9d1b1, GitHub release 07:42Z, site e3ed900: /hmd:save arms auto-compact (CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=1 in project .claude/settings.local.json; released by PreCompact/SessionStart/300 s timer/off). Sweep reds fixed: eb4ca8de (reason cap 200→800, G9 18 hooks), 97aa9527 (companion-view zlib wait race)
- [x] Checkpoint 31dd7a81

## In Progress
- none. Tree clean, no agents running.

## Not Started (in order)
1. Operator: `npm login && release/ship.sh --npm-only` for 2.4.16.
2. Operator: run /hmd:save in a fresh session (2.4.16 plugin) → confirm it compacts by itself and handoff re-injects. This session ran the pre-2.4.16 save.md text.
3. Backlog MEDIUM: compact-now expiry check on UserPromptSubmit/Stop hooks (review of 2.4.16); MEDIUM: say in save.md step 7 when another session's SessionStart released the arming.
4. Backlog 2.4.15 LOWs (.planning/BACKLOG.md), 3.x M1 skill registry, 2.5.0 relay capabilities.

## Resume Instructions
Ask operator for the /hmd:save live result; if it did not compact, read the printed reason and fix in bin/heimdall-compact-window. Else take Not Started #3 as one hmd:coder (own suite once: bash test/heimdall-compact-window.test.sh). No full run yet for new work; recommend it before the merge. Disk at floor: free space before any sweep, or run with inline HMD_MIN_FREE_PCT=8.

## Key Context
- Release convergence (enforced): one review/release, only BLOCKER/HIGH block, MEDIUM/LOW→backlog, one sweep last, `--failed` after red. Never chain an agent per finding.
- Security-bot findings on own commits: triage same way.
- Agents routinely hit 50-turn limit: resume via SendMessage, never respawn; cap scope ~1 finding/agent.
- npm: operator runs `npm login && release/ship.sh --npm-only`; agent never publishes npm. ship.sh --no-npm is agent-run with operator go.
- Judge fence: reviewer via `HMD_JUDGMENT=1 bin/lib/hmd-route-claude -p --model opus --allowedTools ... < prompt`.
- Tests must never write real ~/.heimdall (run-all guards it: REAL HOME WRITTEN → red).
- Never kill hmd relay/ui by name; never touch Keychain/login store; never edit hmdapp code.
- Literal push-command text in any Bash command trips the push gate; reword heredocs.
- Do not clear fret, ~/.gradle, ~/Library/Caches; claude versions in use (ps) stay.

## Project Settings
- Parallelism: max 10, disjoint files per agent; sonnet coders, opus judges.
- Test: `bash test/run-all.sh --jobs 3 --timeout 400` (cached; `--cold` for x.y.0); one suite: `bash test/<name>.test.sh`.
- Release: `release/ship.sh --no-npm` then operator `--npm-only`; site checks `bin/heimdall-repo-checks run --repo ../heimdall-site`.
- Avoid: .claude/worktrees, /tmp/heimdall-*, routine scratchpad, ~/.gradle, ~/Library/Caches.
