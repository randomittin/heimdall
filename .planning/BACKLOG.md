# BACKLOG

## 2026-10-14: deferred out of hmd 2.4.8

- [ ] ship.sh commits/checks/pushes the site pins in the release step (the operator requires the site committed and pushed in the same step as the release).
- [ ] A full ship publishes npm from the tag export, not the working tree.
- [ ] Narrow the kill guard to commands that could hit hmd's own processes.
- [ ] The push gate still allows (with a warning) a heimdall checkout with no heimdall-state.
- [ ] An aggregate-only relay counter of phone binds per week (no session id, IP or GitHub id), plus a DATA.md and store-privacy update.
- [ ] 496 of 531 suites still use bare mktemp and can leak on kill (adopt test/lib/private-tmp.sh); measured 2026-10-14 as test/*.test.sh files containing mktemp and not private-tmp (the earlier estimate was about 300).
- [ ] The Claude Code security-review pip bootstrap leaks pip-unpack-* dirs (not ours; report upstream).
- [ ] The session-login Keychain save blocks the bind for up to 40 s when the Keychain stalls.
- [ ] Suites still reach `security` under a sandboxed HOME: companion-cc-login-e2e, heimdall-ui-send-on-change, relay-client-enospc-recovery, app-upgrade-paired.
- [ ] `_write_device_record` (bin/heimdall-relay-client) emits an error every 15 s instead of once per outage.
- [ ] The hmdapp INBOX_CONSUMERS needs `wake` (hmdapp's job).
- [ ] The GTM homepage, privacy-page and site-changelog updates listed in docs/GTM-2.4.x.md.
- [ ] A repo that declares checks (`.heimdall/repo-checks.json`) and tracks `.planning/metrics.jsonl` (the rally layout: an hmd-initialised yarn project) cannot keep a clean-tree receipt: hmd keeps appending to the tracked file, so `bin/heimdall-repo-checks run` sees a tracked change before or after the checks (`git status --porcelain --untracked-files=no`, no exemption for hmd-owned paths), records `dirty: true` and the push gate blocks; `test/heimdall-push-gate-per-repo.test.sh` F4 gets a green receipt only by committing the churn first. Decide whether hmd-owned paths count as clean for the receipt, or whether managed repos stop tracking `metrics.jsonl`.
- [ ] The push gate (`bin/heimdall-precheck-bash`, `GP_RE`) does not arm on 11 ways of typing a push found in review, among them `bash --norc -c '...'` (a long option or `-o name` before `-c`), unquoted `eval git push`, a here-string (`bash <<< '...'`), a script piped into a shell (`echo '...' | bash`), process substitution (`bash <(...)`) and a variable as the command word (`$GIT push`), each confirmed unmatched against the matcher on 2026-10-15; only the native pre-push hook (core.hooksPath), where it is wired, gates them. Decide whether to widen the matcher or fail closed on a shell run over non-literal input.
- [ ] 2.5.0 (hmdapp list, hmdapp docs/superpowers/specs/2026-10-15-app-plan-reconcile.md; send after 2.4.8 ships): every item is a new hmd capability over the encrypted relay, none an HTTP endpoint. 1 `verdicts` block behind `verdict-v1`; 2 an allow command behind a new capability plus an audit record (who approved what, from which device); 3 `pause_all`/`resume_all`; 4 relay commands for reattack, start-task, rate-denial; 5 `approval_tier` with a fixed value set; 6 a denied push kind, keeping the two "finished" wordings stable; 7 optional per-device push rate limit for the watch; 8 later, one at a time: spend/budget status, goals, proposals/revert, Night Watch. Also `status-v1` (status block in the state frame).
- [ ] Carry into the 2.5.0 `status-v1`/`verdict-v1` design the review findings on the dropped app-v1 plan (docs/superpowers/plans/2026-10-15-app-v1-control-plane.md): golden fixtures need override points for machine state and a fixed `now`; a new remote switch needs entries in SWITCH_WORDS, the on-message chain and OPEN_SWITCHES/available(); `GATE_SWITCHES` must list a new gate switch; `test/lib/relay_contract_replay.py` must pin a fresh HEIMDALL_HOME; a denial `reason` must not carry free-text counterexamples; relay-diff guards must diff `main...HEAD`; `runhmd_schema` has no oneOf/anyOf.
- [ ] Five prompt-triggered auto-install plugins (`devops-toolkit`, `database-toolkit`, `seo`, `security-scanner`, `api-design`) are not in claude-plugins-official and fail loudly when triggered since 2.4.8 removed the wshobson fallback. Drop them from the trigger list or source them through the 3.1 overlay/consent model.
- [ ] The M0 exit check `git ls-files | grep -E '(^|/)\.heimdall/|heimdall-state\.json'` returns two root `.example` files tracked on purpose; decide whether to relocate them (issue_config.example_path, install-cp-endpoint and public-repo-no-secrets Proof B depend on the path).
- [ ] A fresh install's first Claude Code session starts a detached `heimdall-modules add headroom` (`uv tool install headroom-ai[all]`), measured at 4.47 GB within 150 s of install in a throwaway HOME (found by the install-stranger leak fix, 2026-10-19). Decide whether a fresh install should pull a multi-GB optional module without asking — it collides with the disk floor and the install-transparency stance.
- [ ] Suite closure soundness gaps (bin/lib/suite_closure.py schema 3), bounded only by the cache audit sample, the 7-day cap and cold x.y.0 receipts: a spaced `echo` word is treated as display text, so a function that echoes a path list consumed by `for f in $(fn)` loses those edges; a here-document written to a file with no `#!` is treated as a document; dispatcher functions reached by a computed name are not seen; a dispatcher injected through the environment is not followed. Static closure still re-runs ~500 suites for any edit to a widely sourced bin/lib file; the dynamic-tracing spike (docs/analysis/2026-10-20-dynamic-closure-spike.md) decides whether traced closures replace it.

## Link-safety leftovers (2026-10-20, after the 2.4.9 no-follow batch)
- `heimdall-checkpoint write` still READS `.heimdall/resume-notes.ndjson` through a link (read, not write: discloses a linked file into CHECKPOINT.md).
- `pmr_corpus._alarm` appends, and `purge` deletes, without the no-follow helper.
- Companion UI "save-checkpoint" labels every non-zero `write` exit "incomplete"; exit 4 (refused, unsafe path) needs its own label.
- `HEIMDALL_RELAY_CLIENT_BIN` (test override) lets the environment pick the program that receives the gh token. Same trust level as PATH, so not fixed alone; revisit if the env-trust model changes.
- (LOW, deferred 2026-10-21) Other SessionEnd writers follow links: `bin/heimdall-autocommit:145,148` (`.heimdall/receipts/unproven.log`), `bin/heimdall-reel:69-71,98,123,193,202` (`.planning/reels`), `bin/heimdall-context-sync:229-230,242,249` (reads into `hmd/context`), `bin/heimdall-checkpoint:431` (lists `.heimdall/cases/*` names). Route through `hmd_nofollow_write.py`.
- (2026-10-21) Suite closure schema 4 (835daa4e): heredoc-to-file edges, stripper quote state, file mode in hash, archived-receipt age/salt now fixed. Still open from the line-24 list: spaced echo words, no-shebang heredocs, computed dispatcher names, env-injected dispatcher. Deferred (MEDIUM): tool versions (bash/jq/python3/git) in the salt are read live, so a toolchain upgrade invalidates an archived cache-composed receipt; needs run-all.sh to record them.
- (MEDIUM, deferred 2026-10-21) `bin/lib/hmd_pair_optin.py` honours the test seam `HMD_TEST_CANONICAL_HOME` from the runtime env: a believed stand-in (0600 marker, outside any work tree) receives `off` writes instead of the real `~/.heimdall`. Reads still always consult the real home and its `off` wins. Replace the env seam with in-process injection or a build-time gate.

- [2026-11-12] sentinels/{sanity,security,doc-sync,spec-drift}.sh have no dispatcher after heimdall-watch+spawn deletion (637bcede): wire to a direct runner or delete.
- [2026-11-12] SessionEnd worker logs `heimdall-checkpoint write` rc 5 (deferred: sweep live) as "write failed"; treat rc 5 as deferred in hooks.json worker. `/hmd:save` (LLM path) not sweep-guarded.
- [2026-11-12] bin/heimdall-hooks and bin/lib/hmd_guardrail_enabled.sh still fall back to /tmp/.heimdall when HOME is unset (heimdall-guardrails no longer does, 0abd16dc): drop the fallback (a planted /tmp guardrails-off could switch off recommended guards).
- [2026-11-12] hmd_marketplace_add (first-run marketplace) is not recorded in skills.lock; INV-S6 covers plugin+skill lines only.
- [2026-11-12] discover-skills install of a raw owner/repo not in the manifest: consent gate's suggested lock row likely fails (skills_lock needs --kind); unverified. Also dead sed shim in test/discover-skills-bin-injection.test.sh:97-106.
- [2026-11-12] parallelism-check-bash has no guardrail off switch (T6.1): any check there changes the byte-identity trace in test/heimdall-precheck-bash.test.sh; put the switch inside bin/parallelism-tracker or widen that test's filter.
- [2026-11-12] launch nudge count (T7.1) parses `suggest`'s first line, which includes detected entries, so it says N recommended when some are detected-only (10 vs 9). Add a --json/--tier filter to suggest and count recommended only.

## Deferred findings (2026-11-12)

- [ ] MEDIUM: WORK_DIR defaults to PWD so every install writes PWD/.planning/skills.lock in arbitrary dirs, contradicting install-receipt.sh:107; fix: only record lock inside a git/hmd project (bin/discover-skills:144; review; release after v2.4.10)
- [ ] MEDIUM: no hook sources hmd_guardrail_enabled.sh, so 'hmd guardrails off <id>' reports switched off but has no effect; fix: wire into hooks or say not-yet-enforced (bin/lib/hmd_guardrail_enabled.sh:1; review; release after v2.4.10)
- [ ] LOW: --team mktemp task file (0600) left in /tmp if pane shell never runs the read line; fix: trap cleanup on launcher exit (bin/heimdall:--team; review; release after v2.4.10)
- [ ] LOW: hmd --skills install now captures git clone progress via hmd_skill_install; user sees no progress; fix: stream stderr (bin/heimdall:--skills; review; release after v2.4.10)
- [ ] LOW: checkpoint write exit 5 (deferred for sweep) reported by /hmd:continue as a generic failure; fix: map rc 5 to 'deferred during sweep' (bin/lib/hmd_continue.py:287; review; release after v2.4.10)
- [2026-11-12] skills consent tty menu header shows the manifest repo for a name even when a foreign repo was requested (stderr line names the real repo just before); build the header from the requested repo.
- [2026-11-12] (security review, MEDIUM) consent for a foreign repo under a manifest name: lock row ref/source also name the manifest repo; pass the requested repo to the gate (HMD_SKILLS_CONSENT_REPO) and use it in header + lock row.
- [2026-11-12] suite cache served 0 of 568 on three consecutive --failed runs ("568 changed or new") although only a few files changed between them; find what moves every closure hash (likely a hook-committed tracked file such as .planning/settings.json inside many closures) — the cache is not saving anything right now.
- [2026-11-23] bin/lib/agents_notif_index.pl parses task-notifications from any row (same loose pattern fixed in agents_open_scan.pl, 08515dda); only feeds the statusline count, but should trust harness rows only.
- [2026-11-23] companion_push.scrub leaves `PASSWORD=...` assignments unredacted; align with the redaction rules in agents_open_scan.pl.

## Deferred findings (2026-11-22)

- [ ] MEDIUM: req TTL restarts on every Stop (_HMD_SV_SINCE reset on USR1), so an active user who never idles 300s keeps the launcher running the gate (python+git+cc-selfheal) every 5s for the whole session; fix: anchor TTL at first request, not each poke (bin/lib/hmd_supervise.sh:286; review; release after v2.4.10)

## From 2026-11-22 use-case batch (MEDIUM/LOW)
- use-cases: journey 09 leaves a presence-keeper temp dir; add a presence-off marker in lib.sh `uc_sandbox`.
- use-cases: journey 09 goal-restore/agents-list/selectors and journey 11 printed-once/curl-log checks have no mutant rows.
- use-cases: move journey-local helpers (pty run, fake `claude agents --json`, curl double) into lib.sh once a 2nd journey needs them.
- repo-checks: `run-all` text match also warns on `npm-run-all` (false warning only).
- agent-templates.md Architect/Reviewer/Fixer templates and test-runner.md:40 still silent on use-case journeys; no guard suite pins the use-case wording in agent files.
- docs/split-repos.md Publish step 3 still shows hmd-skills v1.0.0.
- Two stale demo app copies (heimdall-demo-app/, packages/runheimdall/heimdall-demo-app/) hold the old pytest spec.
- hmd-statusline: 2 STALE fixtures (prefix-and-elements, viral-statusline) to rewrite or retire.
- HIGH-watch: Claude Code warns `plugin-agent-setting-deprecated` for hmd's plugin `settings.json` `agent: heimdall` ("will stop applying in a future release"). Move to a user-level `agent` key (backed up by lean T2.5) before it stops applying. Evidence: docs/analysis/2026-11-12-lean-agent-override.md.
- LOW: bin/heimdall-delivery-audit and bin/lib/hmd_plan_verify.py WOULD-BLOCK lines still mirror the sweep-only push gate (decision B accepts a use-case receipt); quality-gates.md and docs/ARCHITECTURE.md same.
- MEDIUM: install.sh leaves tracked bin/edit-tracker.c and bin/parallelism-tracker.c modified in the clone (found by lean T1.4 install baseline).
- LOW: hmd-statusline suite header/fixture copy differ from heimdall's cwd=/ fixture fix (3413b7e4); adopt statusline_sandbox payload rewrite at next pin bump.
- MEDIUM: run-all suite_timeout() needs arms heimdall-push-gate-per-repo=400, heimdall-app=600, app-pair-confirm=450 (solo 175/261/205 s vs 180 default; '# budget:' headers are not read). Salt change → cold sweep; ride the next release batch. Interim: --timeout 600.
- MEDIUM: hmd update dirty-tree guard (bin/heimdall:~3551) still reads an installed clone as dirty: .run-count/.unlock-* untracked, skill-restore/, install.sh chmod +x mode changes on bin/*.c. Fix: --untracked-files=no + ignore mode changes, or a runtime-state ignore list (found 2026-11-22, lean gitignore task).

## From lean-core review (2026-11-22, MEDIUM/LOW)
- MED lean_backup.py:135,58 restore overwrites any ANTHROPIC_BASE_URL/HEADROOM_*/hmd-matching hook, incl. user-owned ones added after the backup; scope to values hmd wrote.
- MED lean_backup.py:453 absent-at-backup files deleted on restore: module state created later is lost silently; warn or skip.
- MED install.sh:1448 failed lean apply on upgrade leaves old sparse patterns over new code; "keeping the full tree" message false; disable sparse on failure.
- MED install.sh:1465 a stopped --reset exits after fetch, skipping registration/hooks until next run.
- LOW hmd --reinstall wipe lands a previously-full user on lean (marker + skills-config deleted).
- LOW lean install omits skills/stacks and nothing writes packs/ yet: stack-pack finds no base packs until `hmd skills install stacks`.
- LOW route guard sees only the installer's env; --reset from another terminal edits settings env a routed session may use (documented).
- LOW docs/conversation-context.md referenced by heimdall/heimdall-lean prompts and SKILL.md no longer exists.
- First-launch checklist: picking a skill in a non-project folder writes <cwd>/.planning/skills.lock.
- MED headroom off --backup-dir copies whole settings.json (may hold tokens) into the lean backup with its own mode; chmod 0600 or copy only the hmd slice.
- [ ] MEDIUM test/no-auto-merge.test.sh fails on main (pre-existing, 8/9): unclassified hits in agents/heimdall-lean.md and skills/heimdall/references/lean-procedures.md:70 (lean-core). Found 2026-11-23.
- [ ] LOW bin/heimdall:5443 still says "Never retry same tier" — reword for the effort ladder (2026-11-23).
- [ ] LOW lean_context_parity counts gitignored untracked files (two empty Sept-21 *.tmp in skills/designmatch/.heimdall/ turned check red); measure tracked+unignored only (2026-11-23).
- [ ] LOW bin/designmatch on a lean install prints no `hmd skills install designmatch` hint (commands/designmatch.md is cut from lean by design) (2026-11-23).
- [ ] MEDIUM evals/benchmark/false-green/PREREG.md Amendment 1 point 5 (hash-locked in PREREG.lock.json) still freezes claude-sonnet-5-5 cache reads at $0.20; fg_agent.py now reads the model_prices table, whose published price is $0.10, and test/false-green-agent-cap.test.sh names that one departure. No Study A row exists yet: append an Amendment 3 recording it, then `bin/lib/fg_lock.py write` (2026-11-25).
- [ ] LOW bin/heimdall-model-resolve:102-105 still says haiku's window is 200K (Haiku 5.5 lists 1M; tier-table.json is fixed). The no-`haiku[1m]` claim holds: no such alias ships in Claude Code 2.1.331 (2026-11-25).
- [ ] LOW bin/heimdall-tier `tier_price` and bin/heimdall-cost-forensics `load_pricing` each read the model_prices rows with their own code; fold both onto bin/lib/hmd_model_prices.py, which heimdall-tokens and fg_agent.py use (2026-11-25).
- [ ] MEDIUM (2026-11-24, security bot) evals/effort-ab/run.py sandbox profile is allow-default + deny file-write: no deny of mach-lookup (launchd/launchservicesd), appleevent-send or process-exec beyond the toolchain, so a child could reach outside via launchctl submit. Reads stay open except SECRET_PATHS: ~/Library/Keychains, ~/.claude, ~/.git-credentials, ~/.pypirc and browser profiles are readable. Fix: deny-default profile (or deny those services + paths), probe `launchctl submit`, eval-scoped API key, egress limited to the API host. Harness is manual-run on committed fixtures only.
- [x] MEDIUM (2.4.12 review; fixed 2026-11-25: any-sign rule plus a parentUuid rewind check, and the stub is now opt-in) bin/lib/hmd_read_dedup.py:71 detected only `compact_boundary`; a rewind or tool-result clearing without that marker leaves the stub claiming content is in context. Mitigated by the re-read valve (a read right after a stub gets full text). Fix: match any *compact* subtype or cleared-content marker (2026-11-24).
- [ ] LOW (2.4.12 review) tier-table model_prices rows and the autoCompactWindow key are not checked against a live source in any test (2026-11-24).
- [ ] LOW footprint --check red on pre-existing main-prompt overage (+826 B: main_prompt 68,211 vs 67,385) and lean-install bytes 15,707,300 vs 15,700,000; no test runs the check. Trim the prompt or re-baseline deliberately (2026-11-24).
- [ ] LOW evals/jev-ultrafast/{run.sh,bench.py} enter the runtime closure through the same bare run.sh name in bin/corpus; add to the closure POLICY like evals/effort-ab (2026-11-24).
- [ ] MEDIUM (2.4.13 review) read outline rows sit inside `file.content`, so Claude Code numbers them 101+ as if file lines; could mislead line-based reasoning. Put the outline in a header the numbering skips, or label rows clearly (2026-11-25).
- [ ] LOW (2.4.13 review) PreCompact `clear --session` also wipes subagents' outline marks; their next whole Read gets the outline again first (2026-11-25).
- [ ] LOW (2.4.13 review) outline mark is evicted by the 256-entry cap and keyed on the path as typed; canonicalize the path (2026-11-25).
- [ ] LOW (2.4.13 review) post-Read hook starts Python on every main-thread Read only to exit; add a shell pre-check on agent_id (2026-11-25).
- LOW (2026-11-25): auto journal commits nest their subject ("journal: [COMMUNICATION] journal: [COMMUNICATION] … chore(release): v2.4.13", 7 such on main after v2.4.13). `bin/heimdall-journal:238` builds `journal: [$type] $subject`; the auto caller passes the last commit subject, which is itself a journal commit. Fix: strip leading `journal: [X] ` prefixes from the subject, and skip journaling a journal commit.
- MEDIUM (2.4.14 review): `release/ship.sh:826` site push of main sends every unpushed local site commit, not only the pin commit — log them or refuse when any besides the pin commit exist.
- LOW (2.4.14 review): ship.sh:818 counts `ahead` vs possibly-stale origin/main (no fetch); compact-window:565 window-created settings.json + cap → final off leaves `{}` not removed; commands/save.md step 6 `git add -A -- .` scoped to cwd (use `:/` + `':!:/.planning/CONTINUE.md'`); commands/continue.md:16 says "skill" for a command; hmd_continue.py:454 paste prompt dropped line length/LINE_CAP.
- MEDIUM (2026-11-25): `test/app-session-revoke-race.test.sh` X2 (live client ends itself on `revoking` login, no signal) failed in the cached 2.4.14 sweep under --jobs 4, passed 18/0 solo. Timing-dependent → count steps not seconds.
- LOW (2.4.15 review): ship.sh:767 foreign-commit check matches pin by subject only (also check author/files); heimdall-journal-hook:115 skips any human commit starting `journal:` (match `journal: \[[A-Za-z]+\] `); relay-client:3520 SHUTDOWN_WAIT_S=2×CONNECT_TIMEOUT_S+5 breaks if shutdown() gains a 3rd net call; save.md:158 `git add -A -- ':/'` stages untracked files repo-wide (gitignore only guard); hmd_read_dedup.py:479 startLine<=0 numbering untested against future Claude Code.
- DONE in 2.4.15 (close): site push safety (ship.sh:818/826), app-session-revoke-race (real relay-client race), journal subject nesting, outline numbering, save.md staging/alias/paste prompt, compact-window `{}` leftover.

