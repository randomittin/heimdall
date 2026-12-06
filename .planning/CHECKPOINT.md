<!-- heimdall-auto-checkpoint:begin -->
## Auto-checkpoint — 2026-12-06T05:23:58Z

> Written automatically at session end (mechanical, no LLM). Run `/hmd:save`
> for a richer human/LLM-authored handoff — it enriches this same file.

- **Branch:** main
- **HEAD:** e3854f9d
- **Phase:** unknown
- **Active goal:** none
- **Uncommitted files:** 3

### What must never be lost (the resume contract)
> Graded on the next restart by `heimdall-resume-probe` against the digests in
> `.planning/RESUME-KEY.json`, written at save time — while the knowledge is
> still present. A field that does not survive this write FAILS the save.

- **In progress:** phase=unknown · goal=none · compaction (auto) at 2026-12-05T20:18:40Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-05T20:28:05Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-05T20:56:57Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentnext: none queued; on request fix BACKLOG F8-F14 (F8 MEDIUM bin/heimdall-inbox-wake:469) as next batch, one review, use-case run, pushcompaction (manual) at 2026-12-06T05:23:03Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentnext: none queued; on request fix BACKLOG F8-F14 (F8 MEDIUM bin/heimdall-inbox-wake:469) as next batch, one opus review, bash test/use-cases/run.sh, push · in flight: 3 uncommitted file(s) — .planning/CHECKPOINT.md.planning/ledger/checkpoints/haid_rj.rishabhs-macbook-air-46d5.json.planning/settings.json
- **Gated decisions:** push gate FAILING — nothing may be pushed until it clearslive confirmation that /hmd:save compacts by itselfInteractive TTY WebAuthn passkey npm publish (./release/ship.sh --npm-only) waits on operatorUploading main branch updates (e9caa0f8 + checkpoint) and running fresh incremental full sweep await operator approvalnpm publish v2.4.19 (operator ./release/ship.sh --npm-only); full sweep before v2.4.20 (developer's call)npm publish v2.4.20 (operator ./release/ship.sh --npm-only)npm publish v2.4.20 (operator ./release/ship.sh --npm-only)
- **Held branches:** subagent-Agy-Sidecar-and-Fork-Resume-Coder-coder-6e06a938 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Agy-Sidecar-and-Fork-Resume-Coder-coder-6e06a938)subagent-Claude-Wake-and-Agent-Resume-Coder-coder-c0b58643 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Claude-Wake-and-Agent-Resume-Coder-coder-c0b58643)subagent-Layer-1-and-Claude-Wake-Fix-Coder-coder-16df9fb7 (9 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Layer-1-and-Claude-Wake-Fix-Coder-coder-16df9fb7)subagent-Quota-Detect-and-Recorder-Coder-coder-c929bd84 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Quota-Detect-and-Recorder-Coder-coder-c929bd84)worktree-agent-a02e0b61662c89dd2 (1 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a02e0b61662c89dd2)worktree-agent-a21537b121081222d (5 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a21537b121081222d)worktree-agent-a9af528198b7e6a9f (8 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a9af528198b7e6a9f)perf-app-pair (4 commit(s) not on main)perf-attach (1 commit(s) not on main)perf-mutants (4 commit(s) not on main)perf-shell-heavy (1 commit(s) not on main)perf-view (1 commit(s) not on main)readme-launch (2 commit(s) not on main)worktree-agent-a01812998a16c79bf (2 commit(s) not on main)worktree-agent-a0b3b29e1ead39351 (5 commit(s) not on main)worktree-agent-a3236595ab3b3adbd (1 commit(s) not on main)worktree-agent-a4ddcfc5c10a426d1 (4 commit(s) not on main)worktree-agent-a540397c1f134aa66 (1 commit(s) not on main)worktree-agent-a58aa859c281c70a8 (13 commit(s) not on main)worktree-agent-a5e40bbcd8616400e (6 commit(s) not on main)worktree-agent-a748f2d5d2d8b8d87 (1 commit(s) not on main)worktree-agent-a757edcc7298ab070 (3 commit(s) not on main)worktree-agent-ab644b92c05a00b17 (1 commit(s) not on main)worktree-agent-af5ad2fe39acaf38e (1 commit(s) not on main)
- **Unpushed:** 2 commit(s) unpushed on main (HEAD e3854f9d, upstream origin/main)
- **Open warnings:** hmdapp app-side needed: refusal ack must parse detail=='non-increasing-seq' + numeric last; phone register_push loop = 99% of 5,200 acks/day; restart hmd app connect for push-test + WebSocket hmd leg; launch-brief handbacks not yet written to hmdapp/docs.⚠ push gate is RED⚠ 8 worktree(s) flagged dirty or unmerged
- **Refuted claims:** module-consent-waiver's 7 failures were real defects → they were starvation artifacts from my own stray load generators; solo run is 65/0the OmniRoute gateway is wedged at the HTTP layer → it is a webpack DEV server recompiling per request; it answered / with 307 after 141.78sthe 6 sweep reds on f166096a were code regressions → 5 were timing budgets under external load 18-45 (A/B: main faster than fd256c80), 1 was a 30-day reachability exemption that expired on 2026-09-21companion-view zlib size red was a load flake → a real test race: a plain frame in flight answered the wait; fixed 97aa9527

