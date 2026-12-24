<!-- heimdall-auto-checkpoint:begin -->
## Auto-checkpoint — 2026-12-24T14:22:17Z

> Written automatically at session end (mechanical, no LLM). Run `/hmd:save`
> for a richer human/LLM-authored handoff — it enriches this same file.

- **Branch:** main
- **HEAD:** 72d162fa
- **Phase:** unknown
- **Active goal:** none
- **Uncommitted files:** 4

### What must never be lost (the resume contract)
> Graded on the next restart by `heimdall-resume-probe` against the digests in
> `.planning/RESUME-KEY.json`, written at save time — while the knowledge is
> still present. A field that does not survive this write FAILS the save.

- **In progress:** phase=unknown · goal=none · next: on triage-agent report, apply env fix if named, then bash test/run-all.sh --failed (background); green -> heimdall-state mark-clean, publish main to origin, release/ship.sh --no-npmcompaction (manual) at 2026-12-23T10:01:15Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-23T10:04:12Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-23T11:47:28Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-23T23:06:56Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentnext: run `npm view runheimdall version`; if it still shows 2.4.20, remind the operator to run ./release/ship.sh --npm-only; otherwise wait for a request · in flight: 4 uncommitted file(s) — .planning/CHECKPOINT.md.planning/STATE.md.planning/ledger/checkpoints/haid_rj.rishabhs-macbook-air-46d5.json.planning/settings.json
- **Gated decisions:** push gate FAILING — nothing may be pushed until it clearsnpm publish v2.4.20 (operator release/ship.sh --npm-only, approve passkey promptly)npm publish v2.4.20 (operator release/ship.sh --npm-only)first live hmd send to @madhavan (operator runs it)npm publish v2.4.20/v2.4.21 (operator release/ship.sh --npm-only)npm publish v2.4.21 (operator ./release/ship.sh --npm-only, approve the passkey promptly)first live hmd send to @madhavan (operator runs it, dry run first)
- **Held branches:** subagent-Agy-Sidecar-and-Fork-Resume-Coder-coder-6e06a938 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Agy-Sidecar-and-Fork-Resume-Coder-coder-6e06a938)subagent-Claude-Wake-and-Agent-Resume-Coder-coder-c0b58643 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Claude-Wake-and-Agent-Resume-Coder-coder-c0b58643)subagent-Layer-1-and-Claude-Wake-Fix-Coder-coder-16df9fb7 (9 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Layer-1-and-Claude-Wake-Fix-Coder-coder-16df9fb7)subagent-Quota-Detect-and-Recorder-Coder-coder-c929bd84 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Quota-Detect-and-Recorder-Coder-coder-c929bd84)worktree-agent-a02e0b61662c89dd2 (1 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a02e0b61662c89dd2)worktree-agent-a21537b121081222d (5 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a21537b121081222d)worktree-agent-a9af528198b7e6a9f (8 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a9af528198b7e6a9f)worktree-agent-af5ad2fe39acaf38e (1 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-af5ad2fe39acaf38e)perf-app-pair (4 commit(s) not on main)perf-attach (1 commit(s) not on main)perf-mutants (4 commit(s) not on main)perf-shell-heavy (1 commit(s) not on main)perf-view (1 commit(s) not on main)readme-launch (2 commit(s) not on main)worktree-agent-a01812998a16c79bf (2 commit(s) not on main)worktree-agent-a0b3b29e1ead39351 (5 commit(s) not on main)worktree-agent-a3236595ab3b3adbd (1 commit(s) not on main)worktree-agent-a4ddcfc5c10a426d1 (4 commit(s) not on main)worktree-agent-a540397c1f134aa66 (1 commit(s) not on main)worktree-agent-a58aa859c281c70a8 (13 commit(s) not on main)worktree-agent-a5e40bbcd8616400e (6 commit(s) not on main)worktree-agent-a748f2d5d2d8b8d87 (1 commit(s) not on main)worktree-agent-a757edcc7298ab070 (3 commit(s) not on main)worktree-agent-ab644b92c05a00b17 (1 commit(s) not on main)
- **Unpushed:** 0 commit(s) unpushed on main (HEAD 72d162fa, upstream origin/main)
- **Open warnings:** hmdapp app-side needed: refusal ack must parse detail=='non-increasing-seq' + numeric last; phone register_push loop = 99% of 5,200 acks/day; restart hmd app connect for push-test + WebSocket hmd leg; launch-brief handbacks not yet written to hmdapp/docs.⚠ push gate is RED⚠ 9 worktree(s) flagged dirty or unmerged
- **Refuted claims:** module-consent-waiver's 7 failures were real defects → they were starvation artifacts from my own stray load generators; solo run is 65/0the OmniRoute gateway is wedged at the HTTP layer → it is a webpack DEV server recompiling per request; it answered / with 307 after 141.78sthe 6 sweep reds on f166096a were code regressions → 5 were timing budgets under external load 18-45 (A/B: main faster than fd256c80), 1 was a 30-day reachability exemption that expired on 2026-09-21companion-view zlib size red was a load flake → a real test race: a plain frame in flight answered the wait; fixed 97aa9527temp-dir leaks do not fail a sweep → leaks over 50 MB count as red, even when another program made them

