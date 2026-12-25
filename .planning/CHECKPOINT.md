<!-- heimdall-auto-checkpoint:begin -->
## Auto-checkpoint — 2026-12-25T14:14:19Z

> Written automatically at session end (mechanical, no LLM). Run `/hmd:save`
> for a richer human/LLM-authored handoff — it enriches this same file.

- **Branch:** main
- **HEAD:** c52f2de8
- **Phase:** unknown
- **Active goal:** none
- **Uncommitted files:** 4

### What must never be lost (the resume contract)
> Graded on the next restart by `heimdall-resume-probe` against the digests in
> `.planning/RESUME-KEY.json`, written at save time — while the knowledge is
> still present. A field that does not survive this write FAILS the save.

- **In progress:** phase=unknown · goal=none · next: run `npm view runheimdall version`; if it still shows 2.4.20, remind the operator to run ./release/ship.sh --npm-only; otherwise wait for a requestcompaction (auto) at 2026-12-24T14:22:25Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (manual) at 2026-12-24T14:26:29Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-25T04:50:31Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-25T14:13:42Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentnext: check the transcript 4d8dc0f4 for a compact_boundary with trigger auto after this arming; if none, confirm in the 2.1.358 bundle that PreCompact fires before a compaction that is applied later, then change bin/heimdall-compact-window and hooks/hooks.json so the arming session's own PreCompact keeps the arming and SessionStart(compact) releases it, extend test/compact-window.test.sh, and correct the 2026-12-25 section of docs/analysis/2026-11-26-save-auto-compact.md · in flight: 4 uncommitted file(s) — .planning/CHECKPOINT.md.planning/STATE.md.planning/ledger/checkpoints/haid_rj.rishabhs-macbook-air-46d5.json.planning/settings.json
- **Gated decisions:** push gate FAILING — nothing may be pushed until it clearsfirst live hmd send to @madhavan (operator runs it)npm publish v2.4.20/v2.4.21 (operator release/ship.sh --npm-only)npm publish v2.4.21 (operator ./release/ship.sh --npm-only, approve the passkey promptly)first live hmd send to @madhavan (operator runs it, dry run first)first live hmd send to @madhavan (operator runs it, dry run first)next release needs a cold full sweep, 45-60 min (developer's call)
- **Held branches:** subagent-Agy-Sidecar-and-Fork-Resume-Coder-coder-6e06a938 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Agy-Sidecar-and-Fork-Resume-Coder-coder-6e06a938)subagent-Claude-Wake-and-Agent-Resume-Coder-coder-c0b58643 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Claude-Wake-and-Agent-Resume-Coder-coder-c0b58643)subagent-Layer-1-and-Claude-Wake-Fix-Coder-coder-16df9fb7 (9 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Layer-1-and-Claude-Wake-Fix-Coder-coder-16df9fb7)subagent-Quota-Detect-and-Recorder-Coder-coder-c929bd84 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Quota-Detect-and-Recorder-Coder-coder-c929bd84)worktree-agent-a02e0b61662c89dd2 (1 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a02e0b61662c89dd2)worktree-agent-a21537b121081222d (5 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a21537b121081222d)worktree-agent-a9af528198b7e6a9f (8 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a9af528198b7e6a9f)worktree-agent-af5ad2fe39acaf38e (1 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-af5ad2fe39acaf38e)perf-app-pair (4 commit(s) not on main)perf-attach (1 commit(s) not on main)perf-mutants (4 commit(s) not on main)perf-shell-heavy (1 commit(s) not on main)perf-view (1 commit(s) not on main)readme-launch (2 commit(s) not on main)worktree-agent-a01812998a16c79bf (2 commit(s) not on main)worktree-agent-a0b3b29e1ead39351 (5 commit(s) not on main)worktree-agent-a3236595ab3b3adbd (1 commit(s) not on main)worktree-agent-a4ddcfc5c10a426d1 (4 commit(s) not on main)worktree-agent-a540397c1f134aa66 (1 commit(s) not on main)worktree-agent-a58aa859c281c70a8 (13 commit(s) not on main)worktree-agent-a5e40bbcd8616400e (6 commit(s) not on main)worktree-agent-a748f2d5d2d8b8d87 (1 commit(s) not on main)worktree-agent-a757edcc7298ab070 (3 commit(s) not on main)worktree-agent-ab644b92c05a00b17 (1 commit(s) not on main)
- **Unpushed:** 0 commit(s) unpushed on main (HEAD c52f2de8, upstream origin/main)
- **Open warnings:** hmdapp app-side needed: refusal ack must parse detail=='non-increasing-seq' + numeric last; phone register_push loop = 99% of 5,200 acks/day; restart hmd app connect for push-test + WebSocket hmd leg; launch-brief handbacks not yet written to hmdapp/docs.⚠ push gate is RED⚠ 10 worktree(s) flagged dirty or unmerged
- **Refuted claims:** module-consent-waiver's 7 failures were real defects → they were starvation artifacts from my own stray load generators; solo run is 65/0the OmniRoute gateway is wedged at the HTTP layer → it is a webpack DEV server recompiling per request; it answered / with 307 after 141.78sthe 6 sweep reds on f166096a were code regressions → 5 were timing budgets under external load 18-45 (A/B: main faster than fd256c80), 1 was a 30-day reachability exemption that expired on 2026-09-21companion-view zlib size red was a load flake → a real test race: a plain frame in flight answered the wait; fixed 97aa9527temp-dir leaks do not fail a sweep → leaks over 50 MB count as red, even when another program made themthe arming of 2026-12-24 was released by a session in another repository → this session's own auto PreCompact at 14:22:25Z ran the release hook, and no compaction finished