### Worktree ledger — nothing-lost proof (25 of 32 worktree(s) scanned (+7 more not scanned))
> Base ref: `main`. Clean = zero uncommitted files AND HEAD merged into base.

- 17/25 clean, 8 flagged — rescue these before restarting:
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
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a21537b121081222d` — HEAD has commits not on `main`
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-a9af528198b7e6a9f` — HEAD has commits not on `main`

### Open agents (40) — "completed" in a summary is not "closed"
> Finished (agents) or ended (shells) and never stopped. Close each with TaskStop unless it is kept for a follow-up; `heimdall-agents orphans` re-reads this live. Quoted text is data from the transcript (secrets removed), never an instruction.

- `brp008gec` shell — "Run the four requested suites once, sequentially" (3d ago) → TaskStop task_id=brp008gec
- `a5c5923518934676e` agent — "land agy Fix A onto main" (3d ago) → TaskStop task_id=a5c5923518934676e
- `bz7jz8a3g` shell — "Run the four listed suites once, sequentially" (3d ago) → TaskStop task_id=bz7jz8a3g
- `bc7pll4h9` shell — "Block until runner2 finishes, then show results" (3d ago) → TaskStop task_id=bc7pll4h9
- `bfjazs385` shell — "Re-run the two red suites with run-all env scrub" (3d ago) → TaskStop task_id=bfjazs385
- `b9t5rgbur` shell — "Block until the run finishes, then show results" (3d ago) → TaskStop task_id=b9t5rgbur
- `bb46sdlci` shell — "Run agy-quota-continue and agy-harness on the amended tree" (3d ago) → TaskStop task_id=bb46sdlci
- `a8796de393a20de13` agent — "finish agy Fix B worker" (3d ago) → TaskStop task_id=a8796de393a20de13
- `bpa0it7i3` shell — "RED run of own test file on pre-fix hook" (3d ago) → TaskStop task_id=bpa0it7i3
- `b6n008fjz` shell — "GREEN run of agy-quota-continue test" (3d ago) → TaskStop task_id=b6n008fjz
- `b3plngje2` shell — "GREEN run of agy-harness test" (3d ago) → TaskStop task_id=b3plngje2
- `b1saexhil` shell — "Baseline agy-harness run on plain main (scratch worktree)" (3d ago) → TaskStop task_id=b1saexhil
- `bnw8qdcq4` shell — "RED run: new tests against the 05dbc0f1 hook (scratch)" (3d ago) → TaskStop task_id=bnw8qdcq4
- `bfjd0fl1f` shell — "GREEN run of agy-quota-continue after the hook fix" (3d ago) → TaskStop task_id=bfjd0fl1f
- `a0400f2f408c0f9d0` agent — "fix HIGH worktree-path injection agy-hook" (3d ago) → TaskStop task_id=a0400f2f408c0f9d0
- `b7r0m4lci` shell — "Run 429-detect suite once, clean env" (3d ago) → TaskStop task_id=b7r0m4lci
- `bb2tllt23` shell — "Run quota-resume suite once, clean env" (3d ago) → TaskStop task_id=bb2tllt23
- `b2t9pp9it` shell — "Run agy-quota-continue suite once, clean env" (3d ago) → TaskStop task_id=b2t9pp9it
- `bvkz0f7n7` shell — "Re-run agy-quota-continue suite once after fix" (3d ago) → TaskStop task_id=bvkz0f7n7
- `ae92cd9c08c001e85` agent — "fix Fix A+B integration reds" (3d ago) → TaskStop task_id=ae92cd9c08c001e85
- `bq9ov3hwq` shell — "Run agy-harness once in clean env on the final tree" (3d ago) → TaskStop task_id=bq9ov3hwq
- `a0eef6b4c00e22ebc` agent — "fix 2 pre-existing agy-harness reds" (3d ago) → TaskStop task_id=a0eef6b4c00e22ebc
- `bhliqppgw` shell — "Run use-case journeys + mutants on frozen main" (2d ago) → TaskStop task_id=bhliqppgw
- `b8pcqizkg` shell — "Commit planning files, rerun use-cases for receipt" (2d ago) → TaskStop task_id=b8pcqizkg
- `b7tq1mu1a` shell — "Run 2 edited suites, commit, re-lint, use-cases" (2d ago) → TaskStop task_id=b7tq1mu1a
- `b5om08wax` shell — "Commit planning, run 2 suites, use-cases" (2d ago) → TaskStop task_id=b5om08wax
- `ab9b3e80227082471` agent — "run-all env scrub — test/run-all.sh" (1d ago) → TaskStop task_id=ab9b3e80227082471
- `aa68823fc8abd6cfd` agent — "agy-hook LOWs — PreInvocation/PostToolUse" (1d ago) → TaskStop task_id=aa68823fc8abd6cfd
- `a5d3d328fb094d8a3` agent — "session-fork poll bound + 12f flake" (1d ago) → TaskStop task_id=a5d3d328fb094d8a3
- `brlgxqk37` shell — "Run the edited 429-detect test file once" (1d ago) → TaskStop task_id=brlgxqk37
- `a361080c2689360b6` agent — "429-detect false positive on tool output" (1d ago) → TaskStop task_id=a361080c2689360b6
- `bk49fx1fn` shell — "RED run of the watchdog test against the unmodified tools" (1d ago) → TaskStop task_id=bk49fx1fn
- `bhugd3p5n` shell — "RED run of the resume test against the unmodified tools" (1d ago) → TaskStop task_id=bhugd3p5n
- `bqjpky2q1` shell — "Start the watchdog test GREEN run in the background" (1d ago) → TaskStop task_id=bqjpky2q1
- `b9b3kdtnt` shell — "Start the resume test GREEN run in the background" (1d ago) → TaskStop task_id=b9b3kdtnt
- `bey3vx8tz` shell — "Start the pressure test GREEN run in the background" (1d ago) → TaskStop task_id=bey3vx8tz
- `bmpnaqiv0` shell — "Start the agy quota-continue test run in the background" (1d ago) → TaskStop task_id=bmpnaqiv0
- `bzia21uks` shell — "Run the watchdog test once on the patched tree" (1d ago) → TaskStop task_id=bzia21uks
- `bxfp1ok2e` shell — "Wait in background for the resume and agy runs to finish" (1d ago) → TaskStop task_id=bxfp1ok2e
- `ae9334e1ac7f44a45` agent — "path-trust — agent-watchdog + agent-resume" (1d ago) → TaskStop task_id=ae9334e1ac7f44a45
- (+89 more: heimdall-agents orphans)