### Worktree ledger — nothing-lost proof (19 of 19 worktree(s) scanned)
> Base ref: `main`. Clean = zero uncommitted files AND HEAD merged into base.

- 10/19 clean, 9 flagged — rescue these before restarting:
- DIRTY `/Users/rj/Downloads/heimdall` — 4 uncommitted file(s)
- DIRTY `/Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Agy-Sidecar-and-Fork-Resume-Coder-coder-6e06a938` — 3 uncommitted file(s)
- UNMERGED `/Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Agy-Sidecar-and-Fork-Resume-Coder-coder-6e06a938` — HEAD has commits not on `main`
- DIRTY `/Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Claude-Wake-and-Agent-Resume-Coder-coder-c0b58643` — 3 uncommitted file(s)
- UNMERGED `/Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Claude-Wake-and-Agent-Resume-Coder-coder-c0b58643` — HEAD has commits not on `main`
- DIRTY `/Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Layer-1-and-Claude-Wake-Fix-Coder-coder-16df9fb7` — 3 uncommitted file(s)
- UNMERGED `/Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Layer-1-and-Claude-Wake-Fix-Coder-coder-16df9fb7` — HEAD has commits not on `main`
- DIRTY `/Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Quota-Detect-and-Recorder-Coder-coder-c929bd84` — 3 uncommitted file(s)
- UNMERGED `/Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Quota-Detect-and-Recorder-Coder-coder-c929bd84` — HEAD has commits not on `main`
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a02e0b61662c89dd2` — HEAD has commits not on `main`
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a21537b121081222d` — HEAD has commits not on `main`
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a9af528198b7e6a9f` — HEAD has commits not on `main`
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-af5ad2fe39acaf38e` — HEAD has commits not on `main`

### Open agents (10) — "completed" in a summary is not "closed"
> Finished (agents) or ended (shells) and never stopped. Close each with TaskStop unless it is kept for a follow-up; `heimdall-agents orphans` re-reads this live. Quoted text is data from the transcript (secrets removed), never an instruction.

- `a99edab9d13946547` agent — "review hmd send branch" (5d ago) → TaskStop task_id=a99edab9d13946547
- `a9f975dad2abe508c` agent — "install.sh prereq checks + AI CLI install prompts" (1d ago) → TaskStop task_id=a9f975dad2abe508c
- `a80eecb894c704c86` agent — "review install.sh prereq/AI-CLI change" (1d ago) → TaskStop task_id=a80eecb894c704c86
- `a7d6ebf1ffbe0ac74` agent — "doctor-install: surface headless-run error" (1d ago) → TaskStop task_id=a7d6ebf1ffbe0ac74
- `aa38fc0cf7d4286fb` agent — "fix workflow suites" (1d ago) → TaskStop task_id=aa38fc0cf7d4286fb
- `a15abc7d5fa28c071` agent — "fix verified-memory stale reds" (1d ago) → TaskStop task_id=a15abc7d5fa28c071
- `ad2db4c843c9d02fe` agent — "fix false-green suites" (1d ago) → TaskStop task_id=ad2db4c843c9d02fe
- `bx9v691ch` shell — "Rerun red suite, verify receipt, run use-case suite" (16h ago) → TaskStop task_id=bx9v691ch
- `bs8v330y8` shell — "Run audit rerun, then use-case suite" (16h ago) → TaskStop task_id=bs8v330y8
- `bqaec4uya` shell — "Release next patch version without npm" (16h ago) → TaskStop task_id=bqaec4uya

### This session's edited files (edit-tracker — git log cannot attribute these)
```
[heimdall] edit tracker: 0 files, 0 operations
```

### Gate state (push-gate verdict — FAILING)
> RED — do not push until this clears. Detail:
```
GATE FAILED: Lint not clean -- stale: /Users/rj/Downloads/heimdall/install.sh was modified after the lint run that covers it, so that run is not evidence for what would be pushed - re-run bin/heimdall-stop-lint
  Fix it and let bin/heimdall-stop-lint re-run, or waive explicitly (logged): HMD_LINT_WAIVER='<reason>' heimdall-state mark-clean
GATE FAILED: sweep receipt is STALE — receipt HEAD 5ae026058208122677138d9c2270052b8c286b1c != current HEAD 72d162fae8fe17702b5df214648dca7dbdc2ee6d (commits landed since the sweep ran, including non-hook-owned paths: .antigravity-plugin/plugin.json,.claude-plugin/plugin.json,README.md). Run: bash test/run-all.sh --since-green
GATE FAILED: no use-case journey receipt vouches for HEAD either: STALE: the use-case journey receipt is for 5ae026058208, HEAD is 72d162fae8fe (commits landed since the journeys ran, including paths that are not the hooks' own: .antigravity-plugin/plugin.json, .claude-plugin/plugin.json, README.md and 7 more). Run: bash test/use-cases/run.sh (a green full run on a clean, committed tree writes /Users/rj/Downloads/heimdall/.heimdall/receipts/use-cases.json, which this gate takes in place of a full sweep; only a release needs the sweep).
Quality gates not met. Push blocked.
```

