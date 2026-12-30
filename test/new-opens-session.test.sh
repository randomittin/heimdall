#!/usr/bin/env bash
# budget: 60 -- about thirty launcher runs, most of them under a real pty (python3 pty), each a second or two of launcher setup before the stub CLI
# test/new-opens-session.test.sh — `hmd new` opens the chosen backend's session in the project it made.
#
# WHAT THIS GATES (one scenario per journey, the real launcher end to end):
#   1. At a terminal `hmd via X new [name] ["task"]` (and plain `hmd new`) creates the project and starts X IN it, with the task if one
#      was given; the session's end prints the project path and its `cd` line once. claude-code, agy, cursor-cli, codex, grok, local.
#   2. Without a terminal nothing opens: create, print, exit 0. With a task, the one-shot form runs in the new directory.
#   3. `--no-open` only creates. Inside a git repository the project goes beside it, never inside.
#   4. A missing backend CLI, or a task holding a credential, is said before anything is created. Odd names are still rejected.
#   5. The environment points at the new project, and the task goes to the first session only, never to a restart.
# HERMETIC: scratch HOME/HEIMDALL_HOME, every AI CLI a recording stub, the local model server test/lib/fake_llama.py, no network.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
# shellcheck source=lib/net-default-guard.sh
. "$REPO/test/lib/net-default-guard.sh"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf "  \033[32mPASS\033[0m %s\n" "$1"; }
bad() { FAIL=$((FAIL+1)); printf "  \033[31mFAIL\033[0m %s\n" "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2" >&2; }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got [$2] want [$3]"; fi; }
has()   { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "missing [$3] in: $2" ;; esac; }
hasnt() { case "$2" in *"$3"*) bad "$1" "unexpected [$3] in: $2" ;; *) ok "$1" ;; esac; }

T="$(mktemp -d "${TMPDIR:-/tmp}/hmd-newopen.XXXXXX")" || exit 1
T="$(cd "$T" && pwd -P)"
LLAMA_PID=""
cleanup() {
  if [ -n "$LLAMA_PID" ]; then kill "$LLAMA_PID" 2>/dev/null; wait "$LLAMA_PID" 2>/dev/null; fi
  rm -rf "$T" 2>/dev/null || true
}
trap cleanup EXIT

HOME_DIR="$T/home"; PLUG="$T/plugin"; STUBS="$T/stubs"; W="$T/work"; LOG="$T/launches.log"; OUT="$T/out.txt"
mkdir -p "$HOME_DIR/.heimdall" "$PLUG/bin" "$PLUG/.claude-plugin" "$STUBS" "$W"
cp -R "$REPO/bin/." "$PLUG/bin/"
cp "$REPO/.claude-plugin/plugin.json" "$PLUG/.claude-plugin/"
: > "$PLUG/.setup-done"
HMD="$PLUG/bin/heimdall"

# One stub under every CLI's name: it records where it was really started, what it was handed, and ends with STUB_EXIT.
cat > "$STUBS/claude" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in --version|-v|version|plugins|plugin|mcp) exit 0 ;; esac
{
  printf '== LAUNCH %s\n' "${0##*/}"
  printf 'CWD<%s>\nPWD<%s>\nTOP<%s>\n' "$(pwd -P)" "$PWD" "$(git rev-parse --show-toplevel 2>/dev/null)"
  printf 'ROOT<%s>\nPROJECT<%s>\nTASKENV<%s>\n' "${HEIMDALL_REPO_ROOT:-}" "${HMD_PROJECT:-}" "${HMD_NEW_SESSION_TASK:-}"
  for a in "$@"; do printf 'ARG<%s>\n' "$a"; done
  printf '== END\n'
} >> "$STUB_LOG"
for a in "$@"; do [ "$a" != -p ] || printf '{"type":"result","result":"stub done","usage":{}}\n'; done
exit "${STUB_EXIT:-0}"
EOF
chmod +x "$STUBS/claude"
for n in agy cursor-agent codex grok; do cp "$STUBS/claude" "$STUBS/$n"; done

# the pty runner: the launcher gets a real tty on stdin, stdout and stderr
cat > "$T/pty-run.py" <<'EOF'
import os
import pty
import select
import signal
import subprocess
import sys
import time

