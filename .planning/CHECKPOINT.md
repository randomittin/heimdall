<!-- heimdall-auto-checkpoint:begin -->
## Auto-checkpoint — 2026-12-28T06:41:40Z

> Written automatically at session end (mechanical, no LLM). Run `/hmd:save`
> for a richer human/LLM-authored handoff — it enriches this same file.

- **Branch:** main
- **HEAD:** 10e9b60b
- **Phase:** unknown
- **Active goal:** none
- **Uncommitted files:** 0

### What must never be lost (the resume contract)
> Graded on the next restart by `heimdall-resume-probe` against the digests in
> `.planning/RESUME-KEY.json`, written at save time — while the knowledge is
> still present. A field that does not survive this write FAILS the save.

- **In progress:** phase=unknown · goal=none · compaction (auto) at 2026-12-28T05:38:53Z session 3deffb8d-18e7-480d-a50e-5acbab24fdda — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-28T05:47:13Z session 3044c028-c603-45f2-a767-4e807afec957 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-28T06:17:58Z session 9544285d-e646-4308-b235-d5d6e197a07d — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-28T06:19:28Z session ac64394c-5bbd-4afe-93b0-00f99f97a8e9 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-28T06:28:05Z session 258e040f-6f51-441e-9a0b-549e9aba269e — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail wentcompaction (auto) at 2026-12-28T06:41:38Z session fd1b3fc8-bcfe-4d6e-95e2-df906113aa71 — checkpoint auto-taken by the PreCompact hook before context was rewritten; if the resumed session feels thin, this is where the detail went · in flight: 0 uncommitted files
- **Gated decisions:** push gate FAILING — nothing may be pushed until it clearsfirst live hmd send to @madhavan (operator, dry run first)npm publish (operator); full cold sweep for the heimdall release (developer's call); first live hmd send to @madhavan (operator)approve relay-deploy production environment in GitHub Actions (canary PASS on 68229eee)iOS TestFlight 1.3.0 (15) needs ASC_ISSUER_ID and key choice (CZXH54SPBZ or L9THS5BZYH)heimdall npm publish (operator runs release/ship.sh --npm-only)git init + mkdir in generic root folders needs confirmation on root list and prompt vs silent naming
- **Held branches:** subagent-Agy-Sidecar-and-Fork-Resume-Coder-coder-6e06a938 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Agy-Sidecar-and-Fork-Resume-Coder-coder-6e06a938)subagent-Claude-Wake-and-Agent-Resume-Coder-coder-c0b58643 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Claude-Wake-and-Agent-Resume-Coder-coder-c0b58643)subagent-Layer-1-and-Claude-Wake-Fix-Coder-coder-16df9fb7 (9 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Layer-1-and-Claude-Wake-Fix-Coder-coder-16df9fb7)subagent-Quota-Detect-and-Recorder-Coder-coder-c929bd84 (2 commit(s) not on main, at /Users/rj/.gemini/antigravity-cli/worktrees/ee18b81e-dd38-4162-b404-b12b5145b7d9/subagent-Quota-Detect-and-Recorder-Coder-coder-c929bd84)worktree-agent-a02e0b61662c89dd2 (1 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a02e0b61662c89dd2)worktree-agent-a21537b121081222d (5 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a21537b121081222d)worktree-agent-a9af528198b7e6a9f (8 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a9af528198b7e6a9f)worktree-agent-af5ad2fe39acaf38e (1 commit(s) not on main, at /Users/rj/Downloads/heimdall/.claude/worktrees/agent-af5ad2fe39acaf38e)perf-app-pair (4 commit(s) not on main)perf-attach (1 commit(s) not on main)perf-mutants (4 commit(s) not on main)perf-shell-heavy (1 commit(s) not on main)perf-view (1 commit(s) not on main)readme-launch (2 commit(s) not on main)worktree-agent-a01812998a16c79bf (2 commit(s) not on main)worktree-agent-a0b3b29e1ead39351 (5 commit(s) not on main)worktree-agent-a3236595ab3b3adbd (1 commit(s) not on main)worktree-agent-a4ddcfc5c10a426d1 (4 commit(s) not on main)worktree-agent-a540397c1f134aa66 (1 commit(s) not on main)worktree-agent-a58aa859c281c70a8 (13 commit(s) not on main)worktree-agent-a5e40bbcd8616400e (6 commit(s) not on main)worktree-agent-a748f2d5d2d8b8d87 (1 commit(s) not on main)worktree-agent-a757edcc7298ab070 (3 commit(s) not on main)worktree-agent-ab644b92c05a00b17 (1 commit(s) not on main)
- **Unpushed:** 27 commit(s) unpushed on main (HEAD 10e9b60b, upstream origin/main)
- **Open warnings:** hmdapp app-side needed: refusal ack must parse detail=='non-increasing-seq' + numeric last; phone register_push loop = 99% of 5,200 acks/day; restart hmd app connect for push-test + WebSocket hmd leg; launch-brief handbacks not yet written to hmdapp/docs.⚠ push gate is RED⚠ 9 worktree(s) flagged dirty or unmerged
- **Refuted claims:** module-consent-waiver's 7 failures were real defects → they were starvation artifacts from my own stray load generators; solo run is 65/0the OmniRoute gateway is wedged at the HTTP layer → it is a webpack DEV server recompiling per request; it answered / with 307 after 141.78sthe 6 sweep reds on f166096a were code regressions → 5 were timing budgets under external load 18-45 (A/B: main faster than fd256c80), 1 was a 30-day reachability exemption that expired on 2026-09-21companion-view zlib size red was a load flake → a real test race: a plain frame in flight answered the wait; fixed 97aa9527temp-dir leaks do not fail a sweep → leaks over 50 MB count as red, even when another program made themthe arming of 2026-12-24 was released by a session in another repository → this session's own auto PreCompact at 14:22:25Z ran the release hook, and no compaction finished