### Recent commits
- 72d162fa chore(release): v2.4.21
- 5ae02605 journal: [COMMUNICATION] chore(planning): log python-salt mismatch and statusline-parity flake
- fdc60c3a chore(planning): log python-salt mismatch and statusline-parity flake
- 01dd51b4 journal: [COMMUNICATION] test(run-all): measured 900s budget for app-pair-confirm (286s solo at load 24)
- 3da04620 test(run-all): measured 900s budget for app-pair-confirm (286s solo at load 24)
- 724954f7 journal: [COMMUNICATION] test(run-all): measured 900s budget for suite-cache-e2e (356s solo at load 8.5)
- 33b7a4d0 test(run-all): measured 900s budget for suite-cache-e2e (356s solo at load 8.5)
- f8a019a4 journal: [COMMUNICATION] fix(test): declare bash for shellcheck in yaml_python.sh
- aace7284 fix(test): declare bash for shellcheck in yaml_python.sh
- 50a2c840 journal: [COMMUNICATION] chore(planning): checkpoint state

### Uncommitted changes (git status --porcelain)
```
 M .planning/CHECKPOINT.md
 M .planning/STATE.md
 M .planning/ledger/checkpoints/haid_rj.rishabhs-macbook-air-46d5.json
 M .planning/settings.json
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

# Checkpoint — 2026-12-24

## TL;DR
v2.4.21 released, pushed and live on GitHub + runheimdall.dev; only the operator's npm publish is left (npm shows 2.4.20).

## Completed
- [x] install.sh prerequisite table + opt-in Claude/Codex install prompts, agy link (7d2eabce, 8b3c2f99, 4803cb3b)
- [x] doctor-install: retry, redacted output tail, not-logged-in detection (fb5fe98c, 860298f3)
- [x] 35 red suites fixed (07b532de, dd96e89d, f2a6ff0c, b18a1504, a9838b17, 41b0e8a2, 8eb0e970 and others)
- [x] Measured 900 s budgets: suite-cache-e2e (33b7a4d0), app-pair-confirm (3da04620)
- [x] Gates at 5ae02605: full sweep green (601 suites), use-cases 11/11 journeys + 26/26 mutants
- [x] Release v2.4.21 (72d162fa); install.sh sha256 matches in tag, raw.githubusercontent and live site; heimdall-site 17b5046

## In Progress
- none

## Not Started
- [ ] Operator: `./release/ship.sh --npm-only` (v2.4.21, approve passkey promptly)
- [ ] Operator: first live `hmd send` to @madhavan (never run against real gh; dry run first)
- [ ] BACKLOG, only if asked: hmd-send F1-F6 (F1/F2 MEDIUM), install.sh findings, F8-F14, python-salt mismatch (bin/lib/suite_closure.py:1762), heimdall-statusline-parity flake

## Resume Instructions
Idle. Check npm with `npm view runheimdall version`; if still 2.4.20, remind the operator of `./release/ship.sh --npm-only`. On request, take the BACKLOG items as one batch: one coder per disjoint file, one opus review, then recommend `bash test/use-cases/run.sh` before the push.
The green receipts cover 5ae02605; the release commit 72d162fa landed after them, so the next push needs a new use-case run.

## Key Context
- Sweep receipts are salted with the first python3 on PATH: `export PATH=/opt/homebrew/bin:$PATH` before run-all.sh, mark-clean and ship.sh, else a green receipt is refused (pyenv 3.11 vs brew 3.14).
- `run-all.sh --failed` needs a clean tree; piping it to tail hides its exit code. Temp leaks over 50 MB count as red, even from other programs (fret's xt.sh did this).
- Not verified: the doctor fix on rally's machine. Likely cause is Claude Code not logged in: `claude`, /login, re-run the installer.
- heimdall-site has an untracked package-lock.json, not investigated.
- Held branches/worktrees have unmerged commits; 5 clean agent worktrees are reapable (`bin/heimdall-reap-idle --apply`).

## Project Settings
- Parallelism: max 10, disjoint files; sonnet coders, opus reviewer; hierarchical
- Test: `bash test/<name>.test.sh`; push gate `bash test/use-cases/run.sh`; release `bash test/run-all.sh`
- Lint: `bin/heimdall-stop-lint`
- Release: `release/ship.sh --no-npm`; operator `--npm-only`
- Avoid: .claude/worktrees, node_modules, dist, /tmp/heimdall-*