timeout_s, out_path = float(sys.argv[1]), sys.argv[2]
master, slave = pty.openpty()
proc = subprocess.Popen(sys.argv[3:], stdin=slave, stdout=slave, stderr=slave, close_fds=True, start_new_session=True)
os.close(slave)
chunks, deadline, rc = [], time.time() + timeout_s, None
while True:
    if rc is None:
        rc = proc.poll()
    if select.select([master], [], [], 0.05)[0]:
        try:
            data = os.read(master, 65536)
        except OSError:
            data = b""
        if data:
            chunks.append(data)
        elif rc is not None:
            break
        else:
            time.sleep(0.05)
    elif rc is not None:
        break
    if time.time() > deadline:
        os.killpg(proc.pid, signal.SIGKILL)
        rc = proc.wait()
        chunks.append(b"\n[pty-run: timed out]\n")
        break
with open(out_path, "wb") as f:
    f.write(b"".join(chunks))
sys.exit(128 - rc if rc < 0 else rc)
EOF

BASEENV=(PATH="$STUBS:$PATH" HOME="$HOME_DIR" HEIMDALL_HOME="$HOME_DIR/.heimdall" TERM=dumb ANTHROPIC_API_KEY=sk-ant-new-opens-probe
         HEIMDALL_NO_INTRO=1 HEIMDALL_NO_UPDATE_CHECK=1 HEIMDALL_NO_AUTOUPDATE=1 HEIMDALL_NO_REUSE_METRIC=1 HEIMDALL_NO_MODULES=1
         HEIMDALL_NO_TEAM_AUTOSHARE=1 HEIMDALL_NO_AGY_SIDECAR=1 HMD_HEADROOM_DISABLE=1
         HEIMDALL_DEFAULT_CP_URL="${HEIMDALL_DEFAULT_CP_URL:-}" STUB_LOG="$LOG")

# run tty|plain <dir> [VAR=value ...] -- hmd-args...: RC is the exit status, $OUT what was printed (no escape codes), $LOG what the stubs saw
run() {
  local mode="$1" dir="$2" extra=()
  shift 2
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do extra+=("$1"); shift; done
  shift
  : > "$LOG"; : > "$T/raw.txt"
  if [ "$mode" = tty ]; then
    ( cd "$dir" && env -i "${BASEENV[@]}" ${extra[@]+"${extra[@]}"} python3 -I "$T/pty-run.py" 60 "$T/raw.txt" "$HMD" "$@" )
  else
    ( cd "$dir" && env -i "${BASEENV[@]}" ${extra[@]+"${extra[@]}"} perl -e 'alarm shift; exec @ARGV' 60 "$HMD" "$@" </dev/null >"$T/raw.txt" 2>&1 )
  fi
  RC=$?
  perl -pe 's/\e\[[0-9;?]*[A-Za-z]//g; s/\r//g' "$T/raw.txt" > "$OUT"
}
out() { cat "$OUT"; }
blocks() { sed -n "/^== LAUNCH $1\$/,/^== END\$/p" "$LOG"; }
launches() { grep -c '^== LAUNCH' "$LOG" | tr -d ' '; }
cd_lines() { grep -cF "cd \"$1\"" "$OUT" | tr -d ' '; }
TASK="build a todo app"

echo "== agy: create and open in the new directory =="
run tty "$W" -- via agy new shop
S="$(blocks agy)"
expect "agy new shop: exit 0" "$RC" 0
if [ -d "$W/shop/.git" ]; then ok "shop is a git repo"; else bad "shop is a git repo" "$(out)"; fi
has "agy was started in the new directory" "$S" "CWD<$W/shop>"
has "PWD points at the new directory" "$S" "PWD<$W/shop>"
has "agy sees the new repo as its project (what the roster goes by)" "$S" "TOP<$W/shop>"
has "the heimdall agent session, as hmd via agy opens it" "$S" $'ARG<--agent>\nARG<heimdall>'
hasnt "no task, no initial prompt" "$S" "ARG<-i>"
expect "the cd line is printed once" "$(cd_lines "$W/shop")" 1
hasnt "no 'Next:' line before the session" "$(out)" "Next: cd"

echo "== agy with a task: the session begins with it =="
run tty "$W" HEIMDALL_REPO_ROOT="$T/old" HMD_PROJECT=oldproject -- via agy new shop2 "$TASK"
S="$(blocks agy)"
has "the task is agy's interactive first prompt" "$S" $'ARG<-i>\nARG<build a todo app>'
hasnt "interactive, not one-shot" "$S" "ARG<-p>"
has "HEIMDALL_REPO_ROOT points at the new project" "$S" "ROOT<$W/shop2>"
has "a stale HMD_PROJECT is dropped" "$S" "PROJECT<>"
has "the task does not stay in the session's environment" "$S" "TASKENV<>"