### Worktree ledger — nothing-lost proof (25 of 34 worktree(s) scanned (+9 more not scanned))
> Base ref: `main`. Clean = zero uncommitted files AND HEAD merged into base.

- 16/25 clean, 9 flagged — rescue these before restarting:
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

### This session's edited files (edit-tracker — git log cannot attribute these)
```
[heimdall] edit tracker: 77 files, 102 operations
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-session-ended-answer/relay/test/hmd-ws.spec.ts (2x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-session-ended-answer/relay/src/session.ts (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-session-ended-answer/relay/README.md (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-session-ended-answer/docs/superpowers/specs/2026-12-26-github-auto-login.md (1x) [ok]
  /Users/rj/Downloads/hmdapp/.claude/worktrees/fix-session-ended-answer/src/relay/__tests__/sessionProbe.test.ts (1x) [ok]
  /Users/rj/Downloads/hmdapp/.claude/worktrees/fix-session-ended-answer/src/account/__tests__/sync.test.ts (3x) [ok]
  /Users/rj/Downloads/hmdapp/.claude/worktrees/fix-session-ended-answer/src/relay/sessionProbe.ts (1x) [ok]
  /Users/rj/Downloads/hmdapp/.claude/worktrees/fix-session-ended-answer/src/account/sync.ts (1x) [ok]
  /Users/rj/Downloads/hmdapp/.claude/worktrees/fix-session-ended-answer/scripts/e2e/lib/relay.ts (2x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a600ca2a70ea7d3e7/bin/heimdall-app (2x) [ok]
  /Users/rj/Downloads/hmdapp/.claude/worktrees/fix-session-ended-answer/scripts/e2e/lib/world.ts (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/agent-a600ca2a70ea7d3e7/test/use-cases/journeys/12_sessions_follow_your_github.sh (2x) [ok]
  /Users/rj/Downloads/hmdapp/.claude/worktrees/fix-session-ended-answer/scripts/e2e/account-sync.e2e.ts (1x) [ok]
  /Users/rj/Downloads/hmdapp/.claude/worktrees/agent-afcb5d5efc325a406/src/home/HomeScreen.tsx (1x) [ok]
  /Users/rj/Downloads/hmdapp/.claude/worktrees/agent-afcb5d5efc325a406/src/store/__tests__/pairByAccount.record.test.ts (2x) [ok]
  /Users/rj/Downloads/hmdapp/.claude/worktrees/agent-afcb5d5efc325a406/src/home/__tests__/sessionView.test.ts (1x) [ok]
  /Users/rj/Downloads/hmdapp/.claude/worktrees/agent-afcb5d5efc325a406/src/morning/__tests__/morning.test.ts (2x) [ok]
  /Users/rj/Downloads/hmdapp/.claude/worktrees/agent-afcb5d5efc325a406/src/home/__tests__/statusHeader.test.tsx (2x) [ok]
  /Users/rj/Downloads/hmdapp/.claude/worktrees/agent-afcb5d5efc325a406/app/__tests__/githubFailureQr.journey.test.tsx (2x) [ok]
  /Users/rj/Downloads/hmdapp/.claude/worktrees/agent-afcb5d5efc325a406/src/store/pairing.ts (2x) [ok]
  /Users/rj/Downloads/hmdapp/.claude/worktrees/agent-afcb5d5efc325a406/src/home/sessionView.ts (2x) [ok]
  /Users/rj/Downloads/hmdapp/.claude/worktrees/agent-afcb5d5efc325a406/src/home/statusSummary.ts (2x) [ok]
  /Users/rj/Downloads/hmdapp/.claude/worktrees/agent-afcb5d5efc325a406/app/auth/github.tsx (2x) [ok]
  /Users/rj/Downloads/heimdall/test/account-sync-lib.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.planning/BACKLOG.md (1x) [ok]
  /Users/rj/Downloads/hmdapp/src/account/__tests__/sync.test.ts (1x) [ok]
  /Users/rj/Downloads/hmdapp/src/account/sync.ts (1x) [ok]
  /Users/rj/Downloads/heimdall/bin/heimdall-app (2x) [ok]
  /Users/rj/Downloads/heimdall/.gitleaks.toml (2x) [ok]
  /Users/rj/Downloads/hmdapp/app.json (1x) [ok]
  /Users/rj/Downloads/hmdapp/src/home/statusSummary.ts (1x) [ok]
  /Users/rj/Downloads/hmdapp/src/home/StatusHeader.tsx (1x) [ok]
  /Users/rj/Downloads/hmdapp/src/home/__tests__/statusHeader.test.tsx (1x) [ok]
  /Users/rj/Downloads/hmdapp/src/home/__tests__/homeStatusHeader.test.tsx (3x) [ok]
  /Users/rj/Downloads/hmdapp/src/ask/AskSection.tsx (1x) [ok]
  /Users/rj/Downloads/hmdapp/src/home/HomeScreen.tsx (1x) [ok]
  /Users/rj/Downloads/heimdall/test/no-auto-merge.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/README.md (1x) [ok]
  /Users/rj/Downloads/heimdall/test/heimdall-app-relay-push-ws.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/bin/heimdall-relay-client (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-broken-manifest-plugins/skills.manifest.json (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-broken-manifest-plugins/bin/heimdall (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-broken-manifest-plugins/bin/lib/skills_render_doc.py (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-broken-manifest-plugins/skills/heimdall/references/plugin-autoinstall.md (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-broken-manifest-plugins/test/fixtures/skills-baseline/inputs.json (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-broken-manifest-plugins/test/first-launch-checklist.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-broken-manifest-plugins/test/plugin-install-receipt.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-broken-manifest-plugins/test/skills-autoinstall-doc.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-broken-manifest-plugins/test/skills-doc-render.test.sh (2x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-broken-manifest-plugins/test/skills-cli-install.test.sh (2x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-broken-manifest-plugins/test/skills-manifest-transcription.test.sh (2x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-broken-manifest-plugins/test/skills-baseline-determinism.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-broken-manifest-plugins/test/skills-resolver-parity.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-broken-manifest-plugins/test/skills-resolver-mutants.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-broken-manifest-plugins/test/skills-consent-launcher.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/feat-auto-git-init-new/test/auto-git-init-new.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/feat-auto-git-init-new/bin/heimdall-init (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/feat-auto-git-init-new/bin/heimdall (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-claim-check-hermetic/test/heimdall-claim-check.test.sh (3x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-install-reset-leak/test/install-reset.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-install-lean-profile-leak/test/install-lean-profile.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/feat-prefer-obscura/skills/designmatch/scripts/render-canonical.js (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/feat-prefer-obscura/skills/designmatch/scripts/render-web-candidate.js (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/feat-prefer-obscura/skills/designmatch/scripts/fetch-canonical.js (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/feat-prefer-obscura/skills/designmatch/SKILL.md (2x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/feat-prefer-obscura/commands/designmatch.md (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/feat-prefer-obscura/bin/designmatch (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/feat-prefer-obscura/skills/stacks/nextjs/PACK.md (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/feat-prefer-obscura/agents/test-runner.md (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/feat-prefer-obscura/test/prefer-obscura.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/feat-prefer-obscura/release/runtime-files.txt (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/feat-prefer-obscura/skills/designmatch/scripts/browser.js (2x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-stop-lint-warnings/bin/designmatch (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-stop-lint-warnings/bin/lib/project-dir.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-stop-lint-warnings/test/auto-git-init-new.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-stop-lint-warnings/test/install-reset.test.sh (1x) [ok]
  /Users/rj/Downloads/heimdall/.claude/worktrees/fix-stop-lint-warnings/test/skills-cli-install.test.sh (1x) [ok]
```

