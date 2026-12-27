# State — 2026-12-28

- **Phase:** executing: GitHub auto-login across relay, laptop and app. Handed over to agy by the operator; no Claude agent is running.
- **Done (local mains, unpushed):** relay, laptop library and client, app wire layer, sync engine and first screens; three-piece test 7/7 before the open work below.
- **In progress:** supervisor (heimdall worktree-agent-a600ca2a70ea7d3e7 @ a85514a2, WIP), app screens (hmdapp worktree-agent-afcb5d5efc325a406 @ 622c0d90, WIP), reconnect delay (not started).
- **What's next:** finish those, merge, `bash scripts/e2e/account-sync.sh` in hmdapp, one review of both repos, use-case run, push (deploys the relay to production), app and heimdall releases. Detail in CHECKPOINT.md.
- **Blockers:** none. The push gate is red until the use-case run is green on the merged tree.
- **Decisions made:** relay and GitHub are trusted for auto-claim; a live hand pairing is never replaced; code or QR only where GitHub sign-in fails.
- **Not tested:** real phone, live relay, Linux, journey 12 to completion.
