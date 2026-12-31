#!/usr/bin/env bash
# What hmd writes by itself below <repo>/.heimdall and <repo>/.planning, and to the two files it keeps at the top of a
# repository (.gitignore, heimdall-state.json), never leaves the repository through a link: the file, a parent directory
# and the temp name included. HMD_ROOT points the same scenarios at another tree.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed
ROOT="${HMD_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export HOME="$T/home" HEIMDALL_HOME="$T/home/.heimdall" GIT_CONFIG_NOSYSTEM=1 HEIMDALL_FORCE_VISIBILITY=public
export PATH="$T/stubs:$PATH" HMD_AUTO_TEAM_DISABLE=1
unset CLAUDE_PLUGIN_ROOT CLAUDE_PROJECT_DIR HEIMDALL_PLANNING_DIR HEIMDALL_TEAM_DIR
umask 022
export HEIMDALL_NO_AUTOUPDATE=1 HEIMDALL_NO_CLEANUP=1 HMD_PAIR_WINDOW=0 HMD_ROSTER_NO_GITHUB=1
unset HEIMDALL_PRESENCE_DIR HMD_ACTIVITY_STAMP HMD_ROSTER_CACHE_DIR
mkdir -p "$HOME/.heimdall" "$T/stubs"
: > "$HOME/.heimdall/presence-off"      # no commit and no session start below leaves a presence process behind or reaches for the network
for n in gh curl claude; do printf '#!/bin/sh\nexit 1\n' > "$T/stubs/$n"; chmod +x "$T/stubs/$n"; done
printf '[user]\n\tname = t\n\temail = t@example.invalid\n' > "$HOME/.gitconfig"
# shellcheck source=test/lib/trust-repo.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/trust-repo.sh"
FAIL=0 PASS=0
ok() { if eval "$2"; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1"; fi; }

# a fresh hostile repository: $1 = "files" (every name hmd writes is a link to a file outside), "dirs" (.heimdall, .planning and evals are links to folders
# outside) or "below" (they are real folders, and folders inside them are links)
new_repo() {
  R="$T/repo-$1-$2" O="$T/out-$1-$2"; mkdir -p "$R" "$O"; git -C "$R" init -q; echo x > "$R/a.txt"
  git -C "$R" add -A; git -C "$R" commit -qm init
  if [ "$1" = dirs ]; then
    mkdir -p "$O/heimdall/app/push-spool" "$O/planning/ledger/claims" "$O/evals"; ln -s "$O/heimdall" "$R/.heimdall"; ln -s "$O/planning" "$R/.planning"; ln -s "$O/evals" "$R/evals"
  elif [ "$1" = below ]; then
    mkdir -p "$O/corpus" "$R/.heimdall" "$R/.planning" "$R/evals"; ln -s "$O/corpus" "$R/evals/corpus"
    local d; for d in .heimdall/receipts .heimdall/ui .heimdall/issues .heimdall/attestations .heimdall/app/push-spool .planning/journal .planning/dream .planning/ledger/claims; do
      mkdir -p "$O/${d#*/}" "$(dirname "$R/$d")"; ln -s "$O/${d#*/}" "$R/$d"
    done
  else
    mkdir -p "$R/.heimdall/receipts" "$R/.heimdall/ui/panels" "$R/.heimdall/ui/dashboards" "$R/.heimdall/issues/pr-bodies" "$R/.heimdall/attestations" "$R/.heimdall/app" "$R/.planning/journal" "$R/.planning/dream" "$R/.planning/ledger/claims"
    echo '{"haid":"gone","heartbeat":"2020-01-01T00:00:00Z","ttl_minutes":1}' > "$R/.planning/ledger/claims/gone.json"
    local i=0 p
    for p in .heimdall/team.json .heimdall/receipts/unproven.log .heimdall/.live-slugs-cache .heimdall/ui/stop-request.json \
             .heimdall/verdict.json .heimdall/gate-metric-state.json .heimdall/receipts/beats.log .heimdall/statusline-latest.txt \
             .heimdall/.activity-stamp .heimdall/presence.json .heimdall/.repo-roster-refresh.lock .heimdall/probe.ndjson \
             .heimdall/last-run-usage.json .heimdall/context.json .heimdall/context.json.tmp .heimdall/attestations/fixed.json \
             .heimdall/.context-sync-stamp .heimdall/statusline.json .heimdall/ui/asks.json .heimdall/ui/panels/p1.json \
             .heimdall/ui/dashboards/.lock .heimdall/ui/dashboards/rev .heimdall/issues/queue.json .heimdall/issues/queue.json.tmp \
             .heimdall/issues/pr-bodies/i1.md .heimdall/issues/pr-bodies/i1.md.tmp .planning/dream/2020-01-02.md \
             .heimdall/app/relay-events.jsonl .planning/ledger/decisions.md \
             .planning/metrics.jsonl .planning/settings.json .planning/detected-stack.json .planning/CHECKPOINT.md \
             "$(cd "$R" && "$ROOT/bin/heimdall-journal" path | sed "s|^.*/\(\.planning/\)|\1|")"; do
      i=$((i+1)); printf 'ORIGINAL\n' > "$O/s$i"; touch -t 202001010000 "$O/s$i"; ln -s "$O/s$i" "$R/$p"   # old, as a person's files are: a stamp or a lock of that age is renewed
    done
  fi
  own_files
}
own_files() {  # every folder outside holds a file of the person's own
  find "$O" -type d | while IFS= read -r d; do printf 'ORIGINAL\n' > "$d/s0.json"; done; HAD="$(find "$O" -type f -exec cat {} +)"
}
untouched() {  # nothing outside changed, its permissions included, nothing is gone and nothing new appeared there
  [ "$(find "$O" -type f -name 's[0-9]*' -exec cat {} +)" = "$HAD" ] || { echo "  changed or gone below $O: $(find "$O" -type f -name 's[0-9]*' -exec grep -Lx ORIGINAL {} + | tr '\n' ' ')"; return 1; }
  [ -z "$(find "$O" ! -type d ! -name 's[0-9]*' 2>/dev/null)" ] || { find "$O" ! -type d ! -name 's[0-9]*' | sed 's/^/  created: /'; return 1; }
  [ -z "$(find "$O" \( -type d ! -perm 755 \) -o \( -type f ! -perm 644 \))" ] || { echo "  permissions changed: $(find "$O" \( -type d ! -perm 755 \) -o \( -type f ! -perm 644 \) | head -3 | tr '\n' ' ')"; return 1; }
}
PY_STOP='import sys; sys.path.insert(0, sys.argv[1]); import companion_ui_controls as c
for f in (lambda: c.set_enabled(sys.argv[2], False), lambda: c._write_stop(sys.argv[2], {"ts": 1}), lambda: c.consume_stop_request(sys.argv[2])):
    try: f()
    except OSError: pass'
scenario() {  # $1 = writer name, rest = the command, run inside the repository
  local name="$1"; shift
  for kind in ${KINDS:-files dirs below}; do
    new_repo "$kind" "$name"
    (cd "$R" && "$@") >/dev/null 2>&1 </dev/null
    ok "$name ($kind are links)" 'untouched'
  done
}
export HMD_HAID=tester
scenario team-new      "$ROOT/bin/heimdall-team" new --force
scenario team-auto     "$ROOT/bin/heimdall-team" auto
scenario journal       "$ROOT/bin/heimdall-journal" add COMMUNICATION s --body b --by tester
scenario metric        "$ROOT/bin/heimdall-metric" --repo . task --model sonnet --type code
autocommit() { # an edit of the session, committed by hmd itself: only with the person's yes
  trust_repo "$PWD"; export TMPDIR="$T" SESSION_ID=links; unset CLAUDE_CODE_SESSION_ID CLAUDE_SESSION_ID
  echo y > b.txt; "$ROOT/bin/edit-tracker" log Write "$PWD/b.txt"; "$ROOT/bin/heimdall-autocommit" t; git log -1 --format=%s > "$T/last-$kind"
}
scenario autocommit    autocommit
ok "autocommit did commit" 'grep -q "^heimdall: t (1 files)" "$T/last-files" && grep -q "^heimdall: t (1 files)" "$T/last-below"'
scenario ai-select     "$ROOT/bin/heimdall-ai-select" select claude .
scenario agents-cache  "$ROOT/bin/heimdall-agents" list
scenario reel          "$ROOT/bin/heimdall-reel" record . --name fixed
scenario reminder      bash -c 'echo "{\"session_id\":\"s1\",\"stop_hook_active\":false}" | CLAUDE_PROJECT_DIR="$PWD" bash "$0"' "$ROOT/hooks/heimdall-metric-reminder.sh"
scenario tracker       bash -c '"$0" init; "$0" check Read; "$0" grade' "$ROOT/bin/parallelism-tracker"
scenario ui-controls   python3 -I -c "$PY_STOP" "$ROOT/bin/lib" .
# commits through the git hooks hmd init installs: a gated one, and one with HMD_SKIP=1
COMMITS='"$0/bin/heimdall-init"; echo y > b.txt; git add b.txt; git commit -qm b; echo z > c.txt; git add c.txt; HMD_SKIP=1 git commit -qm c'
scenario commits       bash -c "$COMMITS" "$ROOT"
scenario capture       bash -c 'echo "{\"gate_id\":\"demo\",\"status\":\"fail\"}" | "$0"' "$ROOT/bin/corpus-capture"
scenario autopilot     python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import maintain_loop as m; m.append_checkpoint(".planning", "BLOCK")' "$ROOT/bin/lib"
AGY_START='printf "{\"conversationId\":\"c1\",\"cwd\":\"%s\",\"source\":\"startup\"}" "$PWD" | "$0" SessionStart'
scenario agy-start     env HEIMDALL_NO_STATUSLINE=1 bash -c "$AGY_START" "$ROOT/bin/heimdall-agy-hook"
KINDS=files scenario agy-hud bash -c "$AGY_START" "$ROOT/bin/heimdall-agy-hook"
# what the edit hook stamps, the caches behind the status line (the refresh it starts is waited for), and the log of the resume probe where no hmd folder is named
PY_ROSTER='import os, sys; sys.path.insert(0, sys.argv[1]); import repo_roster as r
if r._spawn_refresh(".", r.git_window_days(), None): os.wait()
r.refresh("."); r.build(".", blocking=True)'
scenario activity      "$ROOT/bin/heimdall-presence" activity
scenario presence-off  env HEIMDALL_CP_URL=http://127.0.0.1:9 "$ROOT/bin/heimdall-presence" off
scenario roster        python3 -I -c "$PY_ROSTER" "$ROOT/bin/lib"
scenario resume-probe  env -u HEIMDALL_HOME "$ROOT/bin/heimdall-resume-probe" run --repo .

# the launcher: the usage record of a run (and CLAUDE.md, below), and the map of the project it makes before it starts
LAUNCH='HEIMDALL_LIB_ONLY=1; . "$0"; set +e; WORK_DIR="$PWD"; ensure_project_claude_md; capture_and_emit_usage m -p x'
scenario launcher      bash -c "$LAUNCH" "$ROOT/bin/heimdall"
scenario orient        env -u HEIMDALL_HOME "$ROOT/bin/heimdall-comprehend" comprehend .

# hooks and sentinels, and what a session starts beside itself
scenario context-sync  bash -c 'pwd -P >> "$HEIMDALL_HOME/context-sync.consent"; "$0" sync' "$ROOT/bin/heimdall-context-sync"
scenario pressure      "$ROOT/bin/heimdall-pressure" --repo . record --kind overloaded_error
scenario gate-event    "$ROOT/sentinels/hmd-gate-event.sh" pass demo 1 1
scenario doctor        "$ROOT/bin/heimdall-presence-doctor" --status
# the Control UI's stores, and what the unattended loops leave: the morning report, the issue queue with its briefs, the proof of a fix
PY_UI='import sys; sys.path.insert(0, sys.argv[1])
import companion_dashboards as d, companion_quick_ask as q, companion_ui_panels as p, companion_ui_decisions as a, dashboard_alerts as al
PANEL = {"id": "p1", "title": "t", "type": "number", "data": {"value": 1}, "updated_at": 1}
def lock():
    with d._locked("."): d._touch(".")
def alert():
    with al._alock(d._alert_kit(), "."): al._save(d._alert_kit(), ".", {})
for f in (lock, alert, lambda: q._save_stamps(".", [1]), lambda: p.write_panel(".", "p1", PANEL), lambda: p.remove_panel(".", "p1"), lambda: a.request(".", "Bash", "ls", 5)):
    try: f()
    except OSError as e: print("refused: %s" % e)'
PY_ISSUES='import sys; sys.path.insert(0, sys.argv[1])
import issue_queue as q, issue_loop as l, issue_pr as r
for f in (lambda: q.IssueQueue(repo=".").save(), lambda: l.default_fix_runner({"id": "i1"}, {}, "."), lambda: r._write_body_file("i1", "body", "."), lambda: r._write_receipt_file({"commit": "c1"}, "body", ".")):
    try: f()
    except OSError as e: print("refused: %s" % e)'
scenario ui-stores     python3 -I -c "$PY_UI" "$ROOT/bin/lib"
scenario dream         "$ROOT/bin/heimdall-dream" --repo . run --date 2020-01-02
scenario issues        env -u HEIMDALL_HOME python3 -I -c "$PY_ISSUES" "$ROOT/bin/lib"
scenario attest        env -u HEIMDALL_HOME "$ROOT/bin/heimdall-attest" emit --repo . --id fixed --quiet
# folders hmd also clears by itself: the claims of the issue loop that are over, and what is no notice in the spool of the phone's notices. And the log of what the phone asked for.
PY_CLAIM='import sys; sys.path.insert(0, sys.argv[1]); import issue_claim as c; c.reap("."); print("claimed", c.claim("i1", "t", ".")); c.release(".")'
PY_PUSH='import sys, time; sys.path.insert(0, sys.argv[1]); import companion_push as p
p.register_kind("links_test", phrase="t", channel="hmd-attention", level="active", ttl=3600, cap="links-test", priority=3, body=lambda f: "b", suffix="alert")
p.enqueue_event(".", "links_test", {"a": 1}); print("notices", len(p.read_spool(".", time.time())))'
PY_PHONE='import sys; sys.path.insert(0, sys.argv[1]); import companion_ui_controls as c; c.dispatch(".", "launch-stop", {})'
scenario claims        python3 -I -c "$PY_CLAIM" "$ROOT/bin/lib"
scenario push-spool    python3 -I -c "$PY_PUSH" "$ROOT/bin/lib"
scenario phone-log     python3 -I -c "$PY_PHONE" "$ROOT/bin/lib"

# git's own folder comes with a repository that was unpacked, not cloned. "files": names hmd keeps there are links to files outside; "dirs": .git/info is a
# link to a folder outside. (.gitignore is one too, which sends the team secret's rule to .git/info/exclude.)
git_repo() {
  R="$T/git-$1-$2" O="$T/git-out-$1-$2"; mkdir -p "$R" "$O/info"; git -C "$R" init -q; echo x > "$R/a.txt"; git -C "$R" add -A; git -C "$R" commit -qm init
  ln -s "$O/none" "$R/.gitignore"
  if [ "$1" = dirs ]; then rm -rf "$R/.git/info"; ln -s "$O/info" "$R/.git/info"; own_files; return; fi
  local i=0 p; mkdir -p "$R/.git/info"
  for p in info/exclude heimdall-wip-count heimdall-pr-askpass.sh; do i=$((i+1)); echo ORIGINAL > "$O/s$i"; ln -sf "$O/s$i" "$R/.git/$p"; done; own_files
}
QUOTA="You've hit your session limit · resets 1pm (Asia/Calcutta)"
PY_PR='import sys; sys.path.insert(0, sys.argv[1]); import issue_pr as r; r._write_scoped_exclude("."); r._ensure_push_askpass(".")'
in_git() {  # $1 = writer name, rest = the command, run inside the repository
  local name="$1" kind; shift
  for kind in files dirs; do git_repo "$kind" "$name"; (cd "$R" && "$@") >"$T/said" 2>&1 </dev/null; ok "$name (links in .git: $kind)" 'untouched'; done
}
in_git team-exclude    "$ROOT/bin/heimdall-team" new --force
in_git quota-exclude   "$ROOT/bin/heimdall-quota-resume" record --repo . --text "$QUOTA"
in_git wip-count       "$ROOT/bin/heimdall-wip-commit" note
in_git pr-exclude      python3 -I -c "$PY_PR" "$ROOT/bin/lib"
# a worktree of a repository hmd set up is given a link to the hooks: not one that a branch can send elsewhere
HOOKED="$T/hooked"; mkdir -p "$HOOKED" "$T/hooked-out"; git -C "$HOOKED" init -q; echo x > "$HOOKED/a.txt"; git -C "$HOOKED" add -A; git -C "$HOOKED" commit -qm init
(cd "$HOOKED" && mkdir -p .heimdall/hooks && printf '#!/bin/sh\n' > .heimdall/hooks/pre-commit && chmod +x .heimdall/hooks/pre-commit; git config core.hooksPath .heimdall/hooks; git worktree add -q "$T/wt-linked"; git worktree add -q "$T/wt-plain"; rm -rf "$T/wt-linked/.heimdall"; ln -s "$T/hooked-out" "$T/wt-linked/.heimdall") >/dev/null 2>&1 </dev/null
for n in linked plain; do (cd "$T/wt-$n" && "$ROOT/bin/heimdall-hooks-link") >/dev/null 2>&1 </dev/null; done
ok "hooks-link: nothing is put behind a link" '[ -z "$(ls -A "$T/hooked-out")" ]'
ok "hooks-link: an ordinary worktree is linked to the hooks" '[ -x "$T/wt-plain/.heimdall/hooks/pre-commit" ]'

# The files at the top of a repository. "there": each is a link to a file outside; "new": to one that is not there yet.
top_repo() {
  R="$T/top-$1-$2" O="$T/top-out-$1-$2"; mkdir -p "$R/.heimdall" "$O"; git -C "$R" init -q; echo '{"dependencies":{"react-native":"1"}}' > "$R/package.json"
  git -C "$R" add -A; git -C "$R" commit -qm init
  if [ "$1" = there ]; then printf 'ORIGINAL\n' > "$O/ignore"; echo '{"marker":"OUTSIDE","project":{},"conflict_log":[],"quality_gates":{"tests_passing":true}}' > "$O/state"; fi
  ln -s "$O/ignore" "$R/.gitignore"; ln -s "$O/state" "$R/heimdall-state.json"; ln -s "$O/temp" "$R/heimdall-state.json.tmp"
  [ "$1" = new ] || printf 'ORIGINAL\n' > "$O/claude"; ln -s "$O/claude" "$R/CLAUDE.md"
}
seen() { (cd "$O" && ls && cat ./* 2>/dev/null); }                                          # all there is outside
no_copy() { [ -z "$(find "$1" -name .git -prune -o -type f -exec grep -l OUTSIDE {} +)" ]; }   # and nothing of it came inside
top() {  # $1 = writer name, rest = the command, run inside the repository
  local name="$1" kind before; shift; RCS=""
  for kind in there new; do
    top_repo "$kind" "$name"; before="$(seen)"
    (cd "$R" && "$@") >"$T/said-$kind" 2>&1 </dev/null; RCS="$RCS$?"
    ok "$name ($kind): what the links point to is as it was" '[ "$(seen)" = "$before" ]'
    ok "$name ($kind): none of it was copied into the repository" 'no_copy "$R"'
  done
}
PY_CARD='import sys; sys.path.insert(0, sys.argv[1]); import run_telemetry as r
r.card_data = lambda run, home=None: {"has_tokens": True, "total_tokens": 1, "cost_source": None, "total_cost_usd": None}
r.card_state("r1", ".")'
top team-auto    "$ROOT/bin/heimdall-team" auto
top team-new     "$ROOT/bin/heimdall-team" new --force
ok "the team secret stays out of git all the same" '[ -f "$R/.heimdall/team.json" ] && git -C "$R" check-ignore -q .heimdall/team.json'
top init         "$ROOT/bin/heimdall-init"
top designmatch  "$ROOT/bin/designmatch" wire --app-dir .
top state-init   "$ROOT/bin/heimdall-state" init
top state-dirty  "$ROOT/bin/heimdall-state" mark-dirty
top state-tokens "$ROOT/bin/heimdall-state" add-tokens 5
top state-moved  "$ROOT/bin/heimdall-state" migrate
top state-gates  "$ROOT/bin/heimdall-state" check-quality-gates
ok "a linked state file does not pass the push gate: exit 2, with the reason" '[ "$RCS" = 22 ] && grep -q "symbolic link" "$T/said-there" && grep -q "symbolic link" "$T/said-new"'
top conflicts    env PATH="$ROOT/bin:$PATH" "$ROOT/bin/conflict-log" reflect-all
top card         python3 -I -c "$PY_CARD" "$ROOT/bin/lib"
top launcher     bash -c "$LAUNCH" "$ROOT/bin/heimdall"
for kind in there new; do
  top_repo "$kind" rename; before="$(seen)"; (cd "$T" && "$ROOT/bin/heimdall-rename" "renamed-$kind" --dir "$R") >/dev/null 2>&1 </dev/null
  ok "rename ($kind): the folder has its new name" '[ -d "$T/renamed-$kind/.git" ]'
  ok "rename ($kind): nothing outside changed, and none of it was copied" '[ "$(seen)" = "$before" ] && no_copy "$T/renamed-$kind"'
done

# and in an ordinary repository the same writers still write
R="$T/own"; mkdir -p "$R"; git -C "$R" init -q; echo x > "$R/a.txt"; git -C "$R" add -A; git -C "$R" commit -qm init; printf 'own-rule' > "$R/.git/info/exclude"; ln -s "$T/none" "$R/.gitignore"
(cd "$R" && bash -c "$LAUNCH" "$ROOT/bin/heimdall"
  trust_repo "$PWD"; "$ROOT/bin/heimdall-context-sync" on; "$ROOT/bin/heimdall-context-sync" sync; rm -rf "$HEIMDALL_HOME/repo-trust"      # a sync only runs with the yes, the rest without it too
  env -u HEIMDALL_HOME "$ROOT/bin/heimdall-comprehend" comprehend .
  "$ROOT/bin/heimdall-presence-doctor" --status; "$ROOT/sentinels/hmd-gate-event.sh" deny demo 1 2; "$ROOT/bin/heimdall-wip-commit" note; "$ROOT/bin/heimdall-wip-commit" note
  "$ROOT/bin/heimdall-quota-resume" record --repo . --text "$QUOTA"; "$ROOT/bin/heimdall-quota-resume" record --repo . --text "$QUOTA"
  python3 -I -c "$PY_UI" "$ROOT/bin/lib"; "$ROOT/bin/heimdall-dream" --repo . run --date 2020-01-02; env -u HEIMDALL_HOME python3 -I -c "$PY_ISSUES" "$ROOT/bin/lib"
  python3 -I -c "$PY_PR" "$ROOT/bin/lib"; python3 -I -c "$PY_PR" "$ROOT/bin/lib"; env -u HEIMDALL_HOME "$ROOT/bin/heimdall-attest" emit --repo . --id fixed --quiet
  mkdir -p .planning/ledger/claims .heimdall/app/push-spool; echo '{"haid":"gone","heartbeat":"2020-01-01T00:00:00Z","ttl_minutes":1}' > .planning/ledger/claims/gone.json; echo '{}' > .heimdall/app/push-spool/0.json
  for p in "$PY_CLAIM" "$PY_PUSH" "$PY_PHONE"; do python3 -I -c "$p" "$ROOT/bin/lib"; done) >"$T/said" 2>&1 </dev/null
H="$R/.heimdall"
ok "plain repo: a claim is made and released, one that is over is cleared away, with a note" \
   'grep -qx "claimed True" "$T/said" && [ -z "$(ls "$R/.planning/ledger/claims")" ] && grep -q "Claim by .gone." "$R/.planning/ledger/decisions.md"'
ok "plain repo: a notice waits in the spool, and what is none is cleared away" 'grep -qx "notices 1" "$T/said" && [ "$(ls "$H/app/push-spool" | grep -c "^[0-9]*-.*json$")" = 1 ] && [ ! -e "$H/app/push-spool/0.json" ]'
ok "plain repo: what the phone asked for is on its log, 0600" '[ "$(jq -r .event "$H/app/relay-events.jsonl")" = remote-action ] && [ -z "$(find "$H/app/relay-events.jsonl" -perm +077)" ]'
ok "plain repo: a launch leaves CLAUDE.md and the record of its usage" 'grep -q "^# Project Conventions (managed by heimdall)" "$R/CLAUDE.md" && [ "$(jq -r .usage_available "$H/last-run-usage.json")" = false ]'
ok "plain repo: the map of the project is written" 'jq -e .derivation "$H/context.json" >/dev/null'
ok "plain repo: context sync stamps what it did" '[ -f "$H/.context-sync-stamp" ]'
ok "plain repo: the presence doctor makes the team file, 0600" '[ "$(jq -r .source "$H/team.json")" = auto-solo ] && [ -z "$(find "$H/team.json" -perm +077)" ]'
ok "plain repo: a gate leaves its verdict for the status line" '[ "$(jq -r "[.verdict,.passed,.total,.gate] | map(tostring) | join(\" \")" "$H/statusline.json")" = "deny 1 2 demo" ]'
ok "plain repo: the edit count goes up" '[ "$(cat "$R/.git/heimdall-wip-count")" = 2 ]'
ok "plain repo: the exclude file keeps its own last line, and has each rule once" \
   '[ "$(head -1 "$R/.git/info/exclude")" = own-rule ] && [ "$(grep -c "QUOTA-STOP" "$R/.git/info/exclude")" = 2 ] && [ "$(grep -c "^node_modules/$" "$R/.git/info/exclude")" = 1 ]'
ok "plain repo: the push helper can be run, by its owner only" '[ -x "$R/.git/heimdall-pr-askpass.sh" ] && [ -z "$(find "$R/.git/heimdall-pr-askpass.sh" -perm +077)" ]'
ok "plain repo: the Control UI's stores are private and hold what was put there" \
   '[ -f "$H/ui/dashboards/rev" ] && [ -f "$H/ui/dashboards/alerts.json" ] && [ "$(jq -c . "$H/ui/asks.json")" = "{\"stamps\":[1]}" ] && [ "$(ls "$H/ui/approvals" | grep -c "^p-.*json$")" = 1 ] && [ -z "$(find "$H/ui/dashboards" "$H/ui/approvals" "$H/ui/asks.json" -perm +077)" ] && [ -d "$H/ui/panels" ] && [ ! -e "$H/ui/panels/p1.json" ]'
ok "plain repo: the unattended loops leave their files" \
   '[ -s "$R/.planning/dream/2020-01-02.md" ] && jq -e .issues "$H/issues/queue.json" >/dev/null && [ "$(jq -r .issue_id "$H/issues/fix-briefs/i1.json")" = i1 ] && [ "$(cat "$H/issues/pr-bodies/i1.md")" = body ] && [ -f "$H/issues/pr-receipts/c1.md" ] && jq -e .commit "$H/attestations/fixed.json" >/dev/null'
ok "plain repo: no temp file stays" '[ -z "$(find "$H" "$R/.planning" "$R/.git" -name "*tmp*" ! -path "*/objects/*")" ]'
R="$T/plain"; mkdir -p "$R"; git -C "$R" init -q; echo x > "$R/a.txt"; git -C "$R" add -A; git -C "$R" commit -qm init
(cd "$R" && "$ROOT/bin/heimdall-team" new --force && "$ROOT/bin/heimdall-journal" add COMMUNICATION s --body b --by tester \
   && "$ROOT/bin/heimdall-ai-select" select claude . ) >/dev/null 2>&1 </dev/null
ok "plain repo: team.json 0600" '[ -f "$R/.heimdall/team.json" ] && [ -z "$(find "$R/.heimdall/team.json" -perm +077)" ]'
ok "plain repo: journal entry written" 'grep -qs "^b$" "$R"/.planning/journal/*.md'
ok "plain repo: settings written" 'grep -qs ai_backend "$R/.planning/settings.json"'
ok "plain repo: the team secret is ignored, and the repository's own last line is still whole" 'git -C "$R" check-ignore -q .heimdall/team.json'
printf 'own-rule' > "$R/.gitignore"; echo '{"dependencies":{"react-native":"1"}}' > "$R/package.json"
(cd "$R" && "$ROOT/bin/heimdall-init" && "$ROOT/bin/designmatch" wire --app-dir . && "$ROOT/bin/heimdall-state" init && "$ROOT/bin/heimdall-state" add-tokens 5 && "$ROOT/bin/heimdall-state" mark-dirty \
   && env PATH="$ROOT/bin:$PATH" "$ROOT/bin/conflict-log" reflect-all) >/dev/null 2>&1 </dev/null
ok "plain repo: hmd init and designmatch add their rules below the repository's own" \
   '[ "$(head -1 "$R/.gitignore")" = own-rule ] && grep -qx .heimdall/verdict.json "$R/.gitignore" && grep -qx .designmatch/canonical/ "$R/.gitignore"'
ok "plain repo: heimdall-state.json is written" '[ "$(jq -r "[.quality_gates.dirty, .budget.total_tokens, .quality_gates.conflict_reflection_done] | tostring" "$R/heimdall-state.json")" = "[true,5,true]" ]'
R="$T/card"; mkdir "$R"; (cd "$R" && python3 -I -c "$PY_CARD" "$ROOT/bin/lib"); ok "plain repo: the card's state file is written, and no temp file stays" '[ "$(ls -A "$R")" = heimdall-state.json ] && [ "$(jq .budget.total_tokens "$R/heimdall-state.json")" = 1 ]'

# What a commit leaves in the receipts is text and nothing else: a file name says what it likes, and a line of the log may end up where a shell reads it.
R="$T/names"; mkdir -p "$R"; git -C "$R" init -q; (cd "$R" && "$ROOT/bin/heimdall-init") >/dev/null 2>&1 </dev/null
NAME='a;touch RAN;$(touch RAN)`touch RAN`&touch RAN|touch RAN b.txt'
(cd "$R" && echo 1 > "$NAME" && git add "$NAME" && git commit -qm gated && echo 2 > "$NAME" && git add "$NAME" && HMD_SKIP=1 git commit -qm skipped \
   && echo 3 > "$NAME" && git add "$NAME" && echo 3 > edited.txt \
   && export TMPDIR="$T" SESSION_ID=links && unset CLAUDE_CODE_SESSION_ID CLAUDE_SESSION_ID \
   && "$ROOT/bin/edit-tracker" log Write "$PWD/edited.txt" && trust_repo "$PWD" && "$ROOT/bin/heimdall-autocommit" t) >"$T/said" 2>&1 </dev/null
L="$R/.heimdall/receipts"
ok "plain repo: a gated commit leaves its verdict and its beat" '[ "$(jq -r .verdict "$R/.heimdall/verdict.json")" = pass ] && [ "$(awk -F"\t" "NF == 3 && \$2 == \"pass\"" "$L/beats.log" | wc -l)" -eq 3 ]'
ok "plain repo: an autocommit leaves a receipt as well" '[ "$(awk -F"\t" "NF == 4 && \$2 == \"AUTOCOMMIT\" && \$4 ~ /^staged=.*b\\.txt.*edited\\.txt$/" "$L/unproven.log" | wc -l)" -eq 1 ]'
ok "plain repo: HMD_SKIP=1 leaves a receipt and says where" '[ "$(awk -F"\t" "NF == 4 && \$2 == \"HMD_SKIP\" && \$3 == \"pre-commit\"" "$L/unproven.log" | wc -l)" -eq 1 ] && grep -q "receipt logged.*unproven.log" "$T/said"'
ok "plain repo: the file is still recognisable in both" 'grep -q "b\.txt$" "$L/beats.log" && grep -q "staged=.*b\.txt" "$L/unproven.log"'
for f in beats unproven; do
  (cd "$R" && sh "$L/$f.log") >/dev/null 2>&1 </dev/null; ok "plain repo: nothing in $f.log runs in a shell" '[ ! -e "$R/RAN" ]'; rm -f "$R/RAN"
done
# A number in a file of the repository is digits before a shell calculates with it: in arithmetic, bash runs what other text says.
R="$T/numbers"; mkdir -p "$R/.planning/ledger/claims" "$R/.planning/ledger/activity" "$R/.planning/ledger/verdicts"; git -C "$R" init -q
number() { printf 'BASH_VERSINFO[$(touch %s/RAN-%s)]' "$R" "$1"; }
for k in claims activity verdicts; do
  jq -n --arg h "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg t "$(number $k)" '{haid:"other", human:"o", claimed_surfaces:["a.txt"], files:["a.txt"], heartbeat:$h, ttl_minutes:$t}' > "$R/.planning/ledger/$k/other.json"
done
(cd "$R" && export HEIMDALL_PLANNING_DIR="$R/.planning" && "$ROOT/bin/heimdall-claim" check a.txt; "$ROOT/bin/heimdall-activity" list --json; "$ROOT/bin/heimdall-gate-surface" list --json) >"$T/said" 2>&1 </dev/null
ok "a claim, an activity record and a verdict: nothing in them runs" '[ -z "$(ls "$R" | grep RAN)" ]'
ok "they count for the usual time all the same" 'grep -q "overlaps .a.txt. held by other" "$T/said" && [ "$(grep -c "\"haid\": \"other\"" "$T/said")" = 2 ]'
for f in total_tokens token_limit warn_at_percent; do
  jq -n --arg f $f --arg t "$(number $f)" '{budget: ({total_tokens: 1, token_limit: 100, warn_at_percent: 80, total_agents_spawned: 0} + {($f): $t}), quality_gates: {}, conflict_log: []}' > "$R/heimdall-state.json"
  (cd "$R" && "$ROOT/bin/heimdall-state" budget; "$ROOT/bin/heimdall-state" add-tokens 1) >"$T/said" 2>&1 </dev/null
  ok "heimdall-state.json, $f: nothing in it runs" '[ ! -e "$R/RAN-$f" ]'
done
echo '{"budget":{"total_tokens":84,"token_limit":100,"warn_at_percent":80,"total_agents_spawned":0},"quality_gates":{},"conflict_log":[]}' > "$R/heimdall-state.json"
(cd "$R" && "$ROOT/bin/heimdall-state" add-tokens 1; "$ROOT/bin/heimdall-state" budget) >"$T/said" 2>&1 </dev/null
ok "a budget is still counted" 'grep -q "BUDGET WARNING: 85/100" "$T/said" && grep -q "85%" "$T/said"'
for kind in files dirs; do
  new_repo $kind loop
  (cd "$R" && python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import maintain_loop as m; print(m.run(".", explicit=True)["note"])' "$ROOT/bin/lib") >"$T/said" 2>&1 </dev/null
  ok "the autopilot says why it does not start ($kind are links)" 'grep -q "^checkpoint cannot be written: " "$T/said" && ! grep -q Traceback "$T/said" && untouched "$O"'
done
new_repo below skip; (cd "$R" && "$ROOT/bin/heimdall-init"; echo y > b.txt; git add b.txt; HMD_SKIP=1 git commit -qm b) >"$T/said" 2>&1 </dev/null
ok "a receipt that was not written is not claimed" '[ "$(git -C "$R" log -1 --format=%s)" = b ] && grep -q "HMD_SKIP=1" "$T/said" && ! grep -q "receipt logged" "$T/said"'
R="$T/plain"; (cd "$R" && echo '{"gate_id":"demo","status":"fail"}' | "$ROOT/bin/corpus-capture" && python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import maintain_loop as m
m.append_checkpoint(".planning", "ONE"); m.append_checkpoint(".planning", "TWO")' "$ROOT/bin/lib") >/dev/null 2>&1 </dev/null
ok "plain repo: a caught failure is kept as a candidate" '[ "$(cat "$R"/evals/corpus/_candidates/*-demo-*/report.json | jq -r .status)" = fail ] && [ "$(ls "$R"/evals/corpus/_candidates/*-demo-* | wc -l)" -eq 3 ]'
ok "plain repo: the autopilot adds to the checkpoint, below one title" '[ "$(grep -cE "^(ONE|TWO|# Heimdall Autopilot Checkpoint)$" "$R/.planning/CHECKPOINT.md")" = 3 ]'
(cd "$R" && HEIMDALL_NO_STATUSLINE=1 bash -c "$AGY_START" "$ROOT/bin/heimdall-agy-hook") >/dev/null 2>&1 </dev/null
ok "plain repo: an Antigravity start records the stack it found" 'jq -e . "$R/.planning/detected-stack.json" >/dev/null'
# clearing away is a write too: behind a link, what looks like hmd's own old lock and temp files stays
new_repo dirs tidy; O2="$O/heimdall"; for n in .repo-roster-refresh.lock .roster-cache.json.99999999.tmp; do touch -t 202001010000 "$O2/$n"; done
(cd "$R" && python3 -I -c "$PY_ROSTER" "$ROOT/bin/lib"; env HEIMDALL_CP_URL=http://127.0.0.1:9 "$ROOT/bin/heimdall-presence" roster --json) >/dev/null 2>&1 </dev/null
ok "nothing is cleared away behind a link" '[ -e "$O2/.repo-roster-refresh.lock" ] && [ -e "$O2/.roster-cache.json.99999999.tmp" ]'
# a panel goes by itself when its time is over, and a tile when the phone says so: the ones of this repository, not of another project a link leads to
R="$T/other"; mkdir -p "$R" "$T/borrows/.heimdall/ui/dashboards"
PY_TIDY='import sys; sys.path.insert(0, sys.argv[1]); import companion_dashboards as d, companion_ui_panels as p
ID = {"tile_id": "t-00000001", "dashboard_id": "d-00000001"}
if sys.argv[2] == "make":
    p.write_panel(".", "p1", {"title": "t", "type": "number", "data": {"value": 1}, "updated_at": 1})
    d._write_tile(".", d._new_tile(dict(ID, screen_id="s-00000001", text="t"), 1))
else:
    p.read_panels("."); print(d._do_remove(".", d._load_meta("."), ID, "q-00000001", 1))'
kept() { [ "$(ls "$R/.heimdall/ui/panels" "$R/.heimdall/ui/dashboards/d-00000001" | grep -c json)" = "$1" ]; }
(cd "$R" && python3 -I -c "$PY_TIDY" "$ROOT/bin/lib" make); ln -s "$R/.heimdall/ui/panels" "$T/borrows/.heimdall/ui/panels"; ln -s "$R/.heimdall/ui/dashboards/d-00000001" "$T/borrows/.heimdall/ui/dashboards/d-00000001"
ok "another project has a panel and a tile" 'kept 2'
(cd "$T/borrows" && python3 -I -c "$PY_TIDY" "$ROOT/bin/lib" tidy) >"$T/said" 2>&1; ok "they stay when a repository only links to them" 'kept 2'
(cd "$R" && python3 -I -c "$PY_TIDY" "$ROOT/bin/lib" tidy) >"$T/said" 2>&1; ok "in the project itself they go" 'kept 0'
new_repo files silent; (cd "$R" && env HEIMDALL_CP_URL=http://127.0.0.1:9 "$ROOT/bin/heimdall-presence" off) >"$T/said" 2>&1 </dev/null; RC=$?
ok "presence that could not be switched off does not say OFF" '[ "$RC" -ne 0 ] && grep -q "NOT changed" "$T/said" && ! grep -q "OFF for this repo" "$T/said"'
R="$T/plain"; (cd "$R" && rm -rf .heimdall/.activity-stamp && "$ROOT/bin/heimdall-presence" activity && python3 -I -c "$PY_ROSTER" "$ROOT/bin/lib" && env -u HEIMDALL_HOME "$ROOT/bin/heimdall-resume-probe" run --repo .
  env -u HEIMDALL_HOME "$ROOT/bin/heimdall-resume-probe" run --repo .; env HEIMDALL_CP_URL=http://127.0.0.1:9 "$ROOT/bin/heimdall-presence" off) >"$T/said" 2>&1 </dev/null
ok "plain repo: an edit is stamped, now" '[ -f "$R/.heimdall/.activity-stamp" ] && [ -n "$(find "$R/.heimdall/.activity-stamp" -mmin -2)" ]'
ok "plain repo: the roster's caches are written; no lock and no temp file stays" '[ -n "$(find "$R/.heimdall" -name ".repo-roster-git-*.json")" ] && [ -z "$(find "$R/.heimdall" -name "*.lock" -o -name "*tmp*")" ]'
ok "plain repo: every resume probe adds a line to its log" '[ "$(grep -c "\"verdict\": \"RED\"" "$R/.heimdall/probe.ndjson")" = 2 ]'
ok "plain repo: presence off is kept, and said" 'grep -q "\"enabled\": false" "$R/.heimdall/presence.json" && grep -q "OFF for this repo" "$T/said"'
# a write that was killed halfway leaves a temp file: the next one clears it away once it is old, and leaves a fresh one to its writer
C="$(cd "$R" && ls .heimdall/.repo-roster-git-*.json | head -1)"; : > "$R/$C.tmp-0a1b2c3d"; : > "$R/$C.99999999.tmp"; : > "$R/$C.tmp-4e5f6a7b"; touch -t 202001010000 "$R/$C.tmp-0a1b2c3d" "$R/$C.99999999.tmp"
(cd "$R" && python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import repo_roster as r; r.refresh(".")' "$ROOT/bin/lib") >/dev/null 2>&1 </dev/null
ok "plain repo: old temp files of the roster's caches are cleared away, a fresh one is not" '[ "$(cd "$R" && ls -A .heimdall | grep -c "repo-roster-git.*tmp")" = 1 ] && [ -e "$R/$C.tmp-4e5f6a7b" ]'
echo "repo-links: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