### Gate state (push-gate verdict — FAILING)
> RED — do not push until this clears. Detail:
```
GATE FAILED: Tests not passing
GATE FAILED: Lint not clean -- uncovered: 26 lintable file(s) changed since the last push are not covered by the lint receipt (e.g. bin/designmatch, bin/heimdall, bin/heimdall-init) - run: /Users/rj/.heimdall/.agy-plugin/bin/heimdall-stop-lint --since-push
  Fix it and let bin/heimdall-stop-lint re-run, or waive explicitly (logged): HMD_LINT_WAIVER='<reason>' heimdall-state mark-clean
GATE FAILED: Changes pending re-test
GATE FAILED: sweep receipt is STALE — receipt HEAD 417334aa6555464e029afb6292368aebb77fdf3d != current HEAD 10e9b60b3ef196bd9a0d6f8f3aa6ee296ff49872 (commits landed since the sweep ran, including non-hook-owned paths: .planning/CHECKPOINT.md,.planning/STATE.md,.planning/settings.json). Run: bash test/run-all.sh --since-green
GATE FAILED: no use-case journey receipt vouches for HEAD either: STALE: the use-case journey receipt is for 68229eee766e, HEAD is 10e9b60b3ef1 (commits landed since the journeys ran, including paths that are not the hooks' own: .gitleaks.toml, .planning/CHECKPOINT.md, .planning/STATE.md and 42 more). Run: bash test/use-cases/run.sh (a green full run on a clean, committed tree writes /Users/rj/Downloads/heimdall/.heimdall/receipts/use-cases.json, which this gate takes in place of a full sweep; only a release needs the sweep).
Quality gates not met. Push blocked.
```

