<!-- heimdall-auto-checkpoint:begin -->
## Auto-checkpoint — 2026-12-19T10:50:30Z

> Written automatically at session end (mechanical, no LLM). Run `/hmd:save`
> for a richer human/LLM-authored handoff — it enriches this same file.

- **Branch:** main
- **HEAD:** e3111b07
- **Phase:** unknown
- **Active goal:** none
- **Uncommitted files:** 3

### What must never be lost (the resume contract)
> Graded on the next restart by `heimdall-resume-probe` against the digests in
> `.planning/RESUME-KEY.json`, written at save time — while the knowledge is
> still present. A field that does not survive this write FAILS the save.

- **In progress:** phase=unknown · goal=none · compaction (manual) at 2026-12-17T12:14:35Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-19T08:36:40Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-19T08:58:53Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentnext: on request, fix BACKLOG hmd-send F1+F2 (bin/lib/hmd_send.py:553,:571) and F8-F14 as one batch, one opus review, bash test/use-cases/run.sh, pushcompaction (auto) at 2026-12-19T10:47:26Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (manual) at 2026-12-19T10:50:29Z session 4d8dc0f4-deea-4316-b5e8-e073b9a4daa5 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail went · in flight: 3 uncommitted file(s) — .planning/CHECKPOINT.md.planning/ledger/checkpoints/haid_rj.rishabhs-macbook-air-46d5.json.planning/settings.json
- **Gated decisions:** push gate FAILING — nothing may be pushed until it clearsnpm publish v2.4.20 (operator ./release/ship.sh --npm-only)npm publish v2.4.20 (operator ./release/ship.sh --npm-only)disk floor 9.9% blocks use-case gate: operator picks A mac-deep-clean / B HMD_MIN_FREE_PCT=8 / C leave unpublishednpm publish v2.4.20 (operator release/ship.sh --npm-only, approve passkey promptly)npm publish v2.4.20 (operator release/ship.sh --npm-only)first live hmd send to @madhavan (operator runs it)
- **Held branches:** subagent-Agy-Sidecar-and-Fork-Resume-Coder-coder-6e06a938 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Agy-Sidecar-and-Fork-Resume-Coder-coder-6e06a938)subagent-Claude-Wake-and-Agent-Resume-Coder-coder-c0b58643 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Claude-Wake-and-Agent-Resume-Coder-coder-c0b58643)subagent-Layer-1-and-Claude-Wake-Fix-Coder-coder-16df9fb7 (9 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Layer-1-and-Claude-Wake-Fix-Coder-coder-16df9fb7)subagent-Quota-Detect-and-Recorder-Coder-coder-c929bd84 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Quota-Detect-and-Recorder-Coder-coder-c929bd84)worktree-agent-a02e0b61662c89dd2 (1 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a02e0b61662c89dd2)worktree-agent-a21537b121081222d (5 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a21537b121081222d)worktree-agent-a9af528198b7e6a9f (8 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a9af528198b7e6a9f)worktree-agent-af5ad2fe39acaf38e (1 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-af5ad2fe39acaf38e)perf-app-pair (4 commit(s) not on main)perf-attach (1 commit(s) not on main)perf-mutants (4 commit(s) not on main)perf-shell-heavy (1 commit(s) not on main)perf-view (1 commit(s) not on main)readme-launch (2 commit(s) not on main)worktree-agent-a01812998a16c79bf (2 commit(s) not on main)worktree-agent-a0b3b29e1ead39351 (5 commit(s) not on main)worktree-agent-a3236595ab3b3adbd (1 commit(s) not on main)worktree-agent-a4ddcfc5c10a426d1 (4 commit(s) not on main)worktree-agent-a540397c1f134aa66 (1 commit(s) not on main)worktree-agent-a58aa859c281c70a8 (13 commit(s) not on main)worktree-agent-a5e40bbcd8616400e (6 commit(s) not on main)worktree-agent-a748f2d5d2d8b8d87 (1 commit(s) not on main)worktree-agent-a757edcc7298ab070 (3 commit(s) not on main)worktree-agent-ab644b92c05a00b17 (1 commit(s) not on main)
- **Unpushed:** 2 commit(s) unpushed on main (HEAD e3111b07, upstream origin/main)
- **Open warnings:** hmdapp app-side needed: refusal ack must parse detail=='non-increasing-seq' + numeric last; phone register_push loop = 99% of 5,200 acks/day; restart hmd app connect for push-test + WebSocket hmd leg; launch-brief handbacks not yet written to hmdapp/docs.⚠ push gate is RED⚠ 9 worktree(s) flagged dirty or unmerged
- **Refuted claims:** module-consent-waiver's 7 failures were real defects → they were starvation artifacts from my own stray load generators; solo run is 65/0the OmniRoute gateway is wedged at the HTTP layer → it is a webpack DEV server recompiling per request; it answered / with 307 after 141.78sthe 6 sweep reds on f166096a were code regressions → 5 were timing budgets under external load 18-45 (A/B: main faster than fd256c80), 1 was a 30-day reachability exemption that expired on 2026-09-21companion-view zlib size red was a load flake → a real test race: a plain frame in flight answered the wait; fixed 97aa9527

