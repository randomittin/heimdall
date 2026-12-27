# State — 2026-12-28

- **Phase:** executing: GitHub auto-login across relay, laptop and app (hmdapp goal).
- **Done (local, unpushed):** heimdall 0dd9ee24, 7f179ba7, d55160fa, f38e227e, 1c119e18, fea1b41f; hmdapp eef10f7d, 58067f1b, 6669c9a6, bf632599, 852fe3b5, 1683dd02, e4b464db, 1a0edb50, 769985a8.
- **In progress:** L3 supervisor (a9f70676 + uncommitted), A3 app gaps (421d6b43 + uncommitted), E2E reconnect delay (not started). All three agents stopped on the usage limit.
- **What's next:** resume agents, merge, three-piece test, one opus review, use-case run, push (deploys the relay), app builds, heimdall release.
- **Blockers:** none.
- **Decisions made:** no extra validation when GitHub sign-in works, so the relay is trusted for auto-claim; QR/code only as fallback; a live hand pairing is never replaced; journey 12 must be cheap because it gates every push.
- **Key files changed:** bin/heimdall-app, bin/heimdall-relay-client, bin/lib/hmd_account_sync.py, bin/lib/hmd_pair_optin.py, relay/src/**, sentinels/hmd-ui.py; hmdapp src/account/**, src/store/pairing.ts, src/home/**, app/**, scripts/e2e/**.
- **Env:** brew python3 is 3.14, pyenv is 3.11; pin PATH to /opt/homebrew/bin for sweeps, pushes and releases.
