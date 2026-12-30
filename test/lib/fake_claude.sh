#!/usr/bin/env bash
# fake_claude.sh <claude's arguments...> -- stands in for the claude process a hook runs under. The argument list is its own, and
# it runs $FAKE_HOOK the way claude runs a hook command (`sh -c`). Start it with argv[0] "claude":
#   ( export FAKE_HOOK='...'; exec -a claude /bin/bash test/lib/fake_claude.sh -p "task" )
# FAKE_KIND, when set, first writes the session record claude keeps: $HMD_CLAUDE_SESSIONS_DIR/<pid>.json with that kind.
[ -z "${FAKE_KIND:-}" ] || printf '{"pid":%s,"kind":"%s"}\n' "$$" "$FAKE_KIND" > "$HMD_CLAUDE_SESSIONS_DIR/$$.json"
/bin/sh -c "$FAKE_HOOK"
exit $?
