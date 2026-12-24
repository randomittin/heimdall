# State — 2026-12-24

- **Phase:** idle. v2.4.21 released and live (72d162fa); main level with origin before this checkpoint commit.
- **Done:** installer prerequisites and AI-CLI prompts (7d2eabce, 8b3c2f99, 4803cb3b); doctor-install headless fix (fb5fe98c, 860298f3); 35 red suites fixed; full sweep and use-case suite green at 5ae02605; GitHub release and site deploy. Earlier: `hmd send` (61686b30), agy statusline fix (ef8e7b4a).
- **In progress:** none.
- **What's next:** operator npm publish of v2.4.21; BACKLOG on request (hmd-send F1-F6, install.sh findings, F8-F14, python-salt mismatch, statusline-parity flake).
- **Blockers:** none.
- **Decisions made:** AI-CLI installs are opt-in, default No, agy link only; tests bind python3 to an interpreter that has the needed module and SKIP only when none does; slow suites got measured budgets; the temp-leak gate stays unchanged.
- **Key files changed:** install.sh, bin/heimdall-doctor-install, bin/heimdall-send, bin/lib/vm_gitcheck.py, test/run-all.sh, test/lib/yaml_python.sh, test/lib/python_with.sh, test/install-prereqs.test.sh, docs/INSTALL.md, .planning/BACKLOG.md.
- **Env:** brew python3 is 3.14, pyenv is 3.11; pin PATH to /opt/homebrew/bin for sweeps and releases.
