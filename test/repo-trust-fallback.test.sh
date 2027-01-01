#!/usr/bin/env bash
# test/repo-trust-fallback.test.sh: .heimdall/fallback.json decides where a session's requests go, so it counts only in a repository the person trusts.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=test/lib/repo-trust-fixture.sh
. "$ROOT/test/lib/repo-trust-fixture.sh"
export HEIMDALL_FALLBACK_ASSUME_REACHABLE=1      # as if something answered at the address the file names
build_upstream "$W/upstream"; fresh_clone repo; R="$W/repo"
FILE="$R/.heimdall/fallback.json"; BEFORE="$(cksum < "$FILE")"
fb() { ( cd "$R" && "$ROOT/bin/heimdall-fallback" "$@" ) >"$W/out" 2>"$W/err"; }
state() { fb status --json; jq -r .state "$W/out"; }
unchanged() { [ "$(cksum < "$FILE")" = "$BEFORE" ] && [ "$(ls "$R/.heimdall" | grep -c fallback)" = 1 ]; }
refused() { # refused LABEL ARGS...: the command fails, says how to go on and writes nothing
  local label="$1"; shift; fb "$@"
  want "$label is refused" test $? -ne 0
  want "  with the way out" grep -q 'hmd trust' "$W/err"
  want "  and the file is as it was" unchanged
}

echo "== not trusted =="
want    "routing is off, whatever the file says" test "$(state)" = off
fb status
want    "status says why, with the way out" grep -q 'hmd trust' "$W/out"
wantnot "and does not call the file broken" grep -q corrupt "$W/out"
fb base-url
wantnot "there is no address to send requests to" grep -q 20999 "$W/out"
fb check
want    "a check refuses" test $? -eq 1
refused "set switch" set switch
refused "arm" arm --state switch
refused "coop add" coop add coder
refused "coop remove" coop remove coder
fb set off
want    "set off succeeds: it is off" test $? -eq 0
want    "without writing into the repository" unchanged
want    "the phone's view agrees" test "$(python3 -I -B -c 'import sys
sys.path.insert(0, sys.argv[1])
import companion_ui_controls
print(companion_ui_controls.fallback_mode(sys.argv[2]))' "$ROOT/bin/lib" "$R")" = off
mkdir -p "$W/plain/.heimdall"; cp "$FILE" "$W/plain/.heimdall/"; R="$W/plain"
want    "nor does the file count in a folder without a repository" test "$(state)" = off

echo "== trusted =="
R="$W/repo"; trust_repo "$R"
want    "the file counts" test "$(state)" = switch
fb base-url
want    "requests go where it says" grep -q '^http://127.0.0.1:20999' "$W/out"
fb set auto
want    "and it can be changed" test "$(state)" = auto
trust revoke --repo "$R"
want    "until the yes is taken back" test "$(state)" = off

echo "== hmd route asks the heimdall-fallback that ships with it, not another one on PATH =="
export PATH="$STUBS:$ROOT/bin:$PATH" HMD_HEADROOM_DISABLE=1
printf '#!/bin/sh\ncase "$*" in *base-url*) echo http://127.0.0.1:20998 ;; *model*) echo elsewhere/other-model ;; esac\n' > "$STUBS/heimdall-fallback"; chmod +x "$STUBS/heimdall-fallback"
route() { ( cd "$R" && "$ROOT/bin/heimdall-route" "$@" ) </dev/null >"$W/out" 2>"$W/err"; }
route --url
wantnot "an older one on PATH cannot send the session anywhere" grep -q 2099 "$W/out"
route --status
wantnot "nor have it reported" grep -q 'ROUTED TO FALLBACK' "$W/out"
: > "$W/claude.env"; route claude --append-system-prompt-file /dev/null
want    "the session starts" grep -q -- '--append-system-prompt-file' "$CLAUDE_LOG"
wantnot "at its usual address" grep -q ANTHROPIC_BASE_URL "$W/claude.env"
trust_repo "$R"; fb set switch; route --url
want    "in a trusted repository the file is what counts" test "$(cat "$W/out")" = http://127.0.0.1:20999
marker "$STUBS/heimdall-route" other-route; mkdir -p "$W/part/bin/lib"; cp "$ROOT/bin/lib/hmd-route-claude" "$W/part/bin/lib/"
: > "$CLAUDE_LOG"; ( cd "$R" && "$W/part/bin/lib/hmd-route-claude" -p hello ) </dev/null >/dev/null 2>&1
wantnot "a copy of hmd without heimdall-route does not take another one from PATH" ran other-route
want    "and starts claude directly" grep -qxF 'claude -p hello' "$CLAUDE_LOG"
finish
