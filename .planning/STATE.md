# State — 2026-12-28

- **Phase:** releasing: GitHub auto-login pushed on both repos; Android 1.3.0 (21) live on Play internal; `heimdall` `--failed` sweep + broken-manifest-plugins fix in flight.
- **Done:**
  - `heimdall` merged & pushed through `68229eee` (use-case receipt 12/12, 29/29 mutants killed, `stop-lint` 13/13 clean).
  - `heimdall` cold full sweep (`30730b4f`): 597/604 PASS (26,729 assertions, all 597 cached). All 7 reds fixed & green solo (`truth-pass-claims` 16/16, `npm-readme-drift` 1/1, `pair-window-token-optin` 17/17, `compact-window` 483/483, `heimdall-app-relay-push-ws` 73/73, `companion-push-store` 42/42, `no-auto-merge` 9/9); `gitleaks` 0 leaks across 4,960 commits (`a8e5e066`, `7d1e7c39`, `417334aa`).
  - `hmdapp` merged, bumped to `1.3.0` (iOS `15`, Android `21`), `test/run-all.sh` 7/7 clean, `stop-lint` 101/101 clean, pushed (`0ae60523..580967cd`).
  - `hmdapp` Android `1.3.0 (21)` built & uploaded to Google Play `internal` track (`bundle exec fastlane android internal version_code:21`).
  - Cross-repo `pro` review: APPROVE (0 BLOCKER, 0 HIGH; 3 MEDIUM + 5 LOW in `heimdall/.planning/BACKLOG.md`).
  - `relay-deploy` (`68229eee`): canary PASS, production waiting on GitHub environment approval.
- **In progress:**
  - `heimdall` `bash test/run-all.sh --failed` (`task-298`, 63/576 done at 1497s).
  - `coder` (`69681802`) in isolated worktree `heimdall/.claude/worktrees/fix-broken-manifest-plugins` (branch `fix/broken-manifest-plugins`): drop missing `claude-plugins-official` plugins (`devops-toolkit`, `database-toolkit`, `security-scanner`, `api-design`, check `seo`).
- **What's next:**
  1. Wait for `task-298` (`run-all.sh --failed`) and `69681802` (`fix/broken-manifest-plugins`) to finish.
  2. Commit `.planning/` checkpoint files after `task-298` finishes; merge `fix/broken-manifest-plugins` (and push `heimdall` when gate is green).
  3. Operator: approve `relay-deploy` `production` in GitHub Actions; provide `ASC_ISSUER_ID` + key (`CZXH54SPBZ` or `L9THS5BZYH`) for iOS TestFlight `1.3.0 (15)`; run `release/ship.sh --npm-only` after `release/ship.sh --no-npm`.
  4. Implement queued `git init` + `mkdir` in generic root folders (`bin/heimdall-init:78-82`, `bin/heimdall:6299`) once operator confirms folder list + prompt vs silent name.
- **Blockers:** none on code; `relay-deploy` prod approval and iOS `ASC_ISSUER_ID` wait on operator.
- **Decisions made:**
  - `hmdapp` bumped to `1.3.0` (iOS `15`, Android `21`) for GitHub auto-login feature.
  - Gitleaks false positive `f9c3d192`/`c5fd5694` (`PW_TOKEN=""` empty reset) fixed forward (`unset PW_TOKEN; PW_TOKEN=`) + commit-allowlisted in `.gitleaks.toml`.
  - Cold-sweep reds fixed cleanly without weakening TLS or privacy assertions; `_device_failing` dedup fixed in `bin/heimdall-relay-client`.
  - `hmdapp` legacy `test/run-all.sh` ran 7/7 (after `npm ci` in `hmdapp/relay`) to satisfy push gate; `.heimdall/repo-checks.json` also added.