- [x] DONE (2.4.16, wait for the zlib frame as the transcript twin does) LOW (2.4.16 sweep): companion-view `size: for a phone that listed z-zlib the same frame goes out zlib-compressed and smaller` failed twice inside the 4-job sweep (parallel + retry), 159/0 solo right after. Likely the `st.phone.state(...)` wait for the resync frame timing out under load (squeezed=None). Fix: count frames/steps instead of a wall-clock wait, or widen the wait in test/lib/view_scenarios.py:546.

- [ ] LOW (2.4.16): disk-floor hook treats a `*.test.sh` path inside heredoc TEXT (e.g. a /hmd:save note naming a suite) as a test run and denies the call. Match only an executed command word, not quoted/heredoc data.

- [x] DONE (2026-11-27: `heimdall-compact-window release-expired` + hooks `compact-now-expiry-prompt` (UserPromptSubmit) and `compact-now-expiry-stop` (Stop); proof `test/compact-window.test.sh` S11; doc `docs/analysis/2026-11-26-save-auto-compact.md`) MEDIUM (2.4.16): compact-now expiry check. An arming was put back only by the PreCompact hook, a SessionStart, the detached 300 s timer or `off`; when the timer died and no session restarted, `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=1` stayed in the project's `.claude/settings.local.json` and every request compacted. Fix: a cheap fail-open hook on UserPromptSubmit and Stop releases an arming whose `expires_at` has passed.
- [x] DONE (2026-11-27) MEDIUM (2.4.16 review): say in save.md step 7 when another session's SessionStart (or the minutes) released the auto-compact arming. Step 7 now gives the person the deadline and what releases it sooner (any session starting or compacting anywhere) before they can lose it, and reads the `status` trigger row by its three states (`expires at` holds; `not armed` or `EXPIRED at` is released, and `set by hmd` alone no longer counts as armed). `heimdall-continue write` prints the same duration, end time and release conditions on the line above the /compact line (hmd_continue.py, from compact-window's own end time). Why wording plus the tool line, not a notice at the release: compact-window deletes the arming's record when it puts it back, so a release after step 7 leaves nothing to read, and a signal at the next prompt needs a UserPromptSubmit hook (hooks.json: the expiry-check item). Pinned by test/hmd-continue.test.sh 3r2, 3s2-3s4, 3z2.

