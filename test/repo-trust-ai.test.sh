#!/usr/bin/env bash
# test/repo-trust-ai.test.sh: a repository's own files may name the AI its sessions go to. That decides whose servers read the code and the prompts, so another AI
# than the one chosen for this computer takes the person's yes. `local` does not: it keeps everything on this computer.
# budget: 40  (why: five real launcher starts, four of them at a terminal)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=test/lib/repo-trust-fixture.sh
. "$ROOT/test/lib/repo-trust-fixture.sh"
export TERM=xterm-256color ANTHROPIC_API_KEY=sk-ant-not-a-key HEIMDALL_NO_DREAM_SCHEDULE=1 HEIMDALL_NO_STATUSLINE=1
unset HEIMDALL_NO_INTRO
export PATH="$STUBS:$ROOT/bin:$PATH"      # as after an install: hmd's tools are on PATH
build_upstream "$W/upstream"; fresh_clone repo; R="$W/repo"
ASK='Do you trust this repository?'
DOWN_ENTER='\x1b[B\r'

chosen() { # chosen COMPUTER REPOSITORY: what is chosen for this computer (- for nothing) and what the repository's settings name
  if [ "$1" = - ]; then rm -f "$HEIMDALL_HOME/ai-backend"; else printf '%s\n' "$1" > "$HEIMDALL_HOME/ai-backend"; fi
  printf '{"ai_backend": {"selected": "%s"}}\n' "$2" > "$R/.planning/settings.json"
}
active() { ( cd "$R" && "$ROOT/bin/heimdall" backend show ) </dev/null 2>/dev/null | sed -n 's/^active=\([^ ]*\) .*/\1/p'; }
tool() { ( cd "$R" && "$ROOT/bin/heimdall-wrap" default ) </dev/null 2>/dev/null; }
py() { ( cd "$W" && python3 -I -B -c "import sys; sys.path.insert(0, sys.argv[1]); $1" "$ROOT/bin/lib" "$R" ); }
stays_local() { [ "$(py 'import hmd_local_context; print(bool(hmd_local_context.why_local(sys.argv[2])))')" = True ]; }
fixer() { py 'import issue_loop; print(issue_loop._fix_backend(sys.argv[2]))'; }

echo "== not trusted =="
chosen claude-code codex
want    "another AI named by the repository is not used" test "$(active)" = claude-code
want    "nor for a fix the maintainer's loop starts there" test "$(fixer)" = claude-code
chosen - grok
want    "nor when nothing is chosen for this computer" test "$(active)" = claude-code
chosen local claude-code
want    "a computer set to local stays local" test "$(active)" = local
want    "for the calls made outside a session too" stays_local
chosen claude-code local
want    "a repository that asks for local gets it" test "$(active)" = local
want    "for the calls made outside a session too" stays_local
mkdir -p "$R/.heimdall/wrap"; printf 'codex\n' > "$R/.heimdall/wrap/default"
want    "nor does its .heimdall/wrap/default pick the tool that bare hmd starts" test "$(tool)" = claude

echo "== trusted =="
trust_repo "$R"
want    "the tool it names is used" test "$(tool)" = codex
chosen claude-code codex
want    "and the AI" test "$(active)" = codex
want    "for a fix too" test "$(fixer)" = codex
chosen local claude-code
want    "also instead of local" test "$(active)" = claude-code
wantnot "outside a session too" stays_local
rm -rf "$R/.heimdall/wrap"

echo "== which one is started =="
: > "$HEIMDALL_HOME/setup-done"; printf '{"identity": {"persona": "vibe-coder", "onboarded": true}}\n' > "$HEIMDALL_HOME/profile.json"
"$ROOT/bin/heimdall-persona" set coder >/dev/null
chosen claude-code codex
sessions() { grep -oE '^(claude .*--append-system-prompt-file|codex )' "$CLAUDE_LOG" | cut -d' ' -f1 | sort -u | tr '\n' ' '; }
hmd_tty() { local keys="$1"; shift; : > "$CLAUDE_LOG"; ( cd "$R" && python3 -I -B "$ROOT/test/lib/tty_run.py" "$ASK=$keys" -- "$ROOT/bin/heimdall" "$@" ) >"$W/out" 2>&1; }
asked() { grep -cF -- "$ASK" "$W/out"; }
trust_reset; : > "$CLAUDE_LOG"
( cd "$R" && "$ROOT/bin/heimdall" "look at the readme" ) </dev/null >"$W/out" 2>&1
want    "without a terminal: this computer's" test "$(sessions)" = "claude "
want    "and it is said" grep -q 'hmd: this repository is not trusted.*choice of AI' "$W/out"
hmd_tty '\r' "look at the readme"
want    "after a no: this computer's" test "$(sessions)" = "claude "
want    "asked once" test "$(asked)" = 1
trust_reset; hmd_tty "$DOWN_ENTER" "look at the readme"
want    "after a yes: the repository's, in this very start" test "$(sessions)" = "codex "
want    "asked once" test "$(asked)" = 1
trust_reset; hmd_tty "$DOWN_ENTER"
want    "bare hmd too" test "$(sessions)" = "codex "
trust_reset; hmd_tty '\x1b' "look at the readme"
want    "no answer is no yes" test "$(sessions)" = "claude "
want    "and is not asked for twice in one start" test "$(asked)" = 1
finish