### Recent commits
- 10e9b60b Merge branch 'feat/prefer-obscura'
- 96fca8a0 journal: [COMMUNICATION] wip: 6 edit-op checkpoint (heimdall-wip)
- 9ec2ca6b feat(designmatch): prefer obscura over Chromium for headless automation
- 2fa8bb23 wip: 6 edit-op checkpoint (heimdall-wip)
- 935c1297 Merge branch 'fix/install-lean-profile-leak'
- 6ef47820 Merge branch 'fix/install-reset-leak'
- 830a6413 Merge branch 'fix/claim-check-hermetic'
- ddd4451f Merge branch 'feat/auto-git-init-new'
- f7341f70 Merge branch 'fix/broken-manifest-plugins'
- af2490df test(lean): prune finished sandboxes in install-lean-profile

### Resume
Runnable, in order:
```bash
cat "/Users/rj/Downloads/heimdall/.planning/CHECKPOINT.md"    # this file, full context
heimdall-state check-quality-gates  # gate must be green before any push
git -C "/Users/rj/Downloads/heimdall" status --porcelain      # confirm nothing changed since this write
```
Then `heimdall` to resume. If a goal is set above, restore it with `/goal <condition>`.
<!-- heimdall-auto-checkpoint:end -->

# Checkpoint — 2026-12-28