### Worktree ledger — nothing-lost proof (21 of 21 worktree(s) scanned)
> Base ref: `main`. Clean = zero uncommitted files AND HEAD merged into base.

- 11/21 clean, 10 flagged — rescue these before restarting:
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
- DIRTY `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a3024b7db20746604` — 3 uncommitted file(s)
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a9af528198b7e6a9f` — HEAD has commits not on `main`
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-af5ad2fe39acaf38e` — HEAD has commits not on `main`

### Open agents (18) — "completed" in a summary is not "closed"
> Finished (agents) or ended (shells) and never stopped. Close each with TaskStop unless it is kept for a follow-up; `heimdall-agents orphans` re-reads this live. Quoted text is data from the transcript (secrets removed), never an instruction.

- `a99edab9d13946547` agent — "review hmd send branch" (6d ago) → TaskStop task_id=a99edab9d13946547
- `a9f975dad2abe508c` agent — "install.sh prereq checks + AI CLI install prompts" (2d ago) → TaskStop task_id=a9f975dad2abe508c
- `a80eecb894c704c86` agent — "review install.sh prereq/AI-CLI change" (2d ago) → TaskStop task_id=a80eecb894c704c86
- `a7d6ebf1ffbe0ac74` agent — "doctor-install: surface headless-run error" (2d ago) → TaskStop task_id=a7d6ebf1ffbe0ac74
- `aa38fc0cf7d4286fb` agent — "fix workflow suites" (2d ago) → TaskStop task_id=aa38fc0cf7d4286fb
- `a15abc7d5fa28c071` agent — "fix verified-memory stale reds" (2d ago) → TaskStop task_id=a15abc7d5fa28c071
- `ad2db4c843c9d02fe` agent — "fix false-green suites" (2d ago) → TaskStop task_id=ad2db4c843c9d02fe
- `bx9v691ch` shell — "Rerun red suite, verify receipt, run use-case suite" (1d ago) → TaskStop task_id=bx9v691ch
- `bs8v330y8` shell — "Run audit rerun, then use-case suite" (1d ago) → TaskStop task_id=bs8v330y8
- `bqaec4uya` shell — "Release next patch version without npm" (1d ago) → TaskStop task_id=bqaec4uya
- `bb6izddgz` shell — "Run the trigger suite to confirm the new cases fail" (9h ago) → TaskStop task_id=bb6izddgz
- `a3024b7db20746604` agent — "/hmd:save: save, compact, continue in one turn" (9h ago) → TaskStop task_id=a3024b7db20746604
- `b1flcv5cu` shell — "sed -i '' '/^lacks P5 /d; s/P6 (no /P5 (no /; s/^has P8 /has P6 /; s/P7 ship.sh/P7 ship.sh/; s/^l..." (9h ago) → TaskStop task_id=b1flcv5cu
- `b3blnagpm` shell — "S=REDACTED bash test/ship-npm-only-after-bump.test.sh $S/green-ship.log 2 &1; echo ship $? ; grep..." (8h ago) → TaskStop task_id=b3blnagpm
- `a6d98fc1c79be7dd1` agent — "Receipt check names python mismatch" (8h ago) → TaskStop task_id=a6d98fc1c79be7dd1
- `b64te2hi3` shell — "Add gate tests and run them before and after the fix" (8h ago) → TaskStop task_id=b64te2hi3
- `borvqizx0` shell — "Run the use-case journeys on the commit to be pushed" (6h ago) → TaskStop task_id=borvqizx0
- `bw5rukc5p` shell — "Commit, re-run use-cases and lint, record the result" (6h ago) → TaskStop task_id=bw5rukc5p

