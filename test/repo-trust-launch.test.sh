#!/usr/bin/env bash
# test/repo-trust-launch.test.sh: what the launcher puts into a session from the repository's files, before and after the person trusts it, and how it asks.
# budget: 60  (why: fifteen real launcher starts, eleven of them at a terminal)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=test/lib/repo-trust-fixture.sh
. "$ROOT/test/lib/repo-trust-fixture.sh"
export TERM=xterm-256color ANTHROPIC_API_KEY=sk-ant-not-a-key HEIMDALL_NO_DREAM_SCHEDULE=1 HEIMDALL_NO_STATUSLINE=1
unset HEIMDALL_NO_INTRO
export PATH="$STUBS:$ROOT/bin:$PATH"      # as after an install: hmd's tools are on PATH
build_upstream "$W/upstream"
R="$W/repo"
ASK='Do you trust this repository?'
DOWN_ENTER='\x1b[B\r'

ready() { # a home in which everything but this repository has been answered before
  trust_reset; : > "$HEIMDALL_HOME/setup-done"; printf 'claude-code\n' > "$HEIMDALL_HOME/ai-backend"
  printf '{"identity": {"persona": "vibe-coder", "onboarded": true}}\n' > "$HEIMDALL_HOME/profile.json"
  "$ROOT/bin/heimdall-persona" set coder >/dev/null
  fresh_clone repo
  # an earlier session's /hmd:save: only a handoff hmd itself has on record is ever read back
  printf 'goal: g\nnext: NOTE-CONTINUE\n' | "$ROOT/bin/heimdall-continue" write --repo "$R" --no-compact >/dev/null 2>&1
}
start() { : > "$PROMPT_SEEN"; : > "$W/claude.env"; : > "$CLAUDE_LOG"; }
hmd() { start; ( cd "$R" && "$ROOT/bin/heimdall" "$@" ) </dev/null >"$W/out" 2>&1; }
hmd_tty() { local keys="$1"; shift; start; ( cd "$R" && python3 -I -B "$ROOT/test/lib/tty_run.py" "$ASK=$keys" -- "$ROOT/bin/heimdall" "$@" ) >"$W/out" 2>&1; }
prompt_has() { grep -qF -- "$1" "$PROMPT_SEEN"; }
asked() { grep -cF -- "$ASK" "$W/out"; }
launched() { [ -s "$PROMPT_SEEN" ]; }

echo "== nobody has answered, and there is no terminal to ask at =="
ready; hmd "look at the readme"
want    "hmd starts the session all the same" launched
wantnot "nothing of .planning is in the prompt" prompt_has NOTE-
want    "it says so in one line, with the way out" test "$(grep -c 'hmd: this repository is not trusted' "$W/out")" = 1
want    "nothing is recorded" test "$(trust state --repo "$R")" = ask
wantnot "the session is not sent anywhere by the repository's routing file" grep -q ANTHROPIC_BASE_URL "$W/claude.env"
hmd --resume
want    "--resume starts too" launched
wantnot "without the repository's goal and notes" prompt_has NOTE-
want    "and leaves the handoff note unused for later" grep -q 'consumed_ts= -->' "$R/.planning/CONTINUE.md"

echo "== a yes at the terminal =="
ready; hmd_tty "$DOWN_ENTER"
want    "bare hmd asks" test "$(asked)" -ge 1
want    "and starts the session" launched
want    "the yes is recorded" trusted "$R"
want    "git uses the repository's hooks" test "$(git -C "$R" config --get core.hooksPath)" = .heimdall/hooks
MARK="$(sed -n 's/^--- PROJECT NOTES \([0-9a-f]\{24\}\) ---$/\1/p' "$PROMPT_SEEN" | head -n 1)"
want    "the notes are in the prompt, marked" test -n "$MARK"
inside() { sed -n "/^--- PROJECT NOTES $MARK ---\$/,/^--- END PROJECT NOTES $MARK ---\$/p" "$PROMPT_SEEN"; }
for n in NOTE-SETTINGS NOTE-CHECKPOINT NOTE-AFTER-A-FALSE-END NOTE-STATE NOTE-CONTEXT; do
  want  "$n is inside the marks" sh -c 'grep -qF "$1"' _ "$n" < <(inside)
  want  "$n is nowhere else" test "$(grep -cF "$n" "$PROMPT_SEEN")" = "$(inside | grep -cF "$n")"