## TL;DR
GitHub auto-login is merged, reviewed (APPROVE, 0 BLOCKER/HIGH), verified (e2e 7/7, use-cases 12/12 + 29/29 mutants), and pushed on both repos; Android 1.3.0 (21) is live on Play internal; relay canary passed (prod awaiting approval); `heimdall` `--failed` sweep and `fix/broken-manifest-plugins` are in flight.

## Active Goal
Condition: in hmdapp -- all the sessions with same github ID should be loggedin automatically, synced and shown in the app as working sessions without extra validation -- the extra validation will be there where github signin isn't working -- get it done end to end
Source: manual (user, `/goal`)

On resume, restore with: `/goal <condition>`

## Completed
- [x] `heimdall`: merged `worktree-agent-a600ca2a70ea7d3e7` (`fef577ad`) + `fix/session-ended-answer` (`0e4e84a1`); fixed `account-sync-lib` 503 test (`942f1268`, 35/35); logged 3 MEDIUM + 5 LOW review findings to `.planning/BACKLOG.md` (`87d8b45f`); committed checkpoint (`ccc29106`/`68229eee`).
- [x] `heimdall` push gate: `stop-lint --since-push` 13/13 clean; `bash test/use-cases/run.sh` 12/12 PASS, 29/29 mutants killed (327s); pushed `0295618e..68229eee` to `origin/main` (`release-gate-suites` PASS; `relay-ci` PASS; `relay-deploy` canary PASS, prod waiting approval).
- [x] `heimdall` gitleaks fix: `unset PW_TOKEN; PW_TOKEN=` in `bin/heimdall-app` + commit-allowlisted `f9c3d192` & `c5fd5694` in `.gitleaks.toml` (`08edcb6b`, `a8e5e066`); 4,960 commits scanned, 0 leaks.
- [x] `heimdall` cold full sweep (`30730b4f`): 597/604 PASS (26,729 assertions, all 597 greens cached). Fixed all 7 reds: `README.md` S7 + `packages/runheimdall/README.md` (`truth-pass-claims` 16/16, `npm-readme-drift` 1/1, `pair-window-token-optin` 17/17, `compact-window` 483/483), `test/heimdall-app-relay-push-ws.test.sh` Z10 TLS seam (73/73), `bin/heimdall-relay-client` `_device_failing` dedup (`companion-push-store` 42/42, `7d1e7c39`), `test/no-auto-merge.test.sh` (`9/9`).
- [x] `hmdapp`: merged `worktree-agent-afcb5d5efc325a406` (`f0f3557c`) + `fix/session-ended-answer` (`f4621966`); fixed post-`paired` slot hold clear on `gone` (`feb5da12`, 56/56 jest); bumped `app.json` to `1.3.0` (iOS `15`, Android `21`) + added `.heimdall/repo-checks.json` (`1b7574d6`, `7e9fd50c`, `1473ffc1`); fixed `noTextMarks` + `typeScale` (`580967cd`, 9/9 suites 144/144); `npm ci` in `hmdapp/relay`; `test/run-all.sh` 7/7 `tree_clean=true`; `stop-lint` 101/101 clean; pushed `0ae60523..580967cd` to `origin/main`.
- [x] `hmdapp` Android store release: `bundle exec fastlane android internal version_code:21` succeeded (`BUILD SUCCESSFUL` 28m 48s; uploaded to Google Play `internal` track).
- [x] Cross-repo `pro` review (`6bb10d34`): APPROVE (0 BLOCKER, 0 HIGH, 3 MEDIUM, 5 LOW — all deferred to `heimdall/.planning/BACKLOG.md`).

