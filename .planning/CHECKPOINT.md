<!-- heimdall-auto-checkpoint:begin -->
## Auto-checkpoint — 2026-12-19T08:58:53Z

> Written automatically at session end (mechanical, no LLM). Run `/hmd:save`
> for a richer human/LLM-authored handoff — it enriches this same file.

- **Branch:** main
- **HEAD:** 58445ee3
- **Phase:** unknown
- **Active goal:** none
- **Uncommitted files:** 3

### What must never be lost (the resume contract)
> Graded on the next restart by `heimdall-resume-probe` against the digests in
> `.planning/RESUME-KEY.json`, written at save time — while the knowledge is
> still present. A field that does not survive this write FAILS the save.

- **In progress:** phase=unknown · goal=none · compaction (auto) at 2026-12-07T13:40:38Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentnext: get operator A/B/C on disk floor, then bash test/use-cases/run.sh in background; on green publish main to origincompaction (auto) at 2026-12-17T12:13:56Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (manual) at 2026-12-17T12:14:35Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-19T08:36:40Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-19T08:58:53Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail went · in flight: 3 uncommitted file(s) — .planning/CHECKPOINT.md.planning/ledger/checkpoints/haid_rj.rishabhs-macbook-air-46d5.json.planning/settings.json
- **Gated decisions:** Uploading main branch updates (e9caa0f8 + checkpoint) and running fresh incremental full sweep await operator approvalnpm publish v2.4.19 (operator ./release/ship.sh --npm-only); full sweep before v2.4.20 (developer's call)npm publish v2.4.20 (operator ./release/ship.sh --npm-only)npm publish v2.4.20 (operator ./release/ship.sh --npm-only)disk floor 9.9% blocks use-case gate: operator picks A mac-deep-clean / B HMD_MIN_FREE_PCT=8 / C leave unpublishednpm publish v2.4.20 (operator release/ship.sh --npm-only, approve passkey promptly)
- **Held branches:** subagent-Agy-Sidecar-and-Fork-Resume-Coder-coder-6e06a938 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Agy-Sidecar-and-Fork-Resume-Coder-coder-6e06a938)subagent-Claude-Wake-and-Agent-Resume-Coder-coder-c0b58643 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Claude-Wake-and-Agent-Resume-Coder-coder-c0b58643)subagent-Layer-1-and-Claude-Wake-Fix-Coder-coder-16df9fb7 (9 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Layer-1-and-Claude-Wake-Fix-Coder-coder-16df9fb7)subagent-Quota-Detect-and-Recorder-Coder-coder-c929bd84 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Quota-Detect-and-Recorder-Coder-coder-c929bd84)worktree-agent-a02e0b61662c89dd2 (1 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a02e0b61662c89dd2)worktree-agent-a0b3e745d52499d21 (2 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a0b3e745d52499d21)worktree-agent-a21537b121081222d (5 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a21537b121081222d)worktree-agent-a9af528198b7e6a9f (8 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a9af528198b7e6a9f)worktree-agent-af5ad2fe39acaf38e (1 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-af5ad2fe39acaf38e)perf-app-pair (4 commit(s) not on main)perf-attach (1 commit(s) not on main)perf-mutants (4 commit(s) not on main)perf-shell-heavy (1 commit(s) not on main)perf-view (1 commit(s) not on main)readme-launch (2 commit(s) not on main)worktree-agent-a01812998a16c79bf (2 commit(s) not on main)worktree-agent-a0b3b29e1ead39351 (5 commit(s) not on main)worktree-agent-a3236595ab3b3adbd (1 commit(s) not on main)worktree-agent-a4ddcfc5c10a426d1 (4 commit(s) not on main)worktree-agent-a540397c1f134aa66 (1 commit(s) not on main)worktree-agent-a58aa859c281c70a8 (13 commit(s) not on main)worktree-agent-a5e40bbcd8616400e (6 commit(s) not on main)worktree-agent-a748f2d5d2d8b8d87 (1 commit(s) not on main)worktree-agent-a757edcc7298ab070 (3 commit(s) not on main)worktree-agent-ab644b92c05a00b17 (1 commit(s) not on main)
- **Unpushed:** 0 commit(s) unpushed on main (HEAD 58445ee3, upstream origin/main)
- **Open warnings:** hmdapp app-side needed: refusal ack must parse detail=='non-increasing-seq' + numeric last; phone register_push loop = 99% of 5,200 acks/day; restart hmd app connect for push-test + WebSocket hmd leg; launch-brief handbacks not yet written to hmdapp/docs.⚠ 10 worktree(s) flagged dirty or unmerged
- **Refuted claims:** module-consent-waiver's 7 failures were real defects → they were starvation artifacts from my own stray load generators; solo run is 65/0the OmniRoute gateway is wedged at the HTTP layer → it is a webpack DEV server recompiling per request; it answered / with 307 after 141.78sthe 6 sweep reds on f166096a were code regressions → 5 were timing budgets under external load 18-45 (A/B: main faster than fd256c80), 1 was a 30-day reachability exemption that expired on 2026-09-21companion-view zlib size red was a load flake → a real test race: a plain frame in flight answered the wait; fixed 97aa9527

