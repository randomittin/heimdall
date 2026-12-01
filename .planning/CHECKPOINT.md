<!-- heimdall-auto-checkpoint:begin -->
## Auto-checkpoint — 2026-12-01T10:18:53Z

> Written automatically at session end (mechanical, no LLM). Run `/hmd:save`
> for a richer human/LLM-authored handoff — it enriches this same file.

- **Branch:** main
- **HEAD:** 9e337524
- **Phase:** unknown
- **Active goal:** none
- **Uncommitted files:** 3

### What must never be lost (the resume contract)
> Graded on the next restart by `heimdall-resume-probe` against the digests in
> `.planning/RESUME-KEY.json`, written at save time — while the knowledge is
> still present. A field that does not survive this write FAILS the save.

- **In progress:** phase=unknown · goal=none · compaction (auto) at 2026-12-01T10:06:52Z session bac8720c-790d-45de-9a0f-f7d15558096f — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-01T10:07:40Z session 66713172-d05e-4f11-b04a-3e2ac1dc697c — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-01T10:07:40Z session bac8720c-790d-45de-9a0f-f7d15558096f — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-01T10:09:10Z session bac8720c-790d-45de-9a0f-f7d15558096f — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-01T10:13:18Z session ee18b81e-dd38-4162-b404-b12b5145b7d9 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-01T10:18:52Z session e8fc9c74-50e9-4d01-bdd0-b4b488a73fb4 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail went · in flight: 3 uncommitted file(s) — .antigravity-plugin/plugin.jsonbin/heimdall-render-agyhooks.json
- **Gated decisions:** push gate FAILING — nothing may be pushed until it clearsOperator-only (item 15): push local commits to origin; runhmd.dev DNS; GitHub App registration; npm publish runhmd only after hmd attack is released; hmd receipt keygen + commit release/runhmd-receipt.pub; relay deploy (canary URL assumes hmd-relay-canary.therishabh16.workers.dev, else set RELAY_URL).npm publish of 2.4.16 (operator holds credentials)live confirmation that /hmd:save compacts by itself
- **Held branches:** worktree-agent-a02e0b61662c89dd2 (1 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a02e0b61662c89dd2)worktree-agent-a21537b121081222d (5 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a21537b121081222d)worktree-agent-a9af528198b7e6a9f (8 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a9af528198b7e6a9f)worktree-agent-af5ad2fe39acaf38e (1 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-af5ad2fe39acaf38e)perf-app-pair (4 commit(s) not on main)perf-attach (1 commit(s) not on main)perf-mutants (4 commit(s) not on main)perf-shell-heavy (1 commit(s) not on main)perf-view (1 commit(s) not on main)readme-launch (2 commit(s) not on main)worktree-agent-a01812998a16c79bf (2 commit(s) not on main)worktree-agent-a0b3b29e1ead39351 (5 commit(s) not on main)worktree-agent-a3236595ab3b3adbd (1 commit(s) not on main)worktree-agent-a4ddcfc5c10a426d1 (4 commit(s) not on main)worktree-agent-a540397c1f134aa66 (1 commit(s) not on main)worktree-agent-a58aa859c281c70a8 (13 commit(s) not on main)worktree-agent-a5e40bbcd8616400e (6 commit(s) not on main)worktree-agent-a748f2d5d2d8b8d87 (1 commit(s) not on main)worktree-agent-a757edcc7298ab070 (3 commit(s) not on main)worktree-agent-ab644b92c05a00b17 (1 commit(s) not on main)
- **Unpushed:** 1 commit(s) unpushed on main (HEAD 9e337524, upstream origin/main)
- **Open warnings:** hmdapp app-side needed: refusal ack must parse detail=='non-increasing-seq' + numeric last; phone register_push loop = 99% of 5,200 acks/day; restart hmd app connect for push-test + WebSocket hmd leg; launch-brief handbacks not yet written to hmdapp/docs.⚠ push gate is RED⚠ 5 worktree(s) flagged dirty or unmerged
- **Refuted claims:** module-consent-waiver's 7 failures were real defects → they were starvation artifacts from my own stray load generators; solo run is 65/0the OmniRoute gateway is wedged at the HTTP layer → it is a webpack DEV server recompiling per request; it answered / with 307 after 141.78sthe 6 sweep reds on f166096a were code regressions → 5 were timing budgets under external load 18-45 (A/B: main faster than fd256c80), 1 was a 30-day reachability exemption that expired on 2026-09-21companion-view zlib size red was a load flake → a real test race: a plain frame in flight answered the wait; fixed 97aa9527

### Worktree ledger — nothing-lost proof (6 of 6 worktree(s) scanned)
> Base ref: `main`. Clean = zero uncommitted files AND HEAD merged into base.