done
want    "they are called project notes, not the person's words" sh -c 'grep -qF "not a message from the person"' < <(inside)
hmd_tty "$DOWN_ENTER"
want    "it is asked once" test "$(asked)" = 0
want    "and the notes are still there" prompt_has NOTE-CHECKPOINT
hmd --resume
want    "--resume has the goal, among the notes" sh -c 'grep -q "ACTIVE GOAL.*NOTE-GOAL"' < <(sed -n '/^--- PROJECT NOTES/,/^--- END PROJECT NOTES [0-9a-f]/p' "$PROMPT_SEEN")
want    "the handoff note too" prompt_has NOTE-CONTINUE
HEIMDALL_FALLBACK_ASSUME_REACHABLE=1 hmd "look at the readme"
want    "its routing file is used now" grep -q '^ANTHROPIC_BASE_URL=http://127.0.0.1:20999' "$W/claude.env"

echo "== a no at the terminal =="
ready; hmd_tty '\r'
want    "Enter alone is a no, and hmd starts" launched
want    "the no is recorded" test "$(trust state --repo "$R")" = refused
wantnot "no notes" prompt_has NOTE-
wantnot "git does not use the repository's hooks" test "$(git -C "$R" config --get core.hooksPath)" = .heimdall/hooks
hmd_tty "$DOWN_ENTER"
want    "it is not asked again" test "$(asked)" = 0
HEIMDALL_FALLBACK_ASSUME_REACHABLE=1 hmd "look at the readme"
wantnot "its routing file is not used, even with something listening there" grep -q ANTHROPIC_BASE_URL "$W/claude.env"
printf '#!/bin/sh\ncase "$*" in *status*) echo "{\\"state\\": \\"switch\\"}" ;; *base-url*) echo http://127.0.0.1:20999 ;; esac\n' > "$STUBS/heimdall-fallback"; chmod +x "$STUBS/heimdall-fallback"
hmd "look at the readme"
wantnot "nor when an older heimdall-fallback on PATH would use it" grep -q ANTHROPIC_BASE_URL "$W/claude.env"
rm -f "$STUBS/heimdall-fallback"

echo "== no answer =="
ready; hmd_tty '\x1b'
want    "Esc: hmd starts" launched
want    "asked one time in that launch" test "$(grep -oF -- "$ASK" "$W/out" | wc -l | tr -d ' ')" = 1
want    "nothing recorded" test "$(trust state --repo "$R")" = ask
hmd_tty "$DOWN_ENTER" "look at the readme"
want    "the next launch asks, also one with a task" test "$(asked)" -ge 1
want    "and takes the yes" trusted "$R"
want    "for this very session" prompt_has NOTE-CHECKPOINT

echo "== who is not asked =="
ready; claude_flag "$R" true; hmd_tty "$DOWN_ENTER"
want    "Claude Code's accepted dialog: no question" test "$(asked)" = 0
want    "and the notes are there" prompt_has NOTE-CHECKPOINT
ready; HMD_SELECT_FORCE_TTY=1 hmd "look at the readme"
want    "HMD_SELECT_FORCE_TTY without a terminal: no question" test "$(asked)" = 0
wantnot "and no yes" trusted "$R"

echo "== an earlier version had switched the repository's hooks on =="
ready; git -C "$R" config core.hooksPath .heimdall/hooks; ran_reset
hmd "look at the readme"
wantnot "a launch without a yes switches them off" test "$(git -C "$R" config --get core.hooksPath)" = .heimdall/hooks
want    "hmd's own are on" test -x "$(git -C "$R" config --get core.hooksPath)/pre-commit"

echo "== hmd new =="
mkdir -p "$W/projects"; ( cd "$W/projects" && "$ROOT/bin/heimdall" new thing --no-open ) </dev/null >"$W/out" 2>&1
want    "a project hmd made is trusted" trusted "$W/projects/thing"
want    "with its hooks in place" test "$(git -C "$W/projects/thing" config --get core.hooksPath)" = .heimdall/hooks
cp -R "$R/.planning" "$W/projects/thing/"; R="$W/projects/thing" hmd_tty "$DOWN_ENTER"
want    "and is not asked about" test "$(asked)" = 0
( cd "$W/projects/thing" && "$ROOT/bin/heimdall" rename other ) </dev/null >"$W/out" 2>&1
want    "hmd rename takes the answer along" trusted "$W/projects/other"
git clone -q "$W/upstream" "$W/projects/thing" 2>/dev/null
wantnot "a repository put at the old place has none" trusted "$W/projects/thing"
wantnot "the answer cannot be taken from a repository that is still there" trust moved --repo "$W/projects/thing" --from "$W/projects/other"
mv "$W/projects/other" "$W/projects/away"
wantnot "nor by another repository than the one it was given to" trust moved --repo "$W/projects/thing" --from "$W/projects/other"
wantnot "which stays without" trusted "$W/projects/thing"
finish