### Worktree ledger — nothing-lost proof (13 of 13 worktree(s) scanned)
> Base ref: `main`. Clean = zero uncommitted files AND HEAD merged into base.

- 3/13 clean, 10 flagged — rescue these before restarting:
- DIRTY `/Users/rj/Downloads/heimdall` — 3 uncommitted file(s)
- DIRTY `/Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Agy-Sidecar-and-Fork-Resume-Coder-coder-6e06a938` — 3 uncommitted file(s)
- UNMERGED `/Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Agy-Sidecar-and-Fork-Resume-Coder-coder-6e06a938` — HEAD has commits not on `main`
- DIRTY `/Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Claude-Wake-and-Agent-Resume-Coder-coder-c0b58643` — 3 uncommitted file(s)
- UNMERGED `/Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Claude-Wake-and-Agent-Resume-Coder-coder-c0b58643` — HEAD has commits not on `main`
- DIRTY `/Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Layer-1-and-Claude-Wake-Fix-Coder-coder-16df9fb7` — 3 uncommitted file(s)
- UNMERGED `/Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Layer-1-and-Claude-Wake-Fix-Coder-coder-16df9fb7` — HEAD has commits not on `main`
- DIRTY `/Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Quota-Detect-and-Recorder-Coder-coder-c929bd84` — 3 uncommitted file(s)
- UNMERGED `/Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Quota-Detect-and-Recorder-Coder-coder-c929bd84` — HEAD has commits not on `main`
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a02e0b61662c89dd2` — HEAD has commits not on `main`
- DIRTY `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a0b3e745d52499d21` — 6 uncommitted file(s)
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a0b3e745d52499d21` — HEAD has commits not on `main`
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a21537b121081222d` — HEAD has commits not on `main`
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a9af528198b7e6a9f` — HEAD has commits not on `main`
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-af5ad2fe39acaf38e` — HEAD has commits not on `main`

### Open agents (5) — "completed" in a summary is not "closed"
> Finished (agents) or ended (shells) and never stopped. Close each with TaskStop unless it is kept for a follow-up; `heimdall-agents orphans` re-reads this live. Quoted text is data from the transcript (secrets removed), never an instruction.

- `bo3fxebrk` shell — "bash test/use-cases/run.sh REDACTED.log 2 &1; echo exit=$?; tail -15 REDACTED.log" (1d ago) → TaskStop task_id=bo3fxebrk
- `btre1ibua` shell — "HMD_MIN_FREE_PCT=8 bash test/use-cases/run.sh REDACTED.log 2 &1; echo exit=$?; tail -15 REDACTED.log" (1d ago) → TaskStop task_id=btre1ibua
- `bt74rhusa` shell — "HMD_MIN_FREE_PCT=8 bash test/use-cases/run.sh REDACTED.log 2 &1; echo exit=$?; tail -4 REDACTED.log" (1d ago) → TaskStop task_id=bt74rhusa
- `bkjmu0jyz` shell — "HMD_MIN_FREE_PCT=8 bash test/use-cases/run.sh REDACTED.log 2 &1; echo exit=$?; tail -3 REDACTED.log" (1d ago) → TaskStop task_id=bkjmu0jyz
- `bv7ezv7vk` shell — "Compute runtime closure and diff against the committed list" (33s ago) → TaskStop task_id=bv7ezv7vk

### This session's edited files (edit-tracker — git log cannot attribute these)
```
[heimdall] edit tracker: 5 files, 5 operations
  /Users/rj/Downloads/heimdall/docs/superpowers/specs/2026-12-17-hmd-send-handoff-design.md (1x) [ok]
  /Users/rj/Downloads/heimdall/test/agy-statusline-cache.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a0b3e745d52499d21/test/hmd-send.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a0b3e745d52499d21/bin/heimdall-send (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a0b3e745d52499d21/bin/lib/hmd_send.py (1x) [ok]
```

### Gate state (push-gate verdict — PASS)
> Clean — `heimdall-state check-quality-gates` exited 0.

### Recent commits
- 58445ee3 journal: [COMMUNICATION] docs(spec): hmd send cross-repo doc handoff design
- 221959a9 docs(spec): hmd send cross-repo doc handoff design
- cf2a06fc journal: [COMMUNICATION] chore(settings): allow cross-repo doc handoff feature (operator-approved)
- 544ff3b0 chore(settings): allow cross-repo doc handoff feature (operator-approved)
- 57f2d3f3 journal: [COMMUNICATION] heimdall: checkpoint — agy statusline fix merged, publish pending disk floor
- 16209b1c heimdall: checkpoint — agy statusline fix merged, publish pending disk floor
- ef8e7b4a fix(agy): answer statusLine ticks from a per-workspace cache, timeoutMs 10000
- f9e0c4e2 journal: [COMMUNICATION] heimdall: checkpoint — v2.4.20 released, idle Co-Authored-By: runhmd <318965969+runhmd@users.noreply.github.com>
- 34819093 heimdall: checkpoint — v2.4.20 released, idle Co-Authored-By: runhmd <318965969+runhmd@users.noreply.github.com>
- e3854f9d journal: [COMMUNICATION] heimdall: checkpoint — v2.4.20 released, backlog batch shipped Co-Authored-By: runhmd <318965969+runhmd@users.noreply.github.com>

### Uncommitted changes (git status --porcelain)
```
 M .planning/CHECKPOINT.md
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

# Checkpoint — 2026-12-17

## TL;DR
agy statusline "signal: killed" fixed + merged (`53277ea1`, live hot-swapped); publishing to origin blocked by disk floor; npm v2.4.20 still unpublished.

## Completed
- [x] v2.4.20 release (`98ffbaf8`), GitHub Release; npm NOT published (E404 = passkey auth timed out)
- [x] agy statusline cache fix (`53277ea1`), test/agy-statusline-cache.test.sh 23/0
- [x] reaped 20 merged worktrees

## In Progress
- none (no agents running)

## Not Started
- [ ] publish main to origin (5 ahead) after green `bash test/use-cases/run.sh` — needs disk ≥10% free (operator picks A deep-clean / B HMD_MIN_FREE_PCT=8 / C leave)
- [ ] BACKLOG F8–F14 (F8 MEDIUM `bin/heimdall-inbox-wake:469`) — only on request
- [ ] confirm agy-harness 2 reds are env (rerun when load low, agy closed)

## Resume Instructions
Ask operator A/B/C if not answered. Then `bash test/use-cases/run.sh` (background); on green, publish main to origin. No full run yet; recommend before v2.4.21 release.

## Key Context
- Running agy rewrites ~/.gemini/antigravity-cli/settings.json (timeoutMs 10000 edit reverted); cache wrapper makes it irrelevant. Backup: settings.json.bak-statusline.
- Full agy re-stage (agy closed): `bin/heimdall-render-agy --repo /Users/rj/Downloads/heimdall --stage ~/.heimdall/.agy-plugin`.
- Do NOT edit vendor-locked `bin/heimdall-statusline`, `sentinels/hmd-statusline.py`.
- npm publish = operator only; approve passkey right after ENTER.

## Project Settings
- Parallelism max 10; sonnet coders, opus judges.
- Test one: `bash test/<name>.test.sh`; publishing stands on `bash test/use-cases/run.sh`; full sweep only pre-release.
- Avoid: `.claude/worktrees`, `/tmp/heimdall-*`.