## In Progress
- [ ] `heimdall` `bash test/run-all.sh --failed` (`task-298`): 63/576 done at 1497s (do NOT edit `heimdall` `main` until done).
- [ ] Broken manifest plugins fix (`coder` `69681802`): isolated worktree `/Users/rj/Downloads/heimdall/.claude/worktrees/fix-broken-manifest-plugins` (branch `fix/broken-manifest-plugins` @ `417334aa`) — dropping missing `claude-plugins-official` entries (`devops-toolkit`, `database-toolkit`, `security-scanner`, `api-design`, checking `seo`).

## Not Started (queued / waiting on operator)
- [ ] `git init` + `mkdir` in generic root folders (`bin/heimdall-init:78-82`, `bin/heimdall:6299`) — waiting on operator to confirm folder list (`~`, `~/Downloads`, `~/Desktop`, `~/Documents`, `/tmp`, `/`) and prompt vs silent `hmd-project-<YYYYMMDD-HHMM>`.
- [ ] Approve `relay-deploy` `production` environment in GitHub Actions (canary already PASS on `68229eee`).
- [ ] iOS TestFlight `1.3.0 (15)`: needs `ASC_ISSUER_ID` + key choice (`CZXH54SPBZ` or `L9THS5BZYH`), then `bundle exec fastlane ios beta build_number:15`.
- [ ] `heimdall` release: after `task-298` is green, merge `fix/broken-manifest-plugins`, push, run `PATH=/opt/homebrew/bin:$PATH ./release/ship.sh --no-npm`; operator runs `--npm-only`.
- [ ] Clean up merged worktrees (`agent-a600ca2a70ea7d3e7`, `fix-session-ended-answer` in both repos, `agent-afcb5d5efc325a406`).

## Resume Instructions
1. Check `task-298` (`bash test/run-all.sh --failed` in `heimdall`) and subagent `69681802` (`fix/broken-manifest-plugins`) completion; do not edit `heimdall` `main` while `task-298` runs.
2. Once `task-298` finishes, commit `.planning/{CHECKPOINT.md,STATE.md}` (skipped during save to avoid mutating `HEAD` mid-sweep), merge `fix/broken-manifest-plugins` when green, run `--failed` only if needed, then push `heimdall` and cut `release/ship.sh --no-npm` (note `npm publish` stays with operator).
3. Ask/act on the 3 operator items above (`git init` roots/naming, `relay-deploy` prod approval, iOS `ASC_ISSUER_ID` + key).

## Key Context
- GitHub auto-login contract is byte-identical across both repos. Relay/GitHub are trusted for auto-claim by design.
- `hmdapp` ships via **fastlane** (`fastlane/Fastfile.{android,ios}`), not `eas`; Android keys/keystore/Keychain are all present locally; iOS keys `AuthKey_CZXH54SPBZ.p8` & `AuthKey_L9THS5BZYH.p8` are in `~/.config/hmdapp/`, `APPLE_TEAM_ID=33L9SYWKG4`.
- `hmdapp` `.planning/metrics.jsonl` gets appended by `gate-pre-commit` after commits (known `BACKLOG.md:17` issue); `git checkout -- .planning/metrics.jsonl` restored cleanliness for the sweep receipt.
- `heimdall` cold sweep passed 597/604; its 4 temp-dir leaks were parallel-phase TIMEOUT kills (all passed solo).
- Untested: real phone, live relay, Linux.

## Project Settings
- Parallelism: max 10, disjoint files; `flash` coders, `pro` reviewer; hierarchical
- Test: `export PATH=/opt/homebrew/bin:$PATH && bash test/<name>.test.sh`; push gate `bash test/use-cases/run.sh`; release `bash test/run-all.sh`
- hmdapp: `export PATH=/opt/homebrew/bin:/Users/rj/.nvm/versions/node/v24.13.0/bin:/Users/rj/.rbenv/shims:$PATH`; `test/run-all.sh`, `bundle exec fastlane android internal version_code:21`, `bundle exec fastlane ios beta build_number:15`
- Lint: `bin/heimdall-stop-lint --since-push --budget 300`
- Release: `release/ship.sh --no-npm`; operator `./release/ship.sh --npm-only`
- Avoid: `.claude/worktrees`, `node_modules`, `dist`, `/tmp/heimdall-*`
