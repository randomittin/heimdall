# State — 2026-12-19

- **Phase:** idle — `hmd send` shipped to origin main (61686b30); v2.4.20 npm publish waits on operator
- **Done:**
  - agy statusline killed-fix: per-workspace cache + detached single-flight render (ef8e7b4a, rewritten from 53277ea1 to drop a gitleaks-flagged test canary key name); pushed 58445ee3.
  - `hmd send` cross-repo doc handoff by GitHub ID: spec 221959a9 (docs/superpowers/specs/2026-12-17-hmd-send-handoff-design.md); impl f6e3492d..0b412196 (bin/heimdall-send, bin/lib/hmd_send.py, SessionStart inbox-sync hook, dispatcher, runtime-files); security fixes 1c3a9d68 (default_repo owner must match origin) + e7480495 (untrusted framing, title only for allowlisted sender); review APPROVE, F1–F6 → BACKLOG (ee434bbb); use-case gate green at 61686b30; pushed.
  - Settings constraint lifted for this feature (544ff3b0, operator-approved).
- **In progress:** none.
- **What's next:** BACKLOG hmd-send F1–F6 (F1/F2 MEDIUM) + F8–F14; operator npm publish v2.4.20; full sweep before next release (v2.4.21).
- **Blockers:** none. Disk now ~35 GB free.
- **Decisions made:** transport = GitHub issue (PR >60 KB), not hmd relay; inbox-sync injects author+url only, title only for allowlisted senders; committed peers.json default_repo must share origin owner; lint waived for 9 shellcheck SC2034/SC2016 false positives in test/hmd-send.test.sh (vars used in eval check strings).
- **Key files changed:** bin/heimdall-send, bin/lib/hmd_send.py, bin/heimdall, hooks/hooks.json, hooks/hooks.metadata.json, release/runtime-files.txt, test/hmd-send.test.sh, test/agy-statusline-cache.test.sh, .planning/BACKLOG.md, .planning/settings.json.
- **Env:** brew python3 is now 3.14; installed `python-cryptography` (use-case journeys need it).