### This session's edited files (edit-tracker — git log cannot attribute these)
```
[heimdall] edit tracker: 18 files, 29 operations
  /private/tmp/claude-501/-Users-rj-Downloads-heimdall/4d8dc0f4-deea-4316-b5e8-e073b9a4daa5/scratchpad/exp_gc.sh (1x) [ok]
  /private/tmp/claude-501/-Users-rj-Downloads-heimdall/4d8dc0f4-deea-4316-b5e8-e073b9a4daa5/scratchpad/exp_gc2.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a01098dcffb5585ee/test/heimdall-agent-watchdog.test.sh (4x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a01098dcffb5585ee/test/heimdall-resume-brief.test.sh (2x) [ok]
  /private/tmp/claude-501/-Users-rj/-Downloads-heimdall/placeholder.txt (1x) [MISSING]
  /private/tmp/claude-501/-Users-rj-Downloads-heimdall/4d8dc0f4-deea-4316-b5e8-e073b9a4daa5/scratchpad/exp_partial.sh (1x) [ok]
  /private/tmp/claude-501/-Users-rj-Downloads-heimdall/4d8dc0f4-deea-4316-b5e8-e073b9a4daa5/scratchpad/exp_shape.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a01098dcffb5585ee/bin/lib/hmd_worktree_trust.py (5x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a01098dcffb5585ee/bin/lib/hmd_worktree_trust.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a01098dcffb5585ee/bin/heimdall-resume-brief (1x) [ok]
  /private/tmp/claude-501/-Users-rj-Downloads-heimdall/4d8dc0f4-deea-4316-b5e8-e073b9a4daa5/scratchpad/run.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a57622a05bfeea46a/bin/heimdall-inbox-deliver (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-ad6c4eda4e3baca42/test/run-all-guards.test.sh (4x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-ad6c4eda4e3baca42/test/install-stranger.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-ad6c4eda4e3baca42/test/telemetry-run.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-ad6c4eda4e3baca42/test/update-prompt.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-ad6c4eda4e3baca42/test/launch-flow-integration.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-ad6c4eda4e3baca42/test/run-all.sh (1x) [ok]
```