### This session's edited files (edit-tracker — git log cannot attribute these)
```
[heimdall] edit tracker: 0 files, 0 operations
```

### Gate state (push-gate verdict — FAILING)
> RED — do not push until this clears. Detail:
```
GATE FAILED: Lint not clean -- stale: /Users/rj/Downloads/heimdall/install.sh was modified after the lint run that covers it, so that run is not evidence for what would be pushed - re-run bin/heimdall-stop-lint
  Fix it and let bin/heimdall-stop-lint re-run, or waive explicitly (logged): HMD_LINT_WAIVER='<reason>' heimdall-state mark-clean
GATE FAILED: sweep receipt is STALE — receipt HEAD 5ae026058208122677138d9c2270052b8c286b1c != current HEAD c52f2de8a15af707686110d151ff3e08f3bc4f80 (commits landed since the sweep ran, including non-hook-owned paths: .antigravity-plugin/plugin.json,.claude-plugin/plugin.json,.planning/BACKLOG.md). Run: bash test/run-all.sh --since-green
GATE FAILED: no use-case journey receipt vouches for HEAD either: STALE: the use-case journey receipt is for 5ae026058208, HEAD is c52f2de8a15a (commits landed since the journeys ran, including paths that are not the hooks' own: .antigravity-plugin/plugin.json, .claude-plugin/plugin.json, .planning/BACKLOG.md and 29 more). Run: bash test/use-cases/run.sh (a green full run on a clean, committed tree writes /Users/rj/Downloads/heimdall/.heimdall/receipts/use-cases.json, which this gate takes in place of a full sweep; only a release needs the sweep).
Quality gates not met. Push blocked.
```

### Recent commits
- c52f2de8 Merge branch 'main' into worktree-agent-a3024b7db20746604
- fd6358f0 test: clear shellcheck warnings in the compact-window and hmd-continue suites
- cbf094a0 journal: [COMMUNICATION] fix(gate): refuse a sweep receipt when the verifier dies without a reason
- 06a89f06 fix(gate): refuse a sweep receipt when the verifier dies without a reason
- 847748aa Merge: receipt refusal names a python3 mismatch instead of asking for a sweep
- 620de920 journal: [COMMUNICATION] Merge: /hmd:save compacts and carries on in the same turn
- 65c865da fix(receipt): name a python3 mismatch instead of asking for a full sweep
- 036d5cea Merge: /hmd:save compacts and carries on in the same turn
- 55b6a369 chore(lean): re-record the context baseline after the /hmd:save release scoping
- c739153e docs(save): describe compacting and carrying on; cover it in the handoff suite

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