echo "== one argument with spaces is a task, not a name =="
W3="$T/w3"; mkdir -p "$W3"
run tty "$W3" -- new "$TASK"
D="$(find "$W3" -mindepth 1 -maxdepth 1 -type d -name 'hmd-project-*' | head -1)"
if [ -n "$D" ]; then ok "a default dated project"; else bad "a default dated project" "$(out)"; fi
if [ -f "$D/.heimdall/pending-rename" ]; then ok "marked pending rename"; else bad "marked pending rename"; fi
S="$(blocks claude)"
has "claude started in it" "$S" "CWD<$D>"
has "claude's first prompt is the task" "$S" $'ARG<-->\nARG<build a todo app>'
has "with the heimdall preamble" "$S" "ARG<--append-system-prompt-file>"
expect "cd line once" "$(cd_lines "$D")" 1

echo "== plain hmd new at a terminal: the default backend, no task =="
run tty "$W" -- new plainshop
S="$(blocks claude)"
has "claude started in plainshop" "$S" "CWD<$W/plainshop>"
hasnt "no initial prompt" "$S" "ARG<-->"

echo "== a session that fails still says where the project is =="
run tty "$W" STUB_EXIT=7 HMD_AUTO_RESTART=off -- via agy new shop-exit "$TASK"
expect "the session's exit status is passed on" "$RC" 7
has "the task reaches an unsupervised session too" "$(blocks agy)" $'ARG<-i>\nARG<build a todo app>'
expect "cd line once after a failed session" "$(cd_lines "$W/shop-exit")" 1

echo "== no terminal: create only, as before =="
run plain "$W" -- via agy new piped
expect "exit 0" "$RC" 0
expect "no session" "$(launches)" 0
has "created and printed" "$(out)" "Created project: $W/piped"
has "the next step is printed" "$(out)" "Next: cd \"$W/piped\""

echo "== no terminal with a task: the one-shot form, in the new directory =="
run plain "$W" -- via agy new piped-task "$TASK"
S="$(blocks agy)"
expect "exit 0" "$RC" 0
has "ran in the new directory" "$S" "CWD<$W/piped-task>"
has "the one-shot run carries the task" "$S" "$TASK"
expect "cd line once" "$(cd_lines "$W/piped-task")" 1
run plain "$W" -- new piped-claude "$TASK"
S="$(blocks claude)"
has "the default backend's one-shot runs in the new directory" "$S" "CWD<$W/piped-claude>"
has "as claude -p" "$S" "ARG<-p>"

echo "== --no-open only creates =="
run tty "$W" -- via agy new quiet --no-open
expect "exit 0" "$RC" 0
expect "no session" "$(launches)" 0
has "the next step is printed" "$(out)" "Next: cd \"$W/quiet\""

echo "== inside a git repository: beside it, never nested =="
R="$T/rw/repo"; mkdir -p "$R/sub"; git -C "$R" init -q
run tty "$R/sub" -- via agy new beside
expect "exit 0" "$RC" 0
if [ -d "$T/rw/beside/.git" ] && [ ! -e "$R/beside" ] && [ ! -e "$R/sub/beside" ]; then ok "created beside the repo"; else bad "created beside the repo" "$(out)"; fi
has "and it says so" "$(out)" "beside"
has "agy started there" "$(blocks agy)" "CWD<$T/rw/beside>"
run tty "$R" -- via agy new dirflag --dir "$R/sub"
expect "--dir inside a repo still errors" "$RC" 1
if [ ! -e "$R/sub/dirflag" ]; then ok "nothing created"; else bad "nothing created"; fi
mkdir -p "$T/outer/inner"; git -C "$T/outer" init -q; git -C "$T/outer/inner" init -q
run tty "$T/outer/inner" -- via agy new nestme
expect "parent also in a repo: the error stays" "$RC" 1
if [ ! -e "$T/outer/nestme" ]; then ok "nothing created"; else bad "nothing created"; fi

echo "== a backend that is not installed is said before anything is created =="
run tty "$W" HMD_AGY_BIN="$T/nowhere/agy" -- via agy new ghost
if [ "$RC" -ne 0 ]; then ok "it fails"; else bad "it fails" "$(out)"; fi
if [ ! -e "$W/ghost" ]; then ok "nothing left behind"; else bad "nothing left behind"; fi
has "with how to get it" "$(out)" "antigravity.google"
run plain "$W" HMD_CODEX_BIN="$T/nowhere/codex" -- -b codex new ghost2 "$TASK"
if [ "$RC" -ne 0 ] && [ ! -e "$W/ghost2" ]; then ok "a one-shot run too"; else bad "a one-shot run too" "$(out)"; fi
has "codex: how to get it" "$(out)" "@openai/codex"