- [ ] LOW (2.4.17): release/lean-budget.json + lean-install-budget.json red on 9/48 metrics (hooks_total 63 vs ceiling 59); no gate enforces. Raise ceilings deliberately or cut hooks.
- [ ] LOW (2.4.17): rc_flatten joins record fields with no separator on macOS BSD sed → 'Held branches' runs together in CHECKPOINT.md.
- [ ] LOW (2.4.17): precompact checkpoint still >8 s under load avg ~100+; open-agents probe (4 s cap) is the critical-path floor.
- [ ] MEDIUM (2.4.17 review): compact-window `undo` does not recheck expiry (release-expired) or arm_id (watch timer) after reload → a re-arm landing between list and undo is released early. Pass expired_by/arm_id into undo; no-op unless still matching.
- [ ] MEDIUM (2.4.17 review): heimdall-checkpoint `_probe_gate` 3 s cap now runs alongside 8 git jobs → gate field reads NOT-EVALUATED under load. Start it after `_scan_worktrees` or give it its own cap.
- [ ] LOW (2.4.17 review): corrupt `*.compact-now.state.json` passes the hook ls fast-path → python launch every prompt/turn end, never cleared. Drop unparseable records.
- [ ] LOW (2.4.17 review): heimdall-checkpoint `_scratch_close` does not kill background probe pids → probes outlive a killed writer; rm -rf can race a `.part` write. Track pids, kill in trap; chain any prior EXIT trap.

