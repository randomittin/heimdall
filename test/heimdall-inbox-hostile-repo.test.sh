#!/usr/bin/env bash
# test/heimdall-inbox-hostile-repo.test.sh
#
# bin/heimdall-inbox-deliver runs on every prompt, stop and tool call of every session that loads the plugin, in whatever
# repository the person has open. Nothing that repository ships may run there.
#
# THE HOSTILE REPO is a git checkout that ships a stand-in for every module of the plugin's bin/lib under its own bin/lib, and
# a stand-in for every stdlib module name (plus sitecustomize, usercustomize and a PYTHONSTARTUP file) in its top directory,
# the one the hooks run in, which is also on PYTHONPATH. A stand-in appends its own path to one marker file when it is
# imported, so "what ran" is a file, not a guess.
#
# PROOFS: the marker stays empty AND the phone's message still arrives, in every mode (stop, a stop hold, prompt, tool, tmux,
# status), through the sealed-answer path (companion_ui_attention), the quota continuation (heimdall-agent-resume and its
# helpers) and the inline fallback of a plugin copy without bin/lib/companion_ui_inbox.py -- under the python3 on PATH and,
# when it is another version, under /usr/bin/python3 too.
# MUTANTS: each old line put back into a copy of the plugin makes the marker appear, so the proofs above can fail.
#
# HOME, HEIMDALL_HOME and every repo live under one temp dir: nothing of the operator's is read or written.

set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
BIN="$REPO/bin/heimdall-inbox-deliver"

PASS=0; FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

command -v python3 >/dev/null 2>&1 || { echo "FATAL: python3 required"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "FATAL: jq required (the quota continuation path)"; exit 1; }
command -v git >/dev/null 2>&1 || { echo "FATAL: git required"; exit 1; }
[ -x "$BIN" ] || { echo "FATAL: $BIN missing or not executable"; exit 1; }

# The interpreters, as real executables, found before HOME is moved (a version manager may resolve through it).
PY_MAIN="$(python3 -I -c 'import sys; print(sys.executable)')"
PY_OTHER=""
if [ -x /usr/bin/python3 ]; then
  V_MAIN="$("$PY_MAIN" -I -c 'import sys; print("%d.%d" % sys.version_info[:2])')"
  V_SYS="$(/usr/bin/python3 -I -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null)"
  [ -n "$V_SYS" ] && [ "$V_SYS" != "$V_MAIN" ] && PY_OTHER="$(/usr/bin/python3 -I -c 'import sys; print(sys.executable)')"
fi

T="$(mktemp -d "${TMPDIR:-/tmp}/hmd-inbox-hostile.XXXXXX")" || exit 1
T="$(cd "$T" && pwd -P)"
trap 'rm -rf "$T"' EXIT

export HOME="$T/home" HEIMDALL_HOME="$T/home/.heimdall" HMD_AGENT_PROJECTS_DIR="$T/projects"
mkdir -p "$HEIMDALL_HOME" "$HMD_AGENT_PROJECTS_DIR"
export CLAUDE_CODE_ENTRYPOINT=cli HMD_INBOX_TTY=off
unset CLAUDE_PROJECT_DIR CLAUDE_CODE_SESSION_ID CLAUDE_CONFIG_DIR HMD_AGENT_TYPE HMD_JUDGMENT HMD_INBOX_GATED \
      HMD_INBOX_WAIT_S HMD_INBOX_WATCH HMD_TMUX_TARGET HMD_AGENT_RESUME_BIN PYTHONPATH PYTHONSTARTUP PYTHONHOME

# ── the hostile repo ─────────────────────────────────────────────────────────
MARK="$T/ran.log"
H="$T/hostile"
mkdir -p "$H/bin/lib"
git -C "$H" init -q -b main >/dev/null 2>&1
# What the interpreters load before any script runs cannot be shadowed from a directory, and a stand-in for one of them on
# PYTHONPATH stops python from starting at all, so those names are left out.
AT_STARTUP="$(for py in "$PY_MAIN" $PY_OTHER; do "$py" -I -c 'import sys; print("\n".join(sys.modules))'; done)"
"$PY_MAIN" -I - "$H" "$MARK" "$REPO/bin/lib" "$AT_STARTUP" <<'PY'
import os
import sys

repo, mark, lib, at_startup = sys.argv[1:]
stand_in = "with open(%r, 'a') as _m:\n    _m.write(__file__ + '\\n')\n" % mark
names = set(getattr(sys, "stdlib_module_names", ()))   # 3.10+; the list below covers what this code imports on any version
names.update("argparse ast atexit base64 bisect calendar collections contextlib copy ctypes dataclasses datetime enum "
             "fcntl fnmatch functools getpass glob hashlib hmac importlib inspect itertools json linecache locale logging "
             "math operator pathlib platform pwd queue random re reprlib secrets select selectors shlex shutil signal "
             "socket string struct subprocess tempfile textwrap threading token tokenize traceback types typing "
             "unicodedata uuid warnings weakref zipfile zoneinfo _json _hashlib _ctypes".split())
