#!/usr/bin/env bash
# What hmd writes by itself below <repo>/.heimdall and <repo>/.planning never leaves the repository through a link:
# the file, a parent directory and the temp name included. HMD_ROOT points the same scenarios at another tree.
set -u
ROOT="${HMD_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export HOME="$T/home" HEIMDALL_HOME="$T/home/.heimdall" GIT_CONFIG_NOSYSTEM=1 HEIMDALL_FORCE_VISIBILITY=public
export PATH="$T/stubs:$PATH" HMD_AUTO_TEAM_DISABLE=1
unset CLAUDE_PLUGIN_ROOT CLAUDE_PROJECT_DIR HEIMDALL_PLANNING_DIR HEIMDALL_TEAM_DIR
mkdir -p "$HOME" "$T/stubs"
for n in gh curl claude; do printf '#!/bin/sh\nexit 1\n' > "$T/stubs/$n"; chmod +x "$T/stubs/$n"; done
printf '[user]\n\tname = t\n\temail = t@example.invalid\n' > "$HOME/.gitconfig"
FAIL=0 PASS=0
ok() { if eval "$2"; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1"; fi; }

# a fresh hostile repository: $1 = "files" (every name hmd writes is a link to a file outside) or "dirs"
new_repo() {
  R="$T/repo-$1-$2" O="$T/out-$1-$2"; mkdir -p "$R" "$O"; git -C "$R" init -q; echo x > "$R/a.txt"
  git -C "$R" add -A; git -C "$R" commit -qm init
  if [ "$1" = dirs ]; then
    mkdir -p "$O/heimdall" "$O/planning"; ln -s "$O/heimdall" "$R/.heimdall"; ln -s "$O/planning" "$R/.planning"
  else
    mkdir -p "$R/.heimdall/receipts" "$R/.heimdall/ui" "$R/.planning/journal"
    local i=0 p
    for p in .heimdall/team.json .heimdall/receipts/unproven.log .heimdall/.live-slugs-cache .heimdall/ui/stop-request.json \
             .planning/metrics.jsonl .planning/settings.json .planning/detected-stack.json \
             "$(cd "$R" && "$ROOT/bin/heimdall-journal" path | sed "s|^.*/\(\.planning/\)|\1|")"; do
      i=$((i+1)); printf 'ORIGINAL\n' > "$O/s$i"; ln -s "$O/s$i" "$R/$p"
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
  for kind in files dirs; do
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

# and in an ordinary repository the same writers still write
R="$T/plain"; mkdir -p "$R"; git -C "$R" init -q; echo x > "$R/a.txt"; git -C "$R" add -A; git -C "$R" commit -qm init
(cd "$R" && "$ROOT/bin/heimdall-team" new --force && "$ROOT/bin/heimdall-journal" add COMMUNICATION s --body b --by tester \
   && "$ROOT/bin/heimdall-ai-select" select claude . ) >/dev/null 2>&1 </dev/null
ok "plain repo: team.json 0600" '[ -f "$R/.heimdall/team.json" ] && [ -z "$(find "$R/.heimdall/team.json" -perm +077)" ]'
ok "plain repo: journal entry written" 'grep -qs "^b$" "$R"/.planning/journal/*.md'
ok "plain repo: settings written" 'grep -qs ai_backend "$R/.planning/settings.json"'
echo "repo-links: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