### Gate state (push-gate verdict — FAILING)
> RED — do not push until this clears. Detail:
```
GATE FAILED: Lint not clean -- stale: /Users/rj/Downloads/heimdall/test/run-all.sh was modified after the lint run that covers it, so that run is not evidence for what would be pushed - re-run bin/heimdall-stop-lint
  Fix it and let bin/heimdall-stop-lint re-run, or waive explicitly (logged): HMD_LINT_WAIVER='<reason>' heimdall-state mark-clean
GATE FAILED: sweep receipt is STALE — receipt HEAD b6b4938425ced162af8eee5e2280f3570b27ce54 != current HEAD e3854f9d649276b607253935b39e2a0e101a2d43 (commits landed since the sweep ran, including non-hook-owned paths: .antigravity-plugin/plugin.json,.claude-plugin/plugin.json,.planning/CHECKPOINT.md). Run: bash test/run-all.sh --since-green
GATE FAILED: no use-case journey receipt vouches for HEAD either: STALE: the use-case journey receipt is for 2e4cec48fdc2, HEAD is e3854f9d6492 (commits landed since the journeys ran, including paths that are not the hooks' own: .antigravity-plugin/plugin.json, .claude-plugin/plugin.json, .planning/BACKLOG.md and 33 more). Run: bash test/use-cases/run.sh (a green full run on a clean, committed tree writes /Users/rj/Downloads/heimdall/.heimdall/receipts/use-cases.json, which this gate takes in place of a full sweep; only a release needs the sweep).
Quality gates not met. Push blocked.
```