## 2026-12-03 — agy quota auto-continue review leftovers (LOW)
- agy-hook PreInvocation: run secret-filter before quota step
- agy-hook PostToolUse: validate branch string
- session-fork: bound foreign-pid poll
- quota-resume test 12f: 3s wall-clock alarm (flake risk)
- LOW (2026-12-04, worktree-trust): hmd_worktree_trust git wrapper neutralises core.fsmonitor/hooksPath but not filter.<x>.clean/smudge or diff.external from worktree-private config; add `-c` overrides or `--no-filters` where possible.
- MEDIUM (2026-12-04, quota false-positive follow-up): agy-hook `_update_agy_subagent_post` (~l.1767) and Tier 1 string-`error` match in hooks/heimdall-429-detect.sh still text-match; no recency check on a recovered error inside last 40 lines.

## Deferred findings (2026-12-04)

- [ ] MEDIUM: heimdall-statusline-agy normalizes agy .quota into rate_limits.five_hour and base statusline persists it to GLOBAL ~/.heimdall/rate-limits.json, cross-contaminating Claude statusline/session-usage/429 fallbacks. Fix: export HEIMDALL_RATE_LIMIT_STATE to an agy-specific path in the wrapper (bin/heimdall-statusline-agy:153; review; release after v2.4.18)
- [ ] MEDIUM: QUOTA-STOP wake has no staleness bound (only reset-stopped<=max_wait); a stale or repo-committed .planning/QUOTA-STOP.json (not gitignored in client repos) with status=waiting fires an autonomous wake any later time. Fix: also require now-reset<=max_wait; gitignore QUOTA-STOP.json/.lock (bin/heimdall-agy-sidecar:739; review; release after v2.4.18)
- [ ] MEDIUM: QUOTA-STOP.json fields (branch, uncommitted_files, reset_local) injected unsanitized into Claude additionalContext; a repo-supplied file becomes prompt injection labelled [heimdall]. Fix: _safe_token/_sanitize_text as inbox-wake/agy-hook do (bin/heimdall-inbox-deliver:1475; review; release after v2.4.18)
- [ ] LOW: _is_agy_quota_text matches bare 429/quota anywhere (request ids, prose) so error stops get mislabelled interrupted_quota. Fix: reuse quota_stop.classify or word-bounded anchors (bin/heimdall-agy-hook:1203; review; release after v2.4.18)
- [ ] LOW: agy preserve commit lacks hmd Co-Authored-By trailer (core.hooksPath neutralised so prepare-commit-msg never runs), unlike watchdog. Fix: add -m trailer (bin/heimdall-agy-hook:2130; review; release after v2.4.18)
- [ ] LOW: /hmd:resume skill falls back to PLUGIN_ROOT=. and runs ./bin/lib/hmd_agy_context.py from the user workspace when stage missing. Fix: print an error instead of cwd fallback (bin/heimdall-render-agy:406; review; release after v2.4.18)
- [ ] LOW: Claude inbox-wake claims QUOTA-STOP regardless of backend (agy-recorded stop can wake a Claude pane); sidecar filters backend, claim-wake does not. Fix: check backend in claim-wake (bin/heimdall-inbox-wake:577; review; release after v2.4.18)
- [ ] LOW: safe_read_json refuses any symlinked ancestor except /tmp,/var,/etc: repos under symlinked dirs silently lose quota auto-continue. Fix: realpath repo at entry or log the refusal (bin/lib/quota_stop.py:163; review; release after v2.4.18)
- [ ] LOW: agy-error branch accepts a top-level error dict with code 429 on ANY record type (e.g. tool step hitting a website 429) as a genuine stop. Fix: restrict to ERROR_MESSAGE/untyped records (bin/lib/quota_stop.py:742; review; release after v2.4.18)
- MEDIUM (2026-12-04, F1 follow-up): agy quota error with no parseable reset time no longer recorded (rate-limits.json lacks source/backend stamp); stamp writer-side `source` in rate-limits.json, and vet `hooks/heimdall-429-detect.sh:617 --from-rate-limits` the same way.

