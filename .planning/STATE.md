# State — 2026-12-25

- **Phase:** executing: make `/hmd:save` compact by itself (first live test at this save).
- **Done:** v2.4.21 on npm; 67a60889, c739153e (save carries on, scoped release), 65c865da (python3 mismatch named), 06a89f06 (gate fails closed on a dead verifier), fd6358f0 (lint); all pushed at c52f2de8.
- **In progress:** root cause of the arming being released before a compaction finishes: this session's own PreCompact hook releases it (see CHECKPOINT.md).
- **What's next:** fix the release point, correct the analysis doc, use-case run, push. BACKLOG on request.
- **Blockers:** none.
- **Decisions made:** gate changes only the diagnosis of a python3 mismatch, never the verdict; lint findings are fixed, not waived; the tested commit is the one pushed.
- **Key files changed:** bin/heimdall-compact-window, bin/lib/hmd_continue.py, hooks/hooks.json, commands/save.md, bin/heimdall-state, bin/lib/suite_closure.py, release/ship.sh, test/run-all.sh.
- **Env:** brew python3 is 3.14, pyenv is 3.11; pin PATH to /opt/homebrew/bin for sweeps, pushes and releases.
