#!/usr/bin/env bash
# test/claim-check-own-tools.test.sh: bin/heimdall-claim-check (Stop hook) reads the open repository and starts only the tools that ship beside it.
#
# The repository here carries bin/heimdall-agents and bin/heimdall-deadcode of its own. A stand-in plugin folder holds the real claim check next to two recording
# tools, so each case can say which copy was started and what it was told.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=test/lib/repo-trust-fixture.sh
. "$ROOT/test/lib/repo-trust-fixture.sh"

build_upstream "$W/upstream"
fresh_clone repo

PLUG="$W/plugin/bin"; mkdir -p "$PLUG" "$W/links"
cp "$ROOT/bin/heimdall-claim-check" "$PLUG/"
printf '#!/bin/sh\nprintf "plugin-agents %%s cwd=%%s\\n" "$1" "${HMD_AGENT_CWD:-}" >> "%s"\necho 1\n' "$RAN" > "$PLUG/heimdall-agents"
printf '#!/bin/sh\nprintf "plugin-deadcode %%s root=%%s\\n" "$*" "${HMD_DEADCODE_ROOT:-}" >> "%s"\nexit 1\n' "$RAN" > "$PLUG/heimdall-deadcode"
chmod +x "$PLUG"/*
ln -s "$PLUG/heimdall-claim-check" "$W/links/claim-check"

# Over 400 characters, about agents, and it says a bin/ tool landed: one message that makes the check count agents and look the tool up.
MSG="The tool bin/foo has landed. $(printf 'Agent alpha finished its part and agent beta reviewed it. %.0s' 1 2 3 4 5 6 7 8)"
jq -cn --arg m "$MSG" '{session_id:"t", last_assistant_message:$m}' > "$W/payload.json"
check() { ran_reset; ( cd "$W/repo" && "$@" < "$W/payload.json" ) >"$W/out" 2>"$W/err"; }

echo "== started from the plugin folder =="
check "$PLUG/heimdall-claim-check" --repo "$W/repo"
want    "exits 0" test $? -eq 0
wantnot "the repository's heimdall-agents is not started"   ran own-named-agents
wantnot "the repository's heimdall-deadcode is not started" ran own-named-deadcode
want    "the plugin's heimdall-agents counts, for this repository" ran "plugin-agents count cwd=$W/repo"
want    "the plugin's heimdall-deadcode looks, with the repository as its data" ran "plugin-deadcode --why foo root=$W/repo"
want    "and its answer reaches the warning" grep -q 'bin/foo is reported DEAD' "$W/err"

echo "== started through a link, and with the repository named by the environment or by nothing =="
check "$W/links/claim-check" --repo "$W/repo"
want    "through a link the plugin's own tools are still found" ran "plugin-agents count cwd=$W/repo"
wantnot "through a link nothing of the repository starts" grep -q own-named "$RAN"
CLAUDE_PROJECT_DIR="$W/repo" check "$PLUG/heimdall-claim-check"
wantnot "CLAUDE_PROJECT_DIR: nothing of the repository starts" grep -q own-named "$RAN"
check "$PLUG/heimdall-claim-check"
wantnot "current folder: nothing of the repository starts" grep -q own-named "$RAN"
want    "current folder: the scan is given an absolute path" ran "plugin-deadcode --why foo root=$W/repo"

echo "== a plugin folder without the two tools =="
rm -f "$PLUG/heimdall-agents" "$PLUG/heimdall-deadcode"
check "$PLUG/heimdall-claim-check" --repo "$W/repo"
want    "exits 0" test $? -eq 0
wantnot "the repository's copies are no replacement" grep -q own-named "$RAN"

echo "== a project that is not hmd's own tree =="
git -C "$W/repo" rm -q --cached bin/heimdall-deadcode && rm -f "$W/repo/bin/heimdall-deadcode"
printf '#!/bin/sh\necho scanned >> "%s"\nexit 1\n' "$RAN" > "$PLUG/heimdall-deadcode"; chmod +x "$PLUG/heimdall-deadcode"
check "$PLUG/heimdall-claim-check" --repo "$W/repo"
wantnot "its bin/ is not judged by hmd's wiring rules" ran scanned
finish