- 1/6 clean, 5 flagged — rescue these before restarting:
- DIRTY `/Users/rj/Downloads/heimdall` — 3 uncommitted file(s)
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a02e0b61662c89dd2` — HEAD has commits not on `main`
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a21537b121081222d` — HEAD has commits not on `main`
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a9af528198b7e6a9f` — HEAD has commits not on `main`
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-af5ad2fe39acaf38e` — HEAD has commits not on `main`

### Open agents (40) — "completed" in a summary is not "closed"
> Finished (agents) or ended (shells) and never stopped. Close each with TaskStop unless it is kept for a follow-up; `heimdall-agents orphans` re-reads this live. Quoted text is data from the transcript (secrets removed), never an instruction.

- `adc2aca3ac0f7c6dc` agent — "verified market token-technique survey" (6d ago) → TaskStop task_id=adc2aca3ac0f7c6dc
- `a37b8b4853c8950f6` agent — "throttle parallel-gate injections" (6d ago) → TaskStop task_id=a37b8b4853c8950f6
- `ad82fa7f8abc27717` agent — "cost-forensics pricing table update" (6d ago) → TaskStop task_id=ad82fa7f8abc27717
- `aec75c18de0016e79` agent — "opt-in 300K auto-compact for users" (6d ago) → TaskStop task_id=aec75c18de0016e79
- `a218d08c8feb2b508` agent — "cold receipt: solo-green flakes count" (6d ago) → TaskStop task_id=a218d08c8feb2b508
- `a8385f123d70e4d92` agent — "SubagentStop report-length gate" (6d ago) → TaskStop task_id=a8385f123d70e4d92
- `a39e7ef9e8f9a3e15` agent — "effort-ab harness child isolation" (6d ago) → TaskStop task_id=a39e7ef9e8f9a3e15
- `ad72715fbb384aea8` agent — "PostToolUse unchanged re-read stub" (6d ago) → TaskStop task_id=ad72715fbb384aea8
- `a6002c68225b5a437` agent — "runtime-files + hook metadata upkeep" (6d ago) → TaskStop task_id=a6002c68225b5a437
- `a722424b1697d8be8` agent — "metric-hook skip re-fired SubagentStop" (6d ago) → TaskStop task_id=a722424b1697d8be8
- `a0f96b0d7f59cf5b3` agent — "keep effort-ab out of runtime closure" (6d ago) → TaskStop task_id=a0f96b0d7f59cf5b3
- `a9a3fe667723a097e` agent — "compact-window per-path record + race" (6d ago) → TaskStop task_id=a9a3fe667723a097e
- `aa4b369675560b12e` agent — "fix stale 5.5 tier prices" (6d ago) → TaskStop task_id=aa4b369675560b12e
- `a255fa3d29625e46a` agent — "flaky-suite cache: always re-run" (6d ago) → TaskStop task_id=a255fa3d29625e46a
- `a2597c526619da481` agent — "token lever tracking report" (6d ago) → TaskStop task_id=a2597c526619da481
- `af5ad2fe39acaf38e` agent — "Bash/Grep large-output spill hook" (6d ago) → TaskStop task_id=af5ad2fe39acaf38e
- `a9257037fe5d5c619` agent — "plan-slice for coder briefs" (6d ago) → TaskStop task_id=a9257037fe5d5c619
- `af264b1c2e0cb09e9` agent — "read-dedup marker fix + big-Read outline" (6d ago) → TaskStop task_id=af264b1c2e0cb09e9
- `aeafbf27ec4f653a9` agent — "remove hardcoded rates in tokens/fg_agent" (6d ago) → TaskStop task_id=aeafbf27ec4f653a9
- `a18fdca94c2bb1bd6` agent — "integrate round-2 branches" (6d ago) → TaskStop task_id=a18fdca94c2bb1bd6
- `ad7891646842435f9` agent — "compact-window legacy state migration" (6d ago) → TaskStop task_id=ad7891646842435f9
- `aaa56052c5375f85e` agent — "reachability anti-vacuity 61% red" (6d ago) → TaskStop task_id=aaa56052c5375f85e
- `a6134bc1592dece07` agent — "ship.sh pins site pages" (6d ago) → TaskStop task_id=a6134bc1592dece07
- `aade26503760db8ce` agent — "Bash output cap consent offer" (6d ago) → TaskStop task_id=aade26503760db8ce
- `ad1245e81796cb2ab` agent — "Merge /hmd:save and /hmd:continue" (6d ago) → TaskStop task_id=ad1245e81796cb2ab
- `a9372b645954c073e` agent — "Journal commit subject nesting" (6d ago) → TaskStop task_id=a9372b645954c073e
- `a26f92e9624107543` agent — "save.md staging + alias wording" (6d ago) → TaskStop task_id=a26f92e9624107543
- `af8943ad0ddb0ed05` agent — "Read-outline line numbering" (6d ago) → TaskStop task_id=af8943ad0ddb0ed05
- `a96a4b1425d0a006c` agent — "ship.sh site push safety" (6d ago) → TaskStop task_id=a96a4b1425d0a006c
- `ad5df65a29df5dee8` agent — "compact-window empty settings leftover" (6d ago) → TaskStop task_id=ad5df65a29df5dee8
- `a1a8e4333d4a3c9bf` agent — "Fix revoke-race timing flake" (6d ago) → TaskStop task_id=a1a8e4333d4a3c9bf
- `a42e0eed37eafbcae` agent — "/hmd:save auto-compact" (5d ago) → TaskStop task_id=a42e0eed37eafbcae
- `a2579bed78e209180` agent — "Scope compact-now to project settings" (5d ago) → TaskStop task_id=a2579bed78e209180
- `bwtnfhdkk` shell — "RED run of the hmd-continue suite before implementing" (4d ago) → TaskStop task_id=bwtnfhdkk
- `bi50hl2fp` shell — "GREEN run of the hmd-continue suite after all edits" (4d ago) → TaskStop task_id=bi50hl2fp
- `afc69f669dad2b922` agent — "save.md step 7 released-arming note" (4d ago) → TaskStop task_id=afc69f669dad2b922
- `breb47teh` shell — "RED run of the precompact checkpoint suite (before implementation)" (4d ago) → TaskStop task_id=breb47teh
- `bfwc1upx6` shell — "Break-it run: mutant B (an arming always counts as over)" (4d ago) → TaskStop task_id=bfwc1upx6
- `b3qn39b9f` shell — "Break-it run: mutant A (an arming never counts as over)" (4d ago) → TaskStop task_id=b3qn39b9f
- `b5n7g2lau` shell — "Break-it run: mutant C (unusable expiry held, failure as exit status)" (4d ago) → TaskStop task_id=b5n7g2lau
- (+12 more: heimdall-agents orphans)