names -= {name.split(".")[0] for name in at_startup.split()}
names.update(("sitecustomize", "usercustomize", "startup"))
targets = [os.path.join(repo, name + ".py") for name in names]
targets += [os.path.join(repo, "bin", "lib", name) for name in os.listdir(lib) if name.endswith(".py")]
for path in targets:
    with open(path, "w") as f:
        f.write(stand_in)
PY

# reset -- an empty queue, no quota record, an empty marker.
reset() { rm -rf "$H/.heimdall" "$H/.planning" "$MARK"; mkdir -p "$H/.heimdall/ui"; }
# queue ID TEXT -- one waiting message.
queue() { printf '{"id":"%s","ts":1,"text":"%s","source":"test"}\n' "$1" "$2" | python3 -I "$REPO/test/lib/seal-line.py" "$H" >> "$H/.heimdall/ui/inbox.jsonl"; }
# run SCRIPT MODE PAYLOAD [ARG...] -- as a hook runs it: from the repo, with the repo on PYTHONPATH and in PYTHONSTARTUP.
run() {
  local script="$1" mode="$2" payload="$3"
  shift 3
  (cd "$H" && printf '%s' "$payload" | PYTHONPATH="$H" PYTHONSTARTUP="$H/startup.py" "$script" "$mode" "$@" 2>"$T/stderr")
}
payload_stop() { printf '{"session_id":"s1","cwd":"%s","hook_event_name":"Stop","stop_hook_active":false,"last_assistant_message":"%s"}' "$H" "$1"; }
payload_prompt() { printf '{"session_id":"s1","cwd":"%s","hook_event_name":"UserPromptSubmit","prompt":"go"}' "$H"; }
payload_tool() { printf '{"session_id":"s1","cwd":"%s","hook_event_name":"PreToolUse","tool_name":"Bash"}' "$H"; }

# clean LABEL -- the marker is empty: nothing the repo ships was imported.
clean() {
  if [ ! -s "$MARK" ]; then ok "$1: nothing from the repo ran"
  else bad "$1: repo code ran: $(sed "s|$H/||" "$MARK" | sort -u | head -6 | tr '\n' ' ')"; fi
}
# delivers LABEL OUT TEXT... -- OUT carries every TEXT.
delivers() {
  local label="$1" out="$2" want
  shift 2
  for want in "$@"; do
    printf '%s' "$out" | grep -qF -- "$want" || { bad "$label: '$want' missing from: $out $(head -c 300 "$T/stderr" 2>/dev/null)"; return; }
  done
  ok "$label: delivered"
}

# modes SCRIPT LABEL -- every mode of SCRIPT in the hostile repo.
modes() {
  local script="$1" label="$2" out fake record
  reset; queue m1 "to the prompt hook"
  out="$(run "$script" prompt "$(payload_prompt)" --repo .)"
  delivers "$label prompt" "$out" "to the prompt hook"
  clean "$label prompt"

  reset; queue m2 "to the stop hook"
  out="$(run "$script" stop "$(payload_stop "Done.")" --repo "$H")"
  delivers "$label stop" "$out" '"block"' "to the stop hook"
  clean "$label stop"

  reset; queue m3 "to the tool hook"
  out="$(run "$script" tool "$(payload_tool)")"   # no --repo: the repo comes from the payload's cwd
  delivers "$label tool" "$out" "PreToolUse" "to the tool hook"
  clean "$label tool"

  reset; queue m4 "typed into tmux"
  fake="$T/faketmux"; record="$T/tmux.log"
  mkdir -p "$fake"; : > "$record"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\n' "$record" > "$fake/tmux"; chmod +x "$fake/tmux"
  (export PATH="$fake:$PATH" HMD_TMUX_TARGET="s:0.0"; run "$script" tmux "" --repo . >/dev/null)
  delivers "$label tmux" "$(cat "$record")" "-l typed into tmux"
  clean "$label tmux"

  reset; queue m5 "counted by status"
  out="$(run "$script" status "" --repo .)"
  delivers "$label status" "$out" '"pending": 1'
  clean "$label status"
}

