# State — 2026-12-06

- **Phase:** idle — v2.4.20 released (98ffbaf8, tag v2.4.20, --no-npm; site 3779e3e); remaining-backlog batch F2–F7 + gaps shipped; npm publish waits on operator; next = BACKLOG F8–F14
- **Done:**
  - Older Claude session/checkpoint/memory context loader (`hmd_agy_context.py`) + merged `feat/agy-harness` → `main` + pushed (`d8123e17`).
  - `dashboards-e2e` PTY hang fix (`fba22260`: skip backend chooser on `app|dash|ui`), green sweep (`e0b2d098`, `560/560` pass, `24514` assertions, `36` cached), and `v2.4.18` release (`e551509e`, GitHub Release + `heimdall-site` `561d298`, `--no-npm`).
  - Antigravity executor + `/resume` + 5h statusline fixes (`e9caa0f8`): mapped Claude tool names to valid `oneharness` tools in `bin/heimdall-render-agy`, raised `SessionStart`/`PreInvocation` timeouts (`60s`/`30s`), added `PreInvocation` context fallback + `--list-sessions`/`--session` + `/hmd:resume` skill, and added vendor-safe `bin/heimdall-statusline-agy` normalizing `agy` `.quota` (and unexpired `rate-limits.json`) → `5h`.
- **In progress:** none (tree clean on `main`, `~/.heimdall/.agy-plugin` re-staged).
- **What's next:**
  - Operator runs `agy` in `~/Downloads/fret` (`hmd via agy`) to verify live tool execution, `/hmd:resume`, `PreInvocation` fallback, and `5h` statusline.
  - Operator runs `./release/ship.sh --npm-only` for `v2.4.18` (or runs `bash test/run-all.sh --failed --jobs 3 --timeout 300` then `./release/ship.sh` to cut `v2.4.19` with `e9caa0f8`).
- **Blockers:** none locally; interactive TTY needed for WebAuthn npm publish; `agy` native TUI `/resume` modal reads only internal protobuf conversation DBs (cross-session Claude loading uses `/hmd:resume`, `hmd via agy --resume --list|<id>`, and `PreInvocation` fallback).
- **Decisions made:**
  - Map `agents/*.md` `tools:` inside `bin/heimdall-render-agy` instead of mutating Claude `agents/*.md` sources.
  - Wrap `bin/heimdall-statusline` externally via `bin/heimdall-statusline-agy` instead of editing `bin/heimdall-statusline` or `sentinels/hmd-statusline.py`, preserving 37-file `vendor/hmd-statusline@v1.0.1` parity.
  - Stage `/hmd:resume` skill in `bin/heimdall-render-agy` `stage_plugin_bundle` to avoid breaking `test/lean-context-parity.test.sh`'s committed baseline.
- **Key files changed:** `bin/heimdall-render-agy`, `hooks.json`, `bin/heimdall-agy-hook`, `bin/lib/hmd_agy_context.py`, `bin/heimdall`, `bin/heimdall-statusline-agy`, `bin/heimdall-statusline-register-agy`, `release/runtime-files.txt`, `test/agy-harness.test.sh`, `test/run-all.sh`.
