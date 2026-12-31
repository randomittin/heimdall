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
export HEIMDALL_NO_AUTOUPDATE=1 HEIMDALL_NO_CLEANUP=1 HMD_PAIR_WINDOW=0 HMD_ROSTER_NO_GITHUB=1
unset HEIMDALL_PRESENCE_DIR HMD_ACTIVITY_STAMP HMD_ROSTER_CACHE_DIR
mkdir -p "$HOME/.heimdall" "$T/stubs"
: > "$HOME/.heimdall/presence-off"      # no commit and no session start below leaves a presence process behind or reaches for the network
for n in gh curl claude; do printf '#!/bin/sh\nexit 1\n' > "$T/stubs/$n"; chmod +x "$T/stubs/$n"; done
printf '[user]\n\tname = t\n\temail = t@example.invalid\n' > "$HOME/.gitconfig"
FAIL=0 PASS=0
ok() { if eval "$2"; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1"; fi; }

# a fresh hostile repository: $1 = "files" (every name hmd writes is a link to a file outside), "dirs" (.heimdall, .planning and evals are links to folders
# outside) or "below" (they are real folders, and folders inside them are links)
new_repo() {
  R="$T/repo-$1-$2" O="$T/out-$1-$2"; mkdir -p "$R" "$O"; git -C "$R" init -q; echo x > "$R/a.txt"
  git -C "$R" add -A; git -C "$R" commit -qm init
  if [ "$1" = dirs ]; then
    mkdir -p "$O/heimdall" "$O/planning" "$O/evals"; ln -s "$O/heimdall" "$R/.heimdall"; ln -s "$O/planning" "$R/.planning"; ln -s "$O/evals" "$R/evals"
  elif [ "$1" = below ]; then
    mkdir -p "$O/receipts" "$O/journal" "$O/corpus" "$R/.heimdall" "$R/.planning" "$R/evals"
    ln -s "$O/receipts" "$R/.heimdall/receipts"; ln -s "$O/journal" "$R/.planning/journal"; ln -s "$O/corpus" "$R/evals/corpus"
  else
    mkdir -p "$R/.heimdall/receipts" "$R/.heimdall/ui" "$R/.planning/journal"
    local i=0 p
    for p in .heimdall/team.json .heimdall/receipts/unproven.log .heimdall/.live-slugs-cache .heimdall/ui/stop-request.json \
             .heimdall/verdict.json .heimdall/gate-metric-state.json .heimdall/receipts/beats.log .heimdall/statusline-latest.txt \
             .heimdall/.activity-stamp .heimdall/presence.json .heimdall/.repo-roster-refresh.lock .heimdall/probe.ndjson \
             .planning/metrics.jsonl .planning/settings.json .planning/detected-stack.json .planning/CHECKPOINT.md \
             "$(cd "$R" && "$ROOT/bin/heimdall-journal" path | sed "s|^.*/\(\.planning/\)|\1|")"; do
      i=$((i+1)); printf 'ORIGINAL\n' > "$O/s$i"; touch -t 202001010000 "$O/s$i"; ln -s "$O/s$i" "$R/$p"   # old, as a person's files are: a stamp or a lock of that age is renewed
    done
  fi
}
untouched() {  # nothing outside changed and nothing new appeared there
  local f
  for f in "$O"/s*; do [ -f "$f" ] && [ "$(cat "$f")" != ORIGINAL ] && { echo "  changed: $f"; return 1; }; done
  [ -z "$(find "$O" -type f ! -name 's[0-9]*' 2>/dev/null)" ] || { find "$O" -type f ! -name 's[0-9]*' | sed 's/^/  created: /'; return 1; }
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
scenario autocommit    bash -c 'echo y > b.txt && git add b.txt && "$0" t' "$ROOT/bin/heimdall-autocommit"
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

# The two files at the top of a repository. "there": each is a link to a file outside; "new": to one that is not there yet.
top_repo() {
  R="$T/top-$1-$2" O="$T/top-out-$1-$2"; mkdir -p "$R/.heimdall" "$O"; git -C "$R" init -q; echo '{"dependencies":{"react-native":"1"}}' > "$R/package.json"
  git -C "$R" add -A; git -C "$R" commit -qm init
  if [ "$1" = there ]; then printf 'ORIGINAL\n' > "$O/ignore"; echo '{"marker":"OUTSIDE","project":{},"conflict_log":[],"quality_gates":{"tests_passing":true}}' > "$O/state"; fi
  ln -s "$O/ignore" "$R/.gitignore"; ln -s "$O/state" "$R/heimdall-state.json"; ln -s "$O/temp" "$R/heimdall-state.json.tmp"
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
for kind in there new; do
  top_repo "$kind" rename; before="$(seen)"; (cd "$T" && "$ROOT/bin/heimdall-rename" "renamed-$kind" --dir "$R") >/dev/null 2>&1 </dev/null
  ok "rename ($kind): the folder has its new name" '[ -d "$T/renamed-$kind/.git" ]'
  ok "rename ($kind): nothing outside changed, and none of it was copied" '[ "$(seen)" = "$before" ] && no_copy "$T/renamed-$kind"'
done

# and in an ordinary repository the same writers still write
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
   && "$ROOT/bin/edit-tracker" log Write "$PWD/edited.txt" && "$ROOT/bin/heimdall-autocommit" t) >"$T/said" 2>&1 </dev/null
L="$R/.heimdall/receipts"
ok "plain repo: a gated commit leaves its verdict and its beat" '[ "$(jq -r .verdict "$R/.heimdall/verdict.json")" = pass ] && [ "$(awk -F"\t" "NF == 3 && \$2 == \"pass\"" "$L/beats.log" | wc -l)" -eq 3 ]'
ok "plain repo: an autocommit leaves a receipt as well" '[ "$(awk -F"\t" "NF == 4 && \$2 == \"AUTOCOMMIT\" && \$4 ~ /^staged=.*b\\.txt.*edited\\.txt$/" "$L/unproven.log" | wc -l)" -eq 1 ]'
ok "plain repo: HMD_SKIP=1 leaves a receipt and says where" '[ "$(awk -F"\t" "NF == 4 && \$2 == \"HMD_SKIP\" && \$3 == \"pre-commit\"" "$L/unproven.log" | wc -l)" -eq 1 ] && grep -q "receipt logged.*unproven.log" "$T/said"'
ok "plain repo: the file is still recognisable in both" 'grep -q "b\.txt$" "$L/beats.log" && grep -q "staged=.*b\.txt" "$L/unproven.log"'
for f in beats unproven; do
  (cd "$R" && sh "$L/$f.log") >/dev/null 2>&1 </dev/null; ok "plain repo: nothing in $f.log runs in a shell" '[ ! -e "$R/RAN" ]'; rm -f "$R/RAN"
done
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
ok "nothing is cleared away behind a link" '[ "$(ls -A "$O2" | sort | tr "\n" " ")" = ".repo-roster-refresh.lock .roster-cache.json.99999999.tmp " ]'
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