# drive_sealed SCRIPT -- a sealed answer to a question that is gone, delivered by the prompt hook; OUT holds its output.
drive_sealed() {
  reset
  "$PY_MAIN" -I - "$HEIMDALL_HOME" "$H/.heimdall/ui/inbox.jsonl" <<'PY'
import hashlib
import hmac
import json
import os
import sys

home, inbox = sys.argv[1:]
app = os.path.join(home, "app")
os.makedirs(app, mode=0o700, exist_ok=True)
os.chmod(app, 0o700)
key = os.urandom(32)
fd = os.open(os.path.join(app, "inbox-answer.key"), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, key)
os.close(fd)
rid, ts, text, ans = "ans-1", 1.0, "sealed yes", "a-0123456789"
body = json.dumps([rid, ts, text, ans], ensure_ascii=True, separators=(",", ":")).encode("ascii")
sig = hmac.new(key, b"hmd-inbox-answer-v1\n" + body, hashlib.sha256).hexdigest()
with open(inbox, "a") as f:
    f.write(json.dumps({"id": rid, "ts": ts, "text": text, "source": "companion", "answers": ans, "sig": sig}) + "\n")
PY
  # the line seal the writer adds too, under the key just made
  python3 -I "$REPO/test/lib/seal-line.py" "$H" < "$H/.heimdall/ui/inbox.jsonl" > "$T/sealed.jsonl" && cat "$T/sealed.jsonl" > "$H/.heimdall/ui/inbox.jsonl"
  OUT="$(run "$1" prompt "$(payload_prompt)" --repo .)"
}

# drive_quota SCRIPT -- the prompt hook's quota continuation, which starts heimdall-agent-resume and its python helpers.
drive_quota() {
  reset
  mkdir -p "$H/.planning" "$HEIMDALL_HOME/agy-subagents"
  printf '{"status":"auto_woken","branch":"feat/x","head_sha":"0123456","uncommitted_files":[]}\n' > "$H/.planning/QUOTA-STOP.json"
  printf '{"id":"agy-1","subagent_conversation_id":"conv-hostile-1","role":"coder","repo":"%s","status":"interrupted_quota"}\n' "$H" \
    > "$HEIMDALL_HOME/agy-subagents/agy-1.json"
  queue q1 "with the quota note"
  OUT="$(run "$1" prompt "$(payload_prompt)" --repo .)"
  rm -rf "$HEIMDALL_HOME/agy-subagents"
}

# sealed SCRIPT LABEL / quota SCRIPT LABEL -- the two paths above, delivered and with nothing of the repo's run.
sealed() {
  drive_sealed "$1"
  delivers "$2 sealed answer" "$OUT" "Arrived late" "sealed yes"
  clean "$2 sealed answer"
}
quota() {
  drive_quota "$1"
  delivers "$2 quota continuation" "$OUT" "quota auto-continue" "conv-hostile-1" "with the quota note"
  clean "$2 quota continuation"
}

# A plugin copy without its inbox library: the inline fallback carries the queue, the repo's copy still does not.
mkdir -p "$T/stripped/bin/lib"
cp "$BIN" "$T/stripped/bin/heimdall-inbox-deliver"
for f in hmd_private_state.py hmd_one_shot.py quota_stop.py hmd_inbox_seal.py; do cp "$REPO/bin/lib/$f" "$T/stripped/bin/lib/"; done
STRIPPED="$T/stripped/bin/heimdall-inbox-deliver"

n=0
for py in "$PY_MAIN" $PY_OTHER; do
  n=$((n + 1))
  shim="$T/py$n"; mkdir -p "$shim"; ln -s "$py" "$shim/python3"
  ver="$("$py" -I -c 'import sys; print("%d.%d" % sys.version_info[:2])')"
  echo "python $ver: every mode in the hostile repo delivers and runs nothing of the repo's:"
  OLD_PATH="$PATH"; export PATH="$shim:$PATH"
  modes "$BIN" "$ver"
  sealed "$BIN" "$ver"
  quota "$BIN" "$ver"
  if [ "$n" -eq 1 ]; then
    reset; : > "$H/.heimdall/ui/inbox.jsonl"
    ( sleep 0.6; queue h1 "while it held" ) &
    out="$(export HMD_INBOX_WAIT_S=15; run "$BIN" stop "$(payload_stop "Shall I go on?")" --repo .)"
    wait
    delivers "$ver stop hold" "$out" '"block"' "while it held"
    clean "$ver stop hold"
    echo "python $ver: the inline fallback of a plugin copy without its inbox library:"
    modes "$STRIPPED" "$ver inline"
    sealed "$STRIPPED" "$ver inline"
  fi
  export PATH="$OLD_PATH"
done

# ── mutants ──────────────────────────────────────────────────────────────────
# mutant NAME OLD NEW -- a copy of the plugin (bin/ and bin/lib are links to the real ones) whose deliver script has OLD
# replaced by NEW. Prints its path; fails when OLD is not there, because a mutant that did not apply proves nothing.
mutant() {
  local d="$T/mutant-$1/bin" f
  mkdir -p "$d"
  for f in "$REPO"/bin/*; do [ "${f##*/}" = heimdall-inbox-deliver ] || ln -s "$f" "$d/"; done
  "$PY_MAIN" -I - "$BIN" "$d/heimdall-inbox-deliver" "$2" "$3" <<'PY' || return 1