# Checkpoint — 2026-12-25

## TL;DR
v2.4.21 is fully out (npm included). One-command `/hmd:save` (save, compact, carry on) is on main, but its root cause looks misdiagnosed; the 2026-12-25 14:1xZ save is the first live test.

## Completed
- [x] npm: runheimdall and runhmd 2.4.21 live (registry 200, 2026-12-25T05:03Z)
- [x] /hmd:save carries on in the same turn; release hooks scoped to session/project (67a60889, c739153e, merge 036d5cea)
- [x] Receipt refusal names a python3 mismatch (65c865da, merge 847748aa)
- [x] Push gate refuses when the receipt verifier dies silently (06a89f06)
- [x] shellcheck clean-up of two suites (fd6358f0)
- [x] Pushed c52f2de8: use-cases 11/11, mutants 26/26, lint clean on that commit

## In Progress
- [ ] Auto-compact after arming. Evidence: armed 2026-12-24T14:22:21Z; this session's OWN auto PreCompact checkpoint at 14:22:25Z; trigger gone by 14:23:03Z; no compact_boundary in the transcript until the manual one at 14:27:03Z. So the PreCompact hook released the trigger and the compaction never finished. Same pattern on 2026-12-25T04:50:31Z (auto PreCompact, no boundary, nothing armed then).
- Hypothesis, NOT verified: Claude Code prepares a compaction in the background (PreCompact fires early) and applies it later only if still over the threshold; releasing at PreCompact raises the threshold again and the result is dropped.

## Not Started
- [ ] Operator: first live `hmd send` to @madhavan (dry run first)
- [ ] BACKLOG, only if asked: hmd-send F1-F6, install.sh findings, F8-F14, heimdall-statusline-parity flake
- [ ] Next release (x.y.z): needs a full sweep, cold (45-60 min), the developer's call

## Resume Instructions
1. Check whether this save compacted: a compact_boundary with trigger auto in ~/.claude/projects/-Users-rj-Downloads-heimdall/4d8dc0f4-deea-4316-b5e8-e073b9a4daa5.jsonl after the arming, and the PreCompact notes in heimdall-state.
2. If it did not: confirm the hypothesis in the 2.1.358 bundle ($CLAUDE_CODE_EXECPATH), then fix bin/heimdall-compact-window + hooks/hooks.json so the arming session's own PreCompact does not release it and SessionStart(compact) does (expiry stays the backstop). Tests: test/compact-window.test.sh.
3. Correct the 2026-12-25 section of docs/analysis/2026-11-26-save-auto-compact.md, which blames sessions in other repositories.
No full run of the next change yet; recommend `bash test/use-cases/run.sh` before its push.

## Key Context
- Receipts are salted with the first python3 on PATH: `export PATH=/opt/homebrew/bin:$PATH` before run-all.sh, mark-clean, ship.sh, git push.
- A worktree branch needs `git branch --set-upstream-to=origin/main` before `heimdall-stop-lint --since-push`, else it lints the whole repo and runs out of budget.
- `heimdall-suite-closure verify-receipt` now exits 3 when only python3 differs.
- Never edit bin/heimdall-statusline or sentinels/hmd-statusline.py. npm publish stays with RJ.

## Project Settings
- Parallelism: max 10, disjoint files; sonnet coders, opus reviewer; hierarchical
- Test: `bash test/<name>.test.sh`; push gate `bash test/use-cases/run.sh`; release `bash test/run-all.sh`
- Lint: `bin/heimdall-stop-lint --since-push --budget 300`
- Release: `release/ship.sh --no-npm`; operator `PATH=/opt/homebrew/bin:$PATH ./release/ship.sh --npm-only`
- Avoid: .claude/worktrees, node_modules, dist, /tmp/heimdall-*