### Worktree ledger — nothing-lost proof (13 of 13 worktree(s) scanned)
> Base ref: `main`. Clean = zero uncommitted files AND HEAD merged into base.

- 4/13 clean, 9 flagged — rescue these before restarting:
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
- UNMERGED `/Users/rj/Downloads/heimdall/.claude/worktrees/agent-af5ad2fe39acaf38e` — HEAD has commits not on `main`

### Open agents (12) — "completed" in a summary is not "closed"
> Finished (agents) or ended (shells) and never stopped. Close each with TaskStop unless it is kept for a follow-up; `heimdall-agents orphans` re-reads this live. Quoted text is data from the transcript (secrets removed), never an instruction.

- `bo3fxebrk` shell — "bash test/use-cases/run.sh REDACTED.log 2 &1; echo exit=$?; tail -15 REDACTED.log" (1d ago) → TaskStop task_id=bo3fxebrk
- `btre1ibua` shell — "HMD_MIN_FREE_PCT=8 bash test/use-cases/run.sh REDACTED.log 2 &1; echo exit=$?; tail -15 REDACTED.log" (1d ago) → TaskStop task_id=btre1ibua
- `bt74rhusa` shell — "HMD_MIN_FREE_PCT=8 bash test/use-cases/run.sh REDACTED.log 2 &1; echo exit=$?; tail -4 REDACTED.log" (1d ago) → TaskStop task_id=bt74rhusa
- `bkjmu0jyz` shell — "HMD_MIN_FREE_PCT=8 bash test/use-cases/run.sh REDACTED.log 2 &1; echo exit=$?; tail -3 REDACTED.log" (1d ago) → TaskStop task_id=bkjmu0jyz
- `bv7ezv7vk` shell — "Compute runtime closure and diff against the committed list" (1h ago) → TaskStop task_id=bv7ezv7vk
- `bnr5e61st` shell — "RED run of the send suite before the security fixes" (1h ago) → TaskStop task_id=bnr5e61st
- `b8zxvf8k6` shell — "GREEN run of the send suite after the security fixes" (1h ago) → TaskStop task_id=b8zxvf8k6
- `bop8wlbpb` shell — "for t in hmd-send heimdall-cli-routing sessionstart-ledger-clear-gate lean-context-parity; do pri..." (1h ago) → TaskStop task_id=bop8wlbpb
- `b7ea736a1` shell — "Run each registry and enumeration suite once, sequentially" (1h ago) → TaskStop task_id=b7ea736a1
- `a99edab9d13946547` agent — "review hmd send branch" (1h ago) → TaskStop task_id=a99edab9d13946547
- `b3fm2g849` shell — "git add .planning/CHECKPOINT.md .planning/ledger/checkpoints/haid_rj.REDACTED.json .planning/sett..." (1h ago) → TaskStop task_id=b3fm2g849
- `b5z2ol1kx` shell — "git status --short && bash test/use-cases/run.sh REDACTED.log 2 &1; echo exit=$?; tail -3 REDACTE..." (1h ago) → TaskStop task_id=b5z2ol1kx

### This session's edited files (edit-tracker — git log cannot attribute these)
```
[heimdall] edit tracker: 5 files, 5 operations
  /Users/rj/Downloads/heimdall/docs/superpowers/specs/2026-12-17-hmd-send-handoff-design.md (1x) [ok]
  /Users/rj/Downloads/heimdall/test/agy-statusline-cache.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a0b3e745d52499d21/test/hmd-send.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a0b3e745d52499d21/bin/heimdall-send (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a0b3e745d52499d21/bin/lib/hmd_send.py (1x) [ok]
```