echo "== a credential in the task is refused before anything is created =="
TOKEN="ghp_$(printf 'a%.0s' {1..36})"
run tty "$W" -- via agy new leaky "use $TOKEN to deploy"
if [ "$RC" -ne 0 ] && [ ! -e "$W/leaky" ]; then ok "refused, nothing created"; else bad "refused, nothing created" "$(out)"; fi
expect "no session" "$(launches)" 0

echo "== every backend =="
for spec in claude-code:claude cursor-cli:cursor-agent codex:codex grok:grok; do
  b="${spec%%:*}"; cli="${spec##*:}"
  run tty "$W" -- -b "$b" new "be-$b" "$TASK"
  S="$(blocks "$cli")"
  has "$b: started in the new directory" "$S" "CWD<$W/be-$b>"
  case "$b" in
    claude-code) has "$b: the task is the first prompt" "$S" $'ARG<-->\nARG<build a todo app>' ;;
    grok) has "$b: the task is the first prompt" "$S" "ARG<build a todo app>" ;;
    *) has "$b: the task follows the preamble in the one prompt" "$S" $'\nTask: build a todo app>' ;;
  esac
  expect "$b: cd line once" "$(cd_lines "$W/be-$b")" 1
done

run tty "$W" -- via grok new be-grok-bare
has "grok with no task and no model flag starts a session too" "$(blocks grok)" "CWD<$W/be-grok-bare>"

echo "== local =="
python3 -I "$REPO/test/lib/fake_llama.py" --port-file "$T/port" --log "$T/llama.jsonl" & LLAMA_PID=$!
for _ in $(seq 1 200); do [ -s "$T/port" ] && break; sleep 0.05; done
printf '{"base_url": "http://127.0.0.1:%s"}\n' "$(cat "$T/port")" > "$HOME_DIR/.heimdall/local.json"
run tty "$W" -- via local new be-local "$TASK"
S="$(blocks claude)"
has "local: claude behind the gateway, in the new directory" "$S" "CWD<$W/be-local>"
has "local: the task is the first prompt" "$S" $'ARG<-->\nARG<build a todo app>'
printf '{"base_url": "http://127.0.0.1:1"}\n' > "$HOME_DIR/.heimdall/local.json"
run tty "$W" -- via local new ghost-local
if [ "$RC" -ne 0 ] && [ ! -e "$W/ghost-local" ]; then ok "local with no model server: nothing left behind"; else bad "local with no model server: nothing left behind" "$(out)"; fi

echo "== odd names are still rejected =="
for bad_name in 'a/b' '..' '-bad' '.hidden' 'a;b' 'a$b'; do
  run tty "$W" -- via agy new "$bad_name"
  expect "'$bad_name' rejected (exit 2)" "$RC" 2
done
run tty "$W" -- via agy new "bad name" "$TASK"
expect "a name with spaces before a task is rejected" "$RC" 2
expect "no session for a rejected name" "$(launches)" 0

echo "== the task goes to the first start only =="
got="$(bash -c '. "$1"
  _HMD_SV_BACKEND=claude-code; _HMD_SV_ARGS=(--agent heimdall); HMD_NEW_SESSION_TASK="build it"
  _hmd_sv_take_task; echo "env=[${HMD_NEW_SESSION_TASK:-}]"
  _hmd_sv_first_args; printf "%s|" "${_HMD_SV_FIRST[@]}"; echo
  _hmd_sv_first_args; printf "%s|" "${_HMD_SV_FIRST[@]}"; echo
  printf "%s|" "${_HMD_SV_ARGS[@]}"; echo' _ "$REPO/bin/lib/hmd_supervise.sh" 2>&1)"
expect "a restart or a switch reuses the arguments without it" "$got" $'env=[]\n--agent|heimdall|--|build it|\n--agent|heimdall|\n--agent|heimdall|'

echo "== help =="
run plain "$W" -- new --help
has "new --help documents --no-open" "$(out)" "--no-open"
run plain "$W" -- --help
has "hmd --help lists the task form" "$(out)" 'new [name] ["task"]'

printf '\n  %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