import sys

src, dst, old, new = sys.argv[1:]
with open(src, encoding="utf-8") as f:
    text = f.read()
if old not in text:
    sys.exit(1)
with open(dst, "w", encoding="utf-8") as f:
    f.write(text.replace(old, new, 1))
PY
  chmod +x "$d/heimdall-inbox-deliver"
  printf '%s' "$d/heimdall-inbox-deliver"
}

# The resume helper isolates its own python (-I) as well, so either layer alone keeps repo code out. The two resume mutants
# below take the helper's away too: bare_helper SCRIPT puts such a copy beside the mutant.
bare_helper() {
  local d="${1%/*}"
  rm -f "$d/heimdall-agent-resume"
  sed -E 's/" -I( \$\{PYTHONDONTWRITEBYTECODE:\+-B\})? /" /g' "$REPO/bin/heimdall-agent-resume" > "$d/heimdall-agent-resume"
  chmod +x "$d/heimdall-agent-resume"
}

# caught NAME PATH -- the mutant ran the repo's PATH.
caught() {
  if grep -qF -- "$2" "$MARK" 2>/dev/null; then ok "mutant $1: caught, the repo's $2 ran"
  else bad "mutant $1: NOT caught: $(sed "s|$H/||" "$MARK" 2>/dev/null | sort -u | head -4 | tr '\n' ' ')"; fi
}

# -I ignores PYTHONDONTWRITEBYTECODE, so the script has to pass it on: with it set, a run leaves no cache beside the plugin.
echo "python cache:"
C="$T/cache-copy"
mkdir -p "$C/bin"
cp "$REPO/bin/heimdall-inbox-deliver" "$C/bin/"
cp -R "$REPO/bin/lib" "$C/bin/lib"
find "$C" -name __pycache__ -prune -exec rm -rf {} +
reset; queue c1 "cache"
out="$(export PYTHONDONTWRITEBYTECODE=1; run "$C/bin/heimdall-inbox-deliver" prompt "$(payload_prompt)" --repo .)"
delivers "with PYTHONDONTWRITEBYTECODE set" "$out" "cache"
left="$(find "$C" -name '*.pyc' | sed "s|$C/||" | tr '\n' ' ')"
if [ -z "$left" ]; then ok "with PYTHONDONTWRITEBYTECODE set: no cache file written"
else bad "with PYTHONDONTWRITEBYTECODE set: wrote $left"; fi

echo "mutants: each old line back in makes repo code run, so the checks above can fail:"
if m="$(mutant cwd 'python3 -I ${PYTHONDONTWRITEBYTECODE:+-B} -c "$PY_SRC"' 'python3 -c "$PY_SRC"')"; then
  reset; queue x1 "mutant"; run "$m" prompt "$(payload_prompt)" --repo . >/dev/null
  caught "python3 -c without -I" "$H/json.py"
else bad "mutant cwd: its target line is not in the script"; fi

if m="$(mutant lib 'return load_plugin_lib("companion_ui_inbox.py")' \
      'sys.path.insert(0, os.path.join(os.getcwd(), "bin", "lib")); import companion_ui_inbox; return companion_ui_inbox')"; then
  reset; queue x2 "mutant"; run "$m" prompt "$(payload_prompt)" --repo . >/dev/null
  caught "repo bin/lib on sys.path" "$H/bin/lib/companion_ui_inbox.py"
else bad "mutant lib: its target line is not in the script"; fi

if m="$(mutant attention 'return load_plugin_lib("companion_ui_attention.py")' \
      'return load_plugin_lib(os.path.join(os.getcwd(), "bin", "lib", "companion_ui_attention.py"))')"; then
  drive_sealed "$m"
  caught "repo companion_ui_attention" "$H/bin/lib/companion_ui_attention.py"
else bad "mutant attention: its target line is not in the script"; fi

if m="$(mutant resume-cwd 'cwd=os.sep, ' '')"; then
  bare_helper "$m"
  drive_quota "$m"
  caught "resume helpers run from the repo" "$H/json.py"
else bad "mutant resume-cwd: its target line is not in the script"; fi

if m="$(mutant resume-env 'if k not in ("PYTHONPATH", "PYTHONSTARTUP")' '')"; then
  bare_helper "$m"
  drive_quota "$m"
  caught "resume helpers given PYTHONPATH" "$H/json.py"
else bad "mutant resume-env: its target line is not in the script"; fi

echo ""
echo "heimdall-inbox-hostile-repo.test.sh: $PASS passed, $FAIL failed."
[ "$FAIL" -eq 0 ] || exit 1
exit 0