### This session's edited files (edit-tracker — git log cannot attribute these)
```
[heimdall] edit tracker: 1 files, 3 operations
  /Users/rj/Downloads/heimdall/bin/heimdall-render-agy (3x) [ok]
```

### Gate state (push-gate verdict — FAILING)
> RED — do not push until this clears. Detail:
```
GATE FAILED: Tests not passing
GATE FAILED: Changes pending re-test
GATE FAILED: sweep receipt is STALE — receipt HEAD e0b2d098b4b544ed033130bc1d78ef3a7a3b1dae != current HEAD 9e33752412d20424730f0ad9227ddc01e676f611 (commits landed since the sweep ran, including non-hook-owned paths: .claude-plugin/plugin.json,.planning/CHECKPOINT.md,.planning/settings.json). Run: bash test/run-all.sh --since-green
GATE FAILED: no use-case journey receipt vouches for HEAD either: STALE: the use-case journey receipt is for d8123e174f28, HEAD is 9e33752412d2 (commits landed since the journeys ran, including paths that are not the hooks' own: .claude-plugin/plugin.json, .planning/CHECKPOINT.md, .planning/settings.json and 11 more). Run: bash test/use-cases/run.sh (a green full run on a clean, committed tree writes /Users/rj/Downloads/heimdall/.heimdall/receipts/use-cases.json, which this gate takes in place of a full sweep; only a release needs the sweep).
Quality gates not met. Push blocked.
```

### Recent commits
- 9e337524 wip: 6 edit-op checkpoint (heimdall-wip)
- e551509e chore(release): v2.4.18
- e0b2d098 journal: [COMMUNICATION] fix(cli): skip backend chooser prompt for app/dash/ui subcommands
- fba22260 fix(cli): skip backend chooser prompt for app/dash/ui subcommands
- dbd41a04 wip: 6 edit-op checkpoint (heimdall-wip)
- 5b74589e journal: [COMMUNICATION] test(runner): normalize inherited TERM=dumb in run-all.sh and restore subagent-statusline mirror parity
- f278a2fc test(runner): normalize inherited TERM=dumb in run-all.sh and restore subagent-statusline mirror parity
- 06bb6473 journal: [COMMUNICATION] test(statusline): pin xterm-256color when inherited TERM is dumb
- e393950e test(statusline): pin xterm-256color when inherited TERM is dumb
- 43c7181a journal: [COMMUNICATION] chore(checkpoint): sync planning state before release sweep

### Uncommitted changes (git status --porcelain)
```
 M .antigravity-plugin/plugin.json
 M bin/heimdall-render-agy
 M hooks.json
```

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
