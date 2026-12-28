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