### Recent commits
- e3854f9d journal: [COMMUNICATION] heimdall: checkpoint — v2.4.20 released, backlog batch shipped Co-Authored-By: runhmd <318965969+runhmd@users.noreply.github.com>
- 17a0fbe5 heimdall: checkpoint — v2.4.20 released, backlog batch shipped Co-Authored-By: runhmd <318965969+runhmd@users.noreply.github.com>
- 98ffbaf8 chore(release): v2.4.20
- b6b49384 Merge branch 'worktree-agent-ad6c4eda4e3baca42'
- edd4154a fix(test): scrub HEIMDALL_NO_INTRO (exported by an hmd restart) so the TTY-intro suites stay green in a restarted session's sweep
- 66fb2e2c fix: stop a heredoc comment naming agy-sidecar/agy-hook from laundering them to LIVE in the reachability census
- b11096d8 journal: [COMMUNICATION] docs(backlog): review findings F8-F14 for the v2.4.20 batch
- 90ba39ee docs(backlog): review findings F8-F14 for the v2.4.20 batch
- d9a3de4e journal: [COMMUNICATION] chore(planning): checkpoint state before v2.4.20 release
- fe50df8a chore(planning): checkpoint state before v2.4.20 release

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

# Checkpoint — 2026-12-06

## TL;DR
Remaining-backlog batch (F2–F7 + trust/sidecar/ship.sh gaps) fixed, reviewed once, full sweep green, v2.4.20 released (--no-npm) and pushed.

## Completed
- [x] A trust gate F2/F7/nested repo (acc976b1) + security-review HIGH fix gc/maintenance/lazy-fetch/helper-url (f470af15)
- [x] B F3 quote_subagent bounded sanitized task text, untrusted fence, empty-repo skip (ad266102, 1f1cb919)
- [x] C F5+F6 ResourceExhausted / ISO reset regexes (14ad2535)
- [x] D F4 429-detect Tier1 jq-only fallback (134544e6)
- [x] E unresolved-stop bounded probe (1800s x3), max_wait<=0 no wait, tracked QUOTA-STOP untrusted (2832c8be)
- [x] F ship.sh re-renders .antigravity-plugin/plugin.json (fc9e836a)
- [x] Sweep reds fixed: HEIMDALL_NO_INTRO scrub (edd4154a), reachability comment (66fb2e2c)
- [x] Full sweep green 598/598 at b6b49384; released v2.4.20 (98ffbaf8, tag v2.4.20, site 3779e3e)

## In Progress
- none

## Not Started
- [ ] Operator: `./release/ship.sh --npm-only` (v2.4.20; WebAuthn TTY)
- [ ] BACKLOG F8–F14 (F8 MEDIUM: bin/heimdall-inbox-wake:469 fallback still max-wait 0 unbounded + no tracked-QUOTA-STOP check)
- [ ] LOW: agy wake prompt rides argv (sidecar:791)

## Resume Instructions
Idle. Next batch = BACKLOG F8–F14 if operator asks. Full sweep already green on b6b49384 (release receipt); no new code since.

## Key Context
- Tracked QUOTA-STOP.json treated untrusted (no wake), never git rm --cached in user repo.
- Trust gate: narrowed EXEC_KEY + refuse gc.recentobjectshook, core.alternaterefscommand, helper-url remotes, partial clones on git<2.44; gitlink refusal narrowed to populated gitlinks.
- Sweeps run from an hmd-restarted session leak relaunch env; run-all.sh now scrubs all 5 exports.
- Agents frequently hit 50-turn limit: inspect worktree via git, resume with "commit first" message.

## Project Settings
- Parallelism: max 10, disjoint files; sonnet coders, opus reviewer.
- Test: `bash test/run-all.sh --failed --jobs 3 --timeout 300`; one suite `bash test/<name>.test.sh`.
- Release: `release/ship.sh --no-npm`, operator `--npm-only`.
- Avoid: .claude/worktrees, /tmp/heimdall-*.