## Deferred findings (2026-12-05)

- [ ] MEDIUM: agy Stop scan (last_stop_record, last 40 lines) has no recovery/freshness rule; new unresolved branch (2271) now records a recovered no-reset 429 as a waiting QUOTA-STOP.json (proved: ERROR_MESSAGE then PLANNER_RESPONSE DONE -> kind quota). Fix: use quota_stop.last_unrecovered_stop in _inspect_stop_signal (bin/heimdall-agy-hook:2066; review; release after v2.4.19)
- [ ] MEDIUM: scan_exec_key refuses legit repos: local alias.*, lfs filter, npm merge driver, diff textconv, credential.helper, any submodule gitlink -> watchdog/agy preserve and agent-resume brief refused; docstring 'refuses nothing legitimate' is false. Fix: narrow to keys the vetted commands run (filter/fsmonitor/hooks), drop gitlink refusal given --ignore-submodules + submodule.recurse=false (bin/lib/hmd_worktree_trust.py:127; review; release after v2.4.19)
- [ ] MEDIUM: quote_subagent drops subagent prompt/description from agy re-initiation plan and wake prompt (agy-hook:1446, sidecar:578): invoke_subagent fallback no longer knows the task; QUOTA_TOKEN_RE drops workspace paths with spaces -> workspace=inherit (wrong dir). Registry is HEIMDALL_HOME-owned, not checkout-supplied: quote a sanitized bounded prompt (bin/lib/quota_stop.py:446; review; release after v2.4.19)
- [x] LOW: Tier 1 now requires python3 (was jq-only): no python3 -> no 429 mark from Tier 1. FIXED: jq-only Tier 1 path when python3/quota_stop.py absent (python3 stays preferred; no recovery rule in jq path); case 14b in test/heimdall-429-detect.test.sh, 134544e6 (hooks/heimdall-429-detect.sh)
- [ ] LOW: _is_agy_quota_text misses camel-case ResourceExhausted without 429 (gRPC 'code = ResourceExhausted'); inconsistent with quota_stop _RATE_LIMIT_TEXT_RE RESOURCE_?EXHAUSTED (bin/heimdall-agy-hook:1223; review; release after v2.4.19)
- [ ] LOW: QUOTA_RESET_RE rejects agy-hook's own ISO reset_local with fraction/offset (agy-hook:1303) -> wake text says 'reset: now' (bin/lib/quota_stop.py:411; review; release after v2.4.19)
- [ ] LOW: EXEC_KEY misses trailer.<token>.command (deprecated alias of .cmd) (bin/lib/hmd_worktree_trust.py:47; review; release after v2.4.19)