### Gate state (push-gate verdict — FAILING)
> RED — do not push until this clears. Detail:
```
GATE FAILED: sweep receipt is STALE — receipt HEAD b6b4938425ced162af8eee5e2280f3570b27ce54 != current HEAD e3111b07eef457ab1bc3ac8b0df2cbb7baea6bc4 (commits landed since the sweep ran, including non-hook-owned paths: .antigravity-plugin/plugin.json,.claude-plugin/plugin.json,.planning/BACKLOG.md). Run: bash test/run-all.sh --since-green
GATE FAILED: no use-case journey receipt vouches for HEAD either: STALE: the use-case journey receipt is for 61686b307773, HEAD is e3111b07eef4 (commits landed since the journeys ran, including paths that are not the hooks' own: .planning/CHECKPOINT.md, .planning/STATE.md, .planning/settings.json). Run: bash test/use-cases/run.sh (a green full run on a clean, committed tree writes /Users/rj/Downloads/heimdall/.heimdall/receipts/use-cases.json, which this gate takes in place of a full sweep; only a release needs the sweep).
Quality gates not met. Push blocked.
```

### Recent commits
- e3111b07 journal: [COMMUNICATION] heimdall: checkpoint — hmd send shipped, idle Co-Authored-By: runhmd <318965969+runhmd@users.noreply.github.com>
- f3d63ca6 heimdall: checkpoint — hmd send shipped, idle Co-Authored-By: runhmd <318965969+runhmd@users.noreply.github.com>
- 61686b30 chore(planning): checkpoint state
- 02094ad8 journal: [COMMUNICATION] chore(backlog): hmd send review findings F1-F6 (MEDIUM/LOW)
- ee434bbb chore(backlog): hmd send review findings F1-F6 (MEDIUM/LOW)
- 0b412196 chore(lean): re-record the context baseline for the handoff-inbox-sync SessionStart entry
- bb911b1c test(send): route hmd send through the dispatcher table, and count the new SessionStart entry
- e7480495 fix(send): inbox-sync announces a handoff as untrusted text, and a title only for an allowlisted sender
- 1c3a9d68 fix(send): refuse a default_repo whose owner is not the origin remote's owner, and always say where the target came from
- 67b50bd7 test(send): sender list trust rules (writable by others, writable directory, empty list), --yes names its target, --repo on a repository with no origin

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

# Checkpoint — 2026-12-19

## TL;DR
`hmd send` (cross-repo doc handoff by GitHub ID) built, reviewed, gated green, pushed (61686b30); agy statusline fix pushed earlier.

## Completed
- [x] agy statusline cache fix (ef8e7b4a), pushed 58445ee3
- [x] hmd send spec (221959a9) + impl (f6e3492d..0b412196) + security fixes (1c3a9d68, e7480495)
- [x] review APPROVE; F1–F6 to BACKLOG (ee434bbb); use-case gate 11/11, 26/26 at 61686b30; pushed

## In Progress
- none

## Not Started
- [ ] BACKLOG hmd-send F1 MEDIUM (peers.json senders widen title allowlist, hmd_send.py:553), F2 MEDIUM (inbox label says "paired phone", :571), F3–F6 LOW
- [ ] BACKLOG F8–F14 (F8 MEDIUM bin/heimdall-inbox-wake:469)
- [ ] Operator: `./release/ship.sh --npm-only` for v2.4.20 (approve passkey promptly)
- [ ] Live trial: `hmd send <doc> --to @madhavan --repo <org/repo>` (dry run first) — never exercised against real gh

## Resume Instructions
Idle. On request: next batch = hmd-send F1+F2 (+LOW) and F8–F14, one coder per disjoint file, one opus review, `bash test/use-cases/run.sh`, push. No full run yet; recommend it before the v2.4.21 release.

## Key Context
- Push gate in this repo = green use-case receipt for HEAD + `heimdall-state mark-clean`; lint findings since push need fix or HMD_LINT_WAIVER.
- gitleaks full-history self-scan blocks push: avoid key/token/secret field names beside high-entropy test values.
- Coder agents hit 50-turn limit often: resume via SendMessage "commit first".

## Project Settings
- Parallelism: max 10, disjoint files; sonnet coders, opus reviewer.
- Test: one suite `bash test/<name>.test.sh`; push gate `bash test/use-cases/run.sh`; release `bash test/run-all.sh`.
- Release: `release/ship.sh --no-npm`, operator `--npm-only`.
- Avoid: .claude/worktrees, /tmp/heimdall-*.
