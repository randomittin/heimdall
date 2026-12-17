# State — 2026-12-17

- **Phase:** idle — agy statusline fix merged on main (`53277ea1`), NOT pushed (5 commits ahead of origin).
- **Done:**
  - v2.4.20 released (tag + GitHub Release); npm publish attempt failed E404 (web-auth session expired before passkey approval) — nothing published.
  - agy statusline "signal: killed" fix `53277ea1`: `bin/heimdall-statusline-agy` answers from per-workspace cache + detached single-flight refresh; register writes timeoutMs 10000 (upgrades hmd-owned 3000). New `test/agy-statusline-cache.test.sh` 23/0. Live wrapper hot-swapped into `~/.heimdall/.agy-plugin/bin` (warm tick 0.09–0.18 s).
  - Reaped 20 merged worktrees.
- **In progress:** none.
- **Next:** publish main to origin once `bash test/use-cases/run.sh` is green — blocked by disk floor (9.9% < 10%; ~21 GiB free / 90% used). Operator has not picked A (mac-deep-clean) / B (HMD_MIN_FREE_PCT=8 one run) / C (leave unpushed).
- **Blockers:** disk floor; npm publish v2.4.20 = operator (`release/ship.sh --npm-only`, approve passkey promptly).
- **Decisions:** live agy settings timeoutMs bump was overwritten by running agy (it rewrites its in-memory settings) — cache wrapper makes 3000 ms sufficient anyway.
- **Key files:** `bin/heimdall-statusline-agy`, `bin/heimdall-statusline-register-agy`, `test/agy-statusline-cache.test.sh`, `test/agy-harness.test.sh`.
- **Open:** `test/agy-harness.test.sh` 97/2 under load 160–180: "live user settings modified" (running agy rewrote ~/.gemini settings mid-test) + "SessionStart did not record app session file" (0.3 s sleep race) — judged env, not regressions; unconfirmed.
