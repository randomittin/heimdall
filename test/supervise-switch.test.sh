#!/usr/bin/env bash
# test/supervise-switch.test.sh -- the launcher's half of switching the model or the AI of a running session from the phone
# (docs/superpowers/specs/2026-12-29-phone-model-ai-switch.md, sections 4 and 5.5, task T3).
#
# Real: bin/lib/hmd_supervise.sh with hmd_supervise_switch.sh, the protocol module, the restart gate, bin/heimdall-local with its gateway, the hook
# commands of hooks/hooks.json. Doubles: claude (test/fixtures/fake-claude), llama-server (test/lib/fake_llama.py), the process table the gate reads
# (this launcher's descendants), the live-agent count, `heimdall-checkpoint` (the real one in the first scene), `heimdall-update-pending`, and a launcher that calls the library exactly as
# bin/heimdall does: a plain command under `set -euo pipefail`, so an unguarded failure in the library ends the launcher here as it would there.
# The phone is the protocol module's own submit(). Expected traces 01, 02, 04 and 06 are the journey's (test/fixtures/switch-trace), written by its author.
#
#   I1 roundtrip fresh live late-route late-local* both-die both-die-cloud guard   I2 refusals no-library update guard   I3 update refusals   I4 preflight-fails files-gone
#   I5 term-* and the source check   I6 requests   I7 I8 roundtrip   I9 roundtrip update   the files a start needs: preamble-gone files-gone
#   the model that was running: own-model other-answered never-ready late-local*         mutants: one-line breaks of the library, each caught by the scene that pins it
#
# Nothing outside the temp tree is read, written or signalled. Every scene runs at once, each with its own home, repo, pty and server; waits are polls with a
# long limit, never speed assertions. Usage: bash test/supervise-switch.test.sh [scene...]
#
# budget: 60 -- ~25 s solo: a swap waits for a real gate (idle settle, two answers) and real processes; the scenes run in parallel.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
echo "supervise-switch"
command -v python3 >/dev/null 2>&1 || { echo "  FAIL python3 is required"; exit 1; }
for f in bin/lib/hmd_supervise.sh bin/lib/hmd_supervise_switch.sh bin/lib/hmd_session_switch.py bin/heimdall-switch-notice test/fixtures/fake-claude/fake-claude.sh test/lib/fake_llama.py; do
  [ -f "$REPO/$f" ] || { echo "  FAIL $f must exist"; exit 1; }
done
T="$(mktemp -d "${TMPDIR:-/tmp}/supervise-switch.XXXXXX")" || exit 1
T="$(cd "$T" && pwd -P)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"

cat > "$T/bin/claude" <<'EOF'
#!/bin/sh
# claude on PATH: signed in; everything else is the recording double. In a local session it notes the gateway it was given, so the test can talk to it.
if [ "${1:-}" = auth ]; then exit 0; fi
# like the real one (2.1.358), which ends at once when its preamble or its plugin is not there
prev=""
for a in "$@"; do
  case "$prev" in
    --append-system-prompt-file) [ -e "$a" ] || { echo "Error: Append system prompt file not found: $a" >&2; exit 1; } ;;
    --plugin-dir) [ -d "$a" ] || { echo "--agent 'heimdall' not found." >&2; exit 1; } ;;
  esac
  prev=$a
done
if [ -n "${HMD_LOCAL_SESSION_URL:-}" ]; then
  printf '%s\n%s\n' "$ANTHROPIC_BASE_URL" "$ANTHROPIC_AUTH_TOKEN" > "$SC_DIR/gateway"
  if [ -n "${SC_LOCAL_TERM:-}" ]; then export FAKE_CLAUDE_TERM="$SC_LOCAL_TERM"; fi  # only the local claude takes a TERM this way
fi
exec bash "$FAKE_CLAUDE_SH" "$@"
EOF
cat > "$T/bin/agents.sh" <<'EOF'
#!/bin/sh
echo 0
EOF
cat > "$T/bin/pending.sh" <<'EOF'
#!/bin/sh
# heimdall-update-pending: an hmd update has landed when the scene says so, until the launcher has restarted
[ -e "$SC_DIR/update" ] && [ "${HMD_RESTART_COUNT:-0}" = 0 ] || exit 1
echo "hmd 1.0.0 1.0.1"
EOF
cat > "$T/bin/checkpoint.sh" <<'EOF'
#!/bin/sh
echo "$*" >> "$SC_DIR/checkpoint.log"
EOF
cat > "$T/bin/gate.sh" <<'EOF'
#!/bin/sh
out=$("$SC_PLUGIN/bin/heimdall-restart-gate" "$@")
rc=$?
printf '%s %s | %s\n' "$(date +%s)" "$out" "$*" >> "$SC_DIR/gate.log"
# what a scene wants to happen between the two answers of the gate
if [ "$out" = SAFE ] && [ -e "$SC_DIR/after-safe" ]; then mv "$SC_DIR/after-safe" "$SC_DIR/after-safe.ran"; sh "$SC_DIR/after-safe.ran" >/dev/null 2>&1 </dev/null; fi
printf '%s\n' "$out"
exit $rc
EOF
cat > "$T/bin/ps.sh" <<'EOF'
#!/bin/sh
# the launcher's descendants only, without the fake claude's own `sleep`s and forked subshells
ps -axww -o pid=,ppid=,command= | awk -v root="${HMD_LAUNCHER_PID:-0}" '
  { ppid[$1] = $2; row[$1] = $0; name = $3; sub(/.*\//, "", name); base[$1] = name; c = ""; for (i = 3; i <= NF; i++) c = c (i > 3 ? " " : "") $i; cmd[$1] = c }
  END {
    mark[root] = 1
    do { grew = 0; for (p in ppid) if (!(p in mark) && (ppid[p] in mark)) { mark[p] = 1; grew = 1 } } while (grew)
    for (p in mark) {
      if (!(p in row) || base[p] == "sleep") continue
      if (p != root && (ppid[p] in cmd) && cmd[p] == cmd[ppid[p]]) continue
      print row[p]
    }
  }'
EOF
cat > "$T/launcher.sh" <<'EOF'
#!/usr/bin/env bash
# what bin/heimdall does around the library: the early USR1 trap, ORIG_ARGV, the backend from its flags, the restart's --resume, and the call itself
if [ "${SC_REENTER:-0}" = 1 ]; then export HMD_LAUNCHER_PID=$$; fi
[ "${HMD_LAUNCHER_PID:-}" != "$$" ] || trap : USR1
set -euo pipefail
ORIG_ARGV=("$@")
HEIMDALL_SELF="$SC_LAUNCHER"
if [ -r "$SC_PLUGIN/bin/lib/hmd_repo_trust.sh" ]; then . "$SC_PLUGIN/bin/lib/hmd_repo_trust.sh"; fi
. "$SC_PLUGIN/bin/lib/hmd_supervise.sh"
published=no
if [ -e "$HEIMDALL_HOME/restart/$$/launcher.json" ]; then published=yes; fi
echo "$$ argv=[$*] choice=${HMD_SWITCH_CHOICE:-} origin=${HMD_SWITCH_ORIGIN:-} count=${HMD_RESTART_COUNT:-0} published=$published" >> "$SC_DIR/launcher.log"
HMD_BACKEND="${HMD_BACKEND:-claude-code}"
while [ $# -gt 0 ]; do
  case "$1" in --backend|via) HMD_BACKEND="$2"; shift 2 ;; *) break ;; esac
done
export HMD_BACKEND
if [ "$HMD_BACKEND" = local ] || [ "${SC_COMMAND:-}" = local ]; then
  export HMD_EXEC_BACKEND=claude-code
  hmd_supervised_claude() { hmd_supervised_launch claude-code "$SC_PLUGIN/bin/heimdall-local" run -- "${HMD_CLAUDE_BIN:-claude}" "$@"; }
fi
if [ -t 0 ] && [ -t 1 ]; then export HMD_SUPERVISED=1; else unset HMD_SUPERVISED; fi
RESUME=()
if [ "${HMD_LAUNCHER_PID:-}" = "$$" ] && [ -n "${HMD_RESUME_SESSION_ID:-}" ]; then RESUME=(--resume "$HMD_RESUME_SESSION_ID"); fi
{
  hmd_supervised_claude ${RESUME[@]+"${RESUME[@]}"} ${SC_PROMPT:+"$SC_PROMPT"} --agent heimdall --dangerously-skip-permissions --plugin-dir "$SC_PLUGIN" --append-system-prompt-file "$SC_DIR/pre amble"
  exit $?
}
EOF
chmod +x "$T"/bin/* "$T/launcher.sh"

cat > "$T/pty.py" <<'EOF'
import fcntl
import os
import select
import struct
import subprocess
import sys
import termios
import time

timeout_s, out_path, rc_path, argv = float(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4:]
master, slave = os.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
proc = subprocess.Popen(argv, stdin=slave, stdout=slave, stderr=slave, close_fds=True, start_new_session=True,
                        preexec_fn=lambda: fcntl.ioctl(0, termios.TIOCSCTTY, 0))
os.close(slave)
deadline = time.time() + timeout_s
with open(out_path, "wb") as out:
    while proc.poll() is None:
        if time.time() > deadline:
            proc.kill()
            break
        if select.select([master], [], [], 0.2)[0]:
            try:
                out.write(os.read(master, 65536))
                out.flush()
            except OSError:
                time.sleep(0.1)
    while select.select([master], [], [], 0)[0]:
        try:
            chunk = os.read(master, 65536)
        except OSError:
            break
        if not chunk:
            break
        out.write(chunk)
code = proc.wait()
with open(rc_path, "w") as handle:
    handle.write(str(code if code >= 0 else 128 - code))
EOF

cat > "$T/scenes.py" <<'EOF'
import concurrent.futures
import hashlib
import http.client
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time

REPO, T, ONLY = sys.argv[1], sys.argv[2], sys.argv[3:]
LIB = os.path.join(REPO, "bin", "lib")
sys.path.insert(0, LIB)
import hmd_session_switch as sw

SWITCH_SH, SUPERVISE_SH = "hmd_supervise_switch.sh", "hmd_supervise.sh"
SCENES = []
sw.cloud_consent(T)  # its sibling modules are loaded once, before the threads


def scene(name, **options):
    def register(function):
        SCENES.append((name, function, options))
        return function
    return register


def read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            return handle.read()
    except OSError:
        return ""


def expected(name):
    return [line for line in read(os.path.join(REPO, "test/fixtures/switch-trace", name + ".expected")).splitlines() if line and line[0] != "#"]


def alive(pid):
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    return True


def broken_plugin(name, *edits):
    """A plugin tree whose library has `edits` (file, old, new) applied; new None removes the file."""
    root = os.path.join(T, "plugin-" + name)
    os.makedirs(os.path.join(root, "bin", "lib"))
    for part in ("bin", "bin/lib"):
        for entry in os.listdir(os.path.join(REPO, part)):
            if entry != "lib":
                os.symlink(os.path.join(REPO, part, entry), os.path.join(root, part, entry))
    for file in {edit[0] for edit in edits} | {SUPERVISE_SH, SWITCH_SH}:
        path = os.path.join(root, "bin", "lib", file)
        text = read(path)
        os.unlink(path)
        for _, old, new in [edit for edit in edits if edit[0] == file]:
            assert new is None or text.count(old) == 1, "%s: %d matches for %r" % (name, text.count(old), old)
            text = None if new is None else text.replace(old, new)
        if text is not None:
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(text)
    return root


class Scene:
    """One launcher in a pty with its own home, repo, fake claude and fake llama-server, and the phone that talks to it."""

    def __init__(self, name, sid=None, script="@0 set status=idle\n@1 set status=idle\n@2 set status=idle\n@3 set status=idle\n",
                 transcript=True, plugin=REPO, env=None, strong_ctx=32768):
        self.name, self.sid, self.results, self.asked, self.pty = name, sid or "sid-" + name, [], None, None
        self.dir = os.path.join(T, name)
        self.repo, self.home = self.path("repo"), self.path("home")
        self.hh = os.path.join(self.home, ".heimdall")
        for made in (self.repo + "/.planning", self.repo + "/.heimdall/app", self.hh, self.home + "/.claude/projects/-repo", self.path("tasks"), self.path("plugin/.claude-plugin")):
            os.makedirs(made)
        os.mkfifo(self.path("fifo"))
        self.write("claude.log", "")
        self.write("tty", "")
        os.utime(self.path("tty"), (1577836800, 1577836800))
        self.write("script", "@0 set sessionId=%s version=2.1.322\n%s" % (self.sid, script))
        self.write("pre amble", "the preamble\n")
        self.write("plugin/.claude-plugin/plugin.json", '{"name":"heimdall","version":"1.0.0"}\n')
        self.write("repo/.planning/settings.json", '{"ai_backend": {"selected": "claude-code"}}\n')
        self.write("repo/.heimdall/app/connect.json", '{"session_id": "relay-1", "pid_client": 1}\n')
        self.write("home/.heimdall/ai-backend", "claude-code\n")
        if transcript:
            self.answer("claude-opus-5-6")
        self.llama = subprocess.Popen([sys.executable, "-I", "-B", os.path.join(REPO, "test/lib/fake_llama.py"), "--port-file", self.path("port"),
                                       "--log", self.path("llama.log"), "--strong-ctx", str(strong_ctx)], stdin=subprocess.DEVNULL)
        self.wait(lambda: read(self.path("port")).strip())
        self.write("home/.heimdall/local.json", json.dumps({"base_url": "http://127.0.0.1:" + read(self.path("port")).strip()}))
        self.env = {
            "PATH": T + "/bin:" + os.environ["PATH"], "HOME": self.home, "TMPDIR": T, "TERM": "xterm", "LC_ALL": "C",
            "SC_DIR": self.dir, "SC_PLUGIN": plugin, "SC_LAUNCHER": T + "/launcher.sh", "HEIMDALL_HOME": self.hh,
            "HMD_FAKE_CLAUDE": "1", "FAKE_CLAUDE_SH": REPO + "/test/fixtures/fake-claude/fake-claude.sh", "FAKE_CLAUDE_LOG": self.path("claude.log"),
            "FAKE_CLAUDE_SCRIPT": self.path("script"), "FAKE_CLAUDE_FIFO": self.path("fifo"),
            "FAKE_CLAUDE_STOP_HOOK": 'while [ ! -e "$SC_DIR/go" ]; do sleep 0.2; done',
            "HMD_RESTART_TTY": self.path("tty"), "HMD_AGENT_TASKDIR": self.path("tasks"), "HMD_UPDATE_PLUGIN_DIR": self.path("plugin"),
            "HMD_RESTART_AGENTS_CMD": T + "/bin/agents.sh", "HMD_RESTART_PS_CMD": T + "/bin/ps.sh", "HMD_RESTART_GATE_CMD": T + "/bin/gate.sh",
            "HMD_UPDATE_PENDING_CMD": T + "/bin/pending.sh", "HMD_CHECKPOINT_CMD": T + "/bin/checkpoint.sh",
            "HMD_RESTART_POLL_S": "1", "HMD_RESTART_RECHECK_S": "1", "HMD_RESTART_QUIET_S": "1", "HMD_RESTART_SETTLE_S": "1",
            "HMD_RESTART_SESSION_MIN_AGE_S": "0", "HMD_SWITCH_SETTLE_S": "1"}
        self.env.update(env or {})

    # -- the world
    def path(self, name):
        return os.path.join(self.dir, name)

    def write(self, name, text):
        with open(self.path(name), "w", encoding="utf-8") as handle:
            handle.write(text)

    def wait(self, true, secs=75):
        limit = time.time() + secs
        while time.time() < limit:
            if true():
                return True
            time.sleep(0.1)
        return False

    def check(self, label, ok, detail=""):
        self.results.append((bool(ok), "%s: %s" % (self.name, label), "" if ok else str(detail)[:900]))
        return bool(ok)

    # -- the laptop
    def launch(self, *argv):
        with open(self.path("pty.err"), "w") as err:
            self.pty = subprocess.Popen([sys.executable, "-I", T + "/pty.py", "240", self.path("out"), self.path("rc"), "bash", T + "/launcher.sh"] + list(argv),
                                        cwd=self.repo, env=self.env, stdin=subprocess.DEVNULL, stdout=err, stderr=err)
        # and claude has its session: until then the size of the conversation is unknown, and the phone is refused
        return self.check("(setup) the launcher publishes its record", self.wait(
            lambda: self.record() and self.starts() and sw.claude_session(self.record()["child"], self.env)), self.terminal())

    def events(self, kind=None):
        found = [json.loads(line) for line in read(self.path("claude.log")).splitlines() if line.endswith("}")]
        return [event for event in found if kind in (None, event["event"])]

    def starts(self):
        return self.events("start")

    def log_mark(self, name):
        with open(self.path("claude.log"), "a", encoding="utf-8") as handle:
            handle.write('{"ts":0,"event":"mark","name":"%s"}\n' % name)

    def terminal(self):
        return read(self.path("out")).replace("\r", "")

    def type_exit(self):
        """The person types /exit; the launcher's status."""
        pipe = os.open(self.path("fifo"), os.O_RDWR | os.O_NONBLOCK)
        os.write(pipe, b"/exit\n")
        self.wait(lambda: self.pty.poll() is not None, 40)
        os.close(pipe)
        return read(self.path("rc"))

    def trace(self):
        """The journey's normalisation: what the launcher did to its child."""
        lines, failed = [], False
        for event in self.events():
            kind, ai = event["event"], "local" if event.get("gateway") else "cloud"
            if kind == "start":
                model = event["model"]
                if ai == "local" and model != "none" and event["resume"] != "none":
                    model = "set"
                elif ai == "cloud" and failed and model in ("none", "default"):
                    model = "previous"
                lines.append("START ai=%s model=%s resume=%s restarts=%s" % (ai, model, event["resume"], event["env"].get("HMD_RESTART_COUNT", "0")))
                failed = False
            elif kind == "probe":
                lines.append("PROBE ai=%s model=%s" % (ai, event["model"]))
            elif kind == "signal":
                lines.append("SIGNAL " + event["signal"])
            elif kind == "exit":
                lines.append("EXIT rc=%d" % event["rc"])
                failed = event["rc"] != 143
            elif kind == "mark":
                lines.append("MARK " + event["name"])
        return lines

    def answer(self, signed, **more):
        """One more turn of the conversation, as claude writes it: signed by the model that answered; requestedModel is the one it had asked for (2.1.358)."""
        usage = {"input_tokens": 1000, "cache_read_input_tokens": 40000, "cache_creation_input_tokens": 6211, "output_tokens": 1000}
        turn = dict({"type": "assistant", "isSidechain": False, "message": {"role": "assistant", "model": signed, "content": [], "usage": usage}}, **more)
        with open(self.path("home/.claude/projects/-repo/%s.jsonl" % self.sid), "a", encoding="utf-8") as handle:
            handle.write(json.dumps(turn) + "\n")

    def saved(self):
        names = ("repo/.planning/settings.json", "home/.heimdall/ai-backend", "home/.heimdall/local.json", "repo/.heimdall/app/connect.json")
        return hashlib.sha256("".join(read(self.path(name)) for name in names).encode()).hexdigest()

    def transcript(self):
        return read(self.path("home/.claude/projects/-repo/%s.jsonl" % self.sid))

    # -- the phone
    def record(self):
        return sw.discover(self.repo, self.hh)[0]

    def state(self):
        return sw.build_state(self.repo, self.hh, self.env)

    def current(self):
        state = self.state()
        return state["current"] and (state["origin"], state["current"]["ai"], state["current"]["choice"])

    def pending(self):
        pending = self.state()["pending"]
        return pending and (pending["choice"], pending["status"], pending["blocked"])

    def phone(self, choice, confirm=False, **options):
        self.asked = sw.submit(self.repo, choice, confirm=confirm, home=self.hh, env=self.env, **options)["id"]

    def forge(self, choice, confirm):
        """A request the phone side would have refused, written by hand."""
        record, now = self.record(), int(time.time())
        self.asked = "w-" + os.urandom(4).hex()
        sw._write_json(self.hh, record["pid"], "switch.json",
                       {"v": 1, "id": self.asked, "choice": choice, "from": record["choice"], "cancel": False, "confirm": confirm,
                        "requested_at": now, "expires_at": now + 900, "launcher_started": record["started"]})
        os.kill(record["pid"], signal.SIGUSR1)

    def last(self):
        last = self.state()["last"]
        return last and (last["outcome"], last["reason"]) if last and last["id"] == self.asked else None

    def outcome(self, label, outcome, reason=None):
        ok = self.wait(lambda: self.last() is not None)
        return self.check(label, ok and self.last() == (outcome, reason), "last=%s pending=%s gate=%s terminal=%s" % (
            self.last(), self.pending(), read(self.path("gate.log"))[-200:], self.terminal()[-400:]))

    # -- the session's hooks
    def hook(self, event, session=None, **env):
        """What the switch-notice hooks of hooks.json print for one event of the running claude."""
        with open(os.path.join(REPO, "hooks/hooks.json"), encoding="utf-8") as handle:
            groups = json.load(handle)["hooks"][event]
        said = []
        for command in [hook["command"] for group in groups for hook in group["hooks"] if "heimdall-switch-notice" in hook["command"]]:
            child = dict(self.env, CLAUDE_PLUGIN_ROOT=REPO, HMD_LAUNCHER_PID=str(self.record()["pid"]), **env)
            done = subprocess.run(["bash", "-c", command], input=json.dumps({"session_id": session or self.sid, "hook_event_name": event}).encode(),
                                  env=child, cwd=self.repo, stdout=subprocess.PIPE, timeout=60)
            said.append((done.returncode, json.loads(done.stdout) if done.stdout.strip() else None))
        return said[0] if len(said) == 1 else said

    def close(self):
        for start in self.starts():
            if "fake-claude.sh" in subprocess.run(["ps", "-o", "command=", "-p", str(start["pid"])], stdout=subprocess.PIPE).stdout.decode():
                os.kill(start["pid"], signal.SIGUSR2)
        if self.pty and not self.wait(lambda: self.pty.poll() is not None, 25):
            self.pty.terminate()
        self.llama.terminate()


def given(start, option):
    """What the claude of this start was given for `option`."""
    return dict(zip(start["argv"], start["argv"][1:])).get(option)


def told(answer, event, wording):
    """Is this hook answer a message to the person and context for the model?"""
    status, said = answer
    return status == 0 and said is not None and re.search(wording, said.get("systemMessage", "")) \
        and said["hookSpecificOutput"]["hookEventName"] == event and re.search(wording, said["hookSpecificOutput"]["additionalContext"])


# ---------------------------------------------------------------------------------------------------------------------------------------------- a switch
@scene("roundtrip", sid="sid-13a", script="@0 set status=idle\n@0 set status=busy\n@0 stop-hook\n@0 set status=idle\n@1 set status=idle\n@2 set status=idle\n",
       env={"SC_PROMPT": "Continue from the checkpoint.", "HMD_EXEC_BACKEND": "agy"})
def roundtrip(s):
    # the real heimdall-checkpoint, in a repository with a commit: there it also writes .planning/settings.json, which no switch may change (I8)
    del s.env["HMD_CHECKPOINT_CMD"]
    for argv in (["init", "-q"], ["add", "."], ["-c", "user.name=dev", "-c", "user.email=dev@example.invalid", "commit", "-q", "-m", "start"]):
        subprocess.run(["git", "-C", s.repo] + argv, env=s.env, stdin=subprocess.DEVNULL, check=True)
    if not (s.launch() and s.wait(lambda: s.events("stop-hook"))):
        return
    first, saved = s.starts()[0], s.saved()
    s.check("a session on the cloud is published as one", s.current() == ("claude", "claude", "claude:default"), s.state())
    s.phone("local:auto")
    s.check("a busy turn is waited out, and the phone is told why", s.wait(lambda: s.pending() == ("local:auto", "queued", "not-idle")), s.pending())
    s.check("the target was proved meanwhile, with one token", '"max_tokens": 1}' in read(s.path("llama.log")))
    s.check("nothing was signalled or started while the turn ran", alive(first["pid"]) and len(s.starts()) == 1 and not s.events("signal"))
    s.log_mark("turn-ends")
    s.write("go", "")
    if not s.outcome("cloud -> local: done", "done"):
        return
    s.check("the record says local, origin still cloud, nothing pending", s.current() == ("claude", "local", "local:auto") and s.pending() is None, s.state())
    shown = [s.state()["current"]["model"]]
    s.answer("qwen", requestedModel="claude-opus-5-6")
    s.check("the phone is shown no model until the new claude has answered, then its own", shown + [s.state()["current"]["model"]] == [None, "qwen"], s.state())
    local = s.starts()[1]
    env, record = local["env"], s.record()
    s.check("the local child has the launcher's environment for local, and no restart was counted (I9)",
            env["HMD_LAUNCHER_PID"] == first["env"]["HMD_LAUNCHER_PID"] and env["HMD_BACKEND"] == "local" and env["HMD_EXEC_BACKEND"] == "claude-code"
            and env["HMD_LOCAL_STRATEGY_FILE"] == "%s/restart/%d/local-strategy" % (s.hh, record["pid"]) and "HMD_RESTART_COUNT" not in env, env)
    s.check("the strategy file holds the choice's strategy", read(env["HMD_LOCAL_STRATEGY_FILE"]) == "waterfall\n", read(env["HMD_LOCAL_STRATEGY_FILE"]))
    own = ["--agent", "hmd-local"] + first["argv"][3:7] + [given(local, "--append-system-prompt-file")]  # a local session has its own agent and prompt
    s.check("the opening prompt is not said again, every other argument is kept",
            local["argv"][:11] == ["--resume", s.sid, "--model", "default"] + own and first["argv"][0] == "Continue from the checkpoint."
            and first["argv"][1:7] == ["--agent", "heimdall", "--dangerously-skip-permissions", "--plugin-dir", s.env["SC_PLUGIN"], "--append-system-prompt-file"], (first["argv"], local["argv"]))
    line = "[heimdall] phone switched this session: claude:default -> local:auto - same conversation"
    s.check("the terminal says so", s.terminal().count(line) == 1, s.terminal())
    s.check("a nested or headless claude does not take the notice", s.hook("UserPromptSubmit", session="sid-other") == (0, None)
            and s.hook("UserPromptSubmit", CLAUDE_CODE_ENTRYPOINT="sdk-cli") == (0, None))
    answer = s.hook("SessionStart")
    s.check("the session's hook tells the person and the model", told(answer, "SessionStart", "phone switched this session: claude:default -> local:auto"), answer)
    s.check("...once", s.hook("UserPromptSubmit") == (0, None))
    answers = [line.split()[1] for line in read(s.path("gate.log")).splitlines()]
    s.check("the gate said SAFE twice, and was asked for a switch", answers[-2:] == ["SAFE", "SAFE"] and "--for switch --pid" in read(s.path("gate.log")), answers)
    s.log_mark("phone-picks-opus")
    s.phone("claude:opus", confirm=True)
    if s.outcome("local -> cloud, confirmed: done", "done"):
        s.check("the record says claude:opus, and does not call it qwen", s.current() == ("claude", "claude", "claude:opus") and s.state()["current"]["model"] is None, s.state())
        env = s.starts()[2]["env"]
        s.check("the cloud child has the environment of the first one again", env["HMD_BACKEND"] == "claude-code" and env["HMD_EXEC_BACKEND"] == "agy"
                and "HMD_LOCAL_STRATEGY_FILE" not in env, env)
    s.check("the trace is the journey's 01", s.trace() == expected("01-busy-cloud-to-local"), "\n".join(s.trace()))
    s.check("no saved setting and no pairing file changed (I7, I8)", s.saved() == saved)
    s.check("/exit ends the launcher, and its state is gone", s.type_exit() == "0" and os.listdir(s.hh + "/restart") == [], (read(s.path("rc")), os.listdir(s.hh + "/restart")))


@scene("fresh", transcript=False)
def fresh(s):
    if not s.launch():
        return
    s.phone("local:auto")
    if s.outcome("a conversation without a transcript is switched too", "done"):
        s.check("without --resume: there is nothing to resume", [e["resume"] for e in s.starts()] == ["none", "none"] and s.starts()[1]["model"] == "default", s.trace())
    s.forge("claude:default", confirm=False)
    s.outcome("an unconfirmed request for the cloud fails (I1)", "failed", "cloud-probe-failed")
    s.check("...and the session stays local, unprobed", len(s.starts()) == 2 and not s.events("probe") and s.current()[1] == "local", s.trace())


@scene("preamble-gone", script="@0 set status=idle\n@1 set status=idle\n@2 exit 1\n@3 set status=idle\n")
def preamble_gone(s):
    # bin/heimdall writes the preamble to /tmp, where macOS removes what nobody has used for three days
    if not s.launch():
        return
    os.unlink(s.path("pre amble"))
    s.phone("local:auto")
    if not s.outcome("the launcher's temporary preamble is long gone: a switch works all the same", "done"):
        return
    copy = "%s/restart/%d/preamble" % (s.hh, s.record()["pid"])
    s.check("the local session's prompt holds what the preamble said", "\nthe preamble\n" in read(given(s.starts()[1], "--append-system-prompt-file")), s.starts()[1]["argv"])
    s.check("from a private copy in the launcher's own directory", read(copy) == "the preamble\n"
            and os.stat(copy).st_mode & 0o777 == 0o600 and os.stat(os.path.dirname(copy)).st_mode & 0o777 == 0o700, copy)
    s.phone("claude:opus", confirm=True)
    s.outcome("...and so does the way back from a switch that fails", "rolled-back", "start-failed")
    s.wait(lambda: len(s.starts()) == 4)  # the phone is told first, then the old session starts again
    s.check("the session goes on where it was", [event["gateway"] for event in s.starts()] == [False, True, False, True] and s.current() == ("claude", "local", "local:auto"), s.trace())
    s.check("the end of the launcher takes the copy with it", s.type_exit() == "0" and os.listdir(s.hh + "/restart") == [], os.listdir(s.hh + "/restart"))


# ------------------------------------------------------------------------------------------------------------------------------------ failures, before
@scene("files-gone")
def files_gone(s):
    if s.env["SC_PLUGIN"] == REPO:
        s.env["SC_PLUGIN"] = broken_plugin("files-gone")  # a tree that can lose a file
    if not s.launch():
        return
    pid, preamble = s.starts()[0]["pid"], given(s.starts()[0], "--append-system-prompt-file")
    os.rename(preamble, preamble + ".away")
    s.phone("local:auto")
    s.outcome("a file that the new command needs is gone: failed", "failed", "start-failed")
    if not s.check("...before the old claude was signalled (I4)", alive(pid) and len(s.starts()) == 1 and not s.events("signal") and s.current() == ("claude", "claude", "claude:default"), s.trace()):
        return
    os.rename(preamble + ".away", preamble)
    s.phone("local:auto")
    if not s.outcome("(setup) on local", "done"):
        return
    s.write("after-safe", 'rm "$SC_PLUGIN/bin/heimdall-local"\n')
    s.phone("claude:opus", confirm=True)
    s.outcome("the way back is gone: failed too", "failed", "start-failed")
    s.check("...and the local claude was not signalled", alive(s.starts()[1]["pid"]) and len(s.starts()) == 2 and s.current() == ("claude", "local", "local:auto"), s.trace())


def refuse_to_start(s):
    s.write("serve", "#!/bin/sh\necho 'cannot load the model' >&2\nexit 1\n")
    os.chmod(s.path("serve"), 0o755)
    s.write("home/.heimdall/local.json", json.dumps({"base_url": "http://127.0.0.1:9", "serve": [s.path("serve")]}))


@scene("preflight-fails", env={"FAKE_CLAUDE_PROBE_RC": "1"})
def preflight_fails(s):
    refuse_to_start(s)
    if not s.launch():
        return
    pid, transcript = s.starts()[0]["pid"], s.transcript()
    s.phone("local:auto")
    s.outcome("a server that will not start: failed", "failed", "local-start-failed")
    s.check("the trace is the journey's 02", s.trace() == expected("02-local-preflight-fails"), s.trace())
    answer = s.hook("UserPromptSubmit")
    s.check("the session is told it is still where it was", told(answer, "UserPromptSubmit", r"phone switch to local:auto failed \(local-start-failed\) - still on claude:default"), answer)
    s.phone("claude:opus", confirm=True)
    s.outcome("a cloud probe that fails: failed", "failed", "cloud-probe-failed")
    s.check("the same claude runs on an untouched transcript (I4)", alive(pid) and len(s.starts()) == 1 and not s.events("signal") and s.transcript() == transcript, s.trace())
    s.check("nothing was written over the TUI", "heimdall" not in s.terminal(), s.terminal())


@scene("requests", script="@0 set status=busy\n@0 stop-hook\n@0 set status=idle\n")
def requests(s):
    if not (s.launch() and s.wait(lambda: s.events("stop-hook"))):
        return
    s.phone("local:auto")
    s.wait(lambda: (s.pending() or ("", "", ""))[1] == "queued" and s.pending()[2])
    s.phone("claude:opus", confirm=True)
    s.check("a newer choice replaces the waiting one", s.wait(lambda: s.pending() == ("claude:opus", "queued", "not-idle")), s.pending())
    s.phone("claude:default")
    s.check("choosing the current one cancels it", s.wait(lambda: s.state()["last"] and s.state()["last"]["outcome"] == "cancelled") and s.pending() is None, s.state())
    s.phone("local:auto", now=int(time.time()) - sw.REQUEST_TTL + 4)
    s.outcome("a request that finds no safe moment expires", "expired")
    s.forge("claude:opus; touch pwned", confirm=True)
    time.sleep(3)
    s.check("an id outside the table is not a request (I6)", s.last() is None and s.pending() is None and s.record(), s.state())
    s.write("go", "")
    time.sleep(3)
    s.check("none of them touched the session", len(s.starts()) == 1 and not s.events("signal"), s.trace())


@scene("late-cancel")
def late_cancel(s):
    s.write("after-safe", 'exec python3 -I -B -c \'import sys; sys.path.insert(0, sys.argv[1]); import hmd_session_switch as s; s.submit(sys.argv[2], "claude:default")\' "%s" "%s"\n' % (LIB, s.repo))
    if not s.launch():
        return
    s.phone("claude:opus", confirm=True)
    s.outcome("a cancel between the two answers of the gate still counts", "cancelled")
    s.check("...and nothing was signalled", len(s.starts()) == 1 and not s.events("signal"), s.trace())


@scene("late-route")
def late_route(s):
    # a repository the person trusts: in any other the routing file does not count (test/repo-trust-fallback.test.sh)
    subprocess.run(["git", "-C", s.repo, "init", "-q"], env=s.env, stdin=subprocess.DEVNULL, check=True)
    subprocess.run([sys.executable, "-I", "-B", "-c", "import sys; sys.path.insert(0, sys.argv[1]); import hmd_repo_trust; sys.exit(not hmd_repo_trust.grant(sys.argv[2], 'person'))",
                    REPO + "/bin/lib", s.repo], env=s.env, stdin=subprocess.DEVNULL, check=True)
    s.write("after-safe", 'printf \'{"state": "switch"}\' > "%s/.heimdall/fallback.json"\n' % s.repo)
    if not s.launch():
        return
    s.phone("claude:opus", confirm=True)
    s.outcome("fallback routing switched on after the probe: no cloud child is started into it", "failed", "cloud-probe-failed")
    s.check("...and nothing was signalled", len(s.starts()) == 1 and not s.events("signal"), s.trace())
    s.check("the phone reads fallback-switch-on", {c["reason"] for c in s.state()["choices"] if c["id"].startswith("claude:") and c["id"] != "claude:default"} == {"fallback-switch-on"}, s.state())


# ------------------------------------------------------------------------------------------------------------------------------------- failures, after
@scene("new-dies", sid="sid-13d", script="@0 set status=idle\n@1 exit 1\n@2 set status=idle\n")
def new_dies(s):
    if not s.launch():
        return
    s.phone("local:auto")
    s.outcome("the new claude dies on start: rolled back", "rolled-back", "start-failed")
    s.check("the trace is the journey's 04", s.trace() == expected("04-new-child-dies"), "\n".join(s.trace()))
    s.check("the record is the previous one", s.current() == ("claude", "claude", "claude:default"), s.state())
    s.check("the terminal says so", "[heimdall] phone switch to local:auto failed (start-failed) - back on claude:default, same conversation" in s.terminal(), s.terminal())
    s.check("the session can be switched again: it is not left between two states", s.wait(lambda: s.starts()[-1]["pid"] == s.record()["child"], 15) and s.type_exit() == "0")


@scene("never-ready", script="@0 set status=idle\n@2 set status=idle\n", env={"HMD_SWITCH_READY_S": "3"})
def never_ready(s):
    if not s.launch():
        return
    s.phone("local:auto")
    s.outcome("the new claude never gets ready: rolled back", "rolled-back", "ready-timeout")
    s.check("it got one TERM, and the previous command came back on the conversation", s.trace() == [
        "START ai=cloud model=none resume=none restarts=0", "SIGNAL TERM", "EXIT rc=143", "START ai=local model=set resume=sid-never-ready restarts=0",
        "SIGNAL TERM", "EXIT rc=143", "START ai=cloud model=none resume=sid-never-ready restarts=0"], "\n".join(s.trace()))


# ---------------------------------------------------------------------------------------------------- the model a person was on (2.1.358, measured): a resume without
# --model goes on with the one the conversation's last answer was asked of, else with the configured one; `--model default` is neither, it is the built-in opus
HAIKU, SONNET = "claude-haiku-4-5", "claude-sonnet-5-6"


@scene("own-model", script="@0 set status=idle\n@1 exit 1\n@2 set status=idle\n@3 set status=idle\n@4 set status=idle\n@5 exit 1\n@6 set status=idle\n")
def own_model(s):
    s.write("home/.claude/settings.json", json.dumps({"model": HAIKU}))
    s.answer(SONNET, requestedModel=SONNET)  # and this conversation is on another than the configured one
    if not s.launch():
        return
    s.phone("local:auto")
    s.outcome("(setup) the new claude dies", "rolled-back", "start-failed")
    s.check("the way back names no model, so claude goes on with the one that was running", (s.starts()[-1]["resume"], s.starts()[-1]["model"]) == (s.sid, "none"), s.trace())
    s.check("...which is the one the phone shows", s.wait(lambda: s.record()["child"] == s.starts()[-1]["pid"], 15) and s.state()["current"]["model"] == SONNET, s.state())
    s.phone("local:auto")
    s.outcome("(setup) on local", "done")
    s.phone("claude:default", confirm=True)
    if not s.outcome("(setup) from there to claude:default", "done"):
        return
    s.check("claude:default is the model the person has configured, proved and started", [e["model"] for e in s.events("probe") + s.starts()[-1:]] == [HAIKU, HAIKU], s.trace())
    s.phone("local:auto")
    s.outcome("(setup) the next one dies again", "rolled-back", "start-failed")
    s.check("back on a claude that had been given its model and had not answered yet: the same again", s.starts()[-1]["model"] == HAIKU, s.trace())


@scene("other-answered", script="@0 set status=idle\n@2 set status=idle\n", env={"HMD_SWITCH_READY_S": "3"})
def other_answered(s):
    s.answer(SONNET, requestedModel=SONNET)
    if not s.launch():
        return
    s.phone("local:auto")
    s.wait(lambda: len(s.starts()) == 2)
    s.answer("qwen", requestedModel="claude-opus-5-6")
    s.outcome("a new claude that answers and still never says it is ready: rolled back", "rolled-back", "ready-timeout")
    s.check("a resume would go on with the model it had asked for, so the way back names the one before", s.starts()[-1]["model"] == SONNET, s.trace())


@scene("both-die", script="@0 set status=idle\n@1 set status=idle\n@2 exit 1\n@3 exit 1\n@4 exit 1\n@5 exit 1\n")
def both_die(s):
    if not s.launch():
        return
    s.phone("local:auto")
    if not s.outcome("(setup) on local", "done"):
        return
    s.phone("claude:default", confirm=True)
    s.wait(lambda: s.pty.poll() is not None)
    s.check("the way back is the previous command, local, with its own fallback; never another cloud start (I1)", s.trace()[4:] == [
        "PROBE ai=cloud model=default", "SIGNAL TERM", "EXIT rc=143", "START ai=cloud model=default resume=sid-both-die restarts=0", "EXIT rc=1",
        "START ai=local model=set resume=sid-both-die restarts=0", "EXIT rc=1", "START ai=local model=default resume=none restarts=0", "EXIT rc=1",
        "START ai=local model=default resume=none restarts=0", "EXIT rc=1"] and "--continue" in s.starts()[4]["argv"], "\n".join(s.trace()))
    s.check("when that dies too the launcher prints how to bring the conversation back", read(s.path("rc")) == "1"
            and "hmd via local --resume sid-both-die" in s.terminal(), s.terminal())


@scene("both-die-cloud", sid="0f1e2d3c-4b5a-4697-8877-665544332211", script="@0 set status=idle\n@1 exit 1\n@2 exit 1\n@3 exit 1\n@4 exit 1\n")
def both_die_cloud(s):
    if not s.launch():
        return
    s.phone("local:auto")
    s.wait(lambda: s.pty.poll() is not None)
    s.check("a cloud session that cannot be brought back: the printed command names the backend, so a saved default cannot move the conversation",
            read(s.path("rc")) == "1" and "hmd via claude-code --resume %s" % s.sid in s.terminal(), s.terminal())


@scene("term-ignored", env={"FAKE_CLAUDE_TERM": "ignore", "HMD_RESTART_TERM_WAIT_S": "2"})
def term_ignored(s):
    if not s.launch():
        return
    s.phone("local:auto")
    s.outcome("a claude that ignores the TERM: failed", "failed", "term-ignored")
    time.sleep(3)
    s.check("it is left alone after one TERM (I5)", s.trace() == ["START ai=cloud model=none resume=none restarts=0", "SIGNAL TERM"] and alive(s.starts()[0]["pid"])
            and s.current() == ("claude", "claude", "claude:default"), s.trace())
    s.check("the person's /exit is a plain exit", s.type_exit() == "0" and len(s.starts()) == 1, s.trace())


@scene("term-late", env={"FAKE_CLAUDE_TERM": "slow", "FAKE_CLAUDE_SLOW_S": "7", "HMD_RESTART_TERM_WAIT_S": "2"})
def term_late(s):
    if not s.launch():
        return
    s.phone("local:auto")
    s.outcome("a claude slower than the wait: failed", "failed", "term-ignored")
    s.wait(lambda: len(s.starts()) == 2)
    s.check("when it ends after all, the previous command comes back on the conversation", s.trace() == [
        "START ai=cloud model=none resume=none restarts=0", "SIGNAL TERM", "EXIT rc=143", "START ai=cloud model=none resume=sid-term-late restarts=0"], "\n".join(s.trace()))
    s.check("...and is what the record says", s.wait(lambda: s.record() and s.record()["child"] == s.starts()[1]["pid"]) and s.current() == ("claude", "claude", "claude:default"), s.state())


LATE_LOCAL = {"script": "@0 set status=idle\n@1 stop-hook\n@1 set status=idle\n@1 stop-hook\n@1 exit 143\n@2 set status=idle\n", "strong_ctx": 131072,
              "env": {"SC_LOCAL_TERM": "ignore", "HMD_SWITCH_READY_S": "3", "HMD_RESTART_TERM_WAIT_S": "2",
                      "FAKE_CLAUDE_STOP_HOOK": 'while ! mv "$SC_DIR/go" "$SC_DIR/went" 2>/dev/null; do sleep 0.2; done'}}  # each stop-hook waits for a `go` of its own


def ends_late(s, pick):
    """From the cloud to a local claude that is not ready in time and not ended by its TERM; it works all the same, and the person may `pick` another local model and get an
    answer from it. Then the TERM ends it."""
    if not s.launch():
        return False
    s.phone("local:auto")
    s.outcome("a local claude that is not ready in time and ignores the TERM: failed", "failed", "term-ignored")
    s.write("go", "")
    s.wait(lambda: sw.claude_session(s.record()["child"], s.env)["status"] == "idle")
    s.check("it is what runs, and the record says so", s.current() == ("claude", "local", "local:auto"), s.state())
    if pick:
        s.phone(pick)
        if not s.outcome("(setup) the person picks another local model", "done"):
            return False
        s.answer("muse", requestedModel=HAIKU)
    s.write("go", "")
    return s.wait(lambda: len(s.events("exit")) == 2)


def comes_back_local(s, choice, strategy):
    s.wait(lambda: len(s.starts()) == 3 or s.pty.poll() is not None)
    if not s.check("a local claude that ends late comes back as a local one, on the conversation: the cloud from before is history (I1)",
                   [(event["gateway"], event["resume"]) for event in s.starts()] == [(False, "none"), (True, s.sid), (True, s.sid)], "\n".join(s.trace())):
        return
    s.check("...asked for the model it was started with until it has answered, then for the conversation's", s.starts()[-1]["model"] == ("default" if choice == "local:auto" else "none"), s.trace())
    s.check("...as what it was", s.wait(lambda: s.record() and s.record()["child"] not in (None, s.starts()[1]["pid"]), 15) and s.current() == ("claude", "local", choice)
            and read(s.starts()[-1]["env"].get("HMD_LOCAL_STRATEGY_FILE", "")) == strategy, s.state())


@scene("late-local", **LATE_LOCAL)
def late_local(s):
    if ends_late(s, None):
        comes_back_local(s, "local:auto", "waterfall\n")


@scene("late-local-picked", **LATE_LOCAL)
def late_local_picked(s):
    if ends_late(s, "local:strong"):
        comes_back_local(s, "local:strong", "strong\n")


FORGETS = (SWITCH_SH, "  _HMD_SW_OLD=$_HMD_SW_NEW\n  _HMD_SW_WAS=$_HMD_SW_TO\n", "  :\n")


@scene("late-local-forgotten", **LATE_LOCAL)
def late_local_forgotten(s):
    """The same with a supervisor that still holds the cloud command from before for the way back: the check in front of every start is all there is then."""
    if s.env["SC_PLUGIN"] == REPO:
        s.env["SC_PLUGIN"] = broken_plugin("forgets", FORGETS)
    if ends_late(s, "local:strong"):
        s.wait(lambda: len(s.starts()) == 3 or s.pty.poll() is not None)
        s.check("the launcher ends rather than start the cloud (I1)", len(s.starts()) == 2 and read(s.path("rc")) == "1", "\n".join(s.trace()))
        s.check("...and prints how to go on, on the local models only", re.findall(r"hmd via .*", s.terminal()) == ["hmd via local --resume " + s.sid], s.terminal())


# --------------------------------------------------------------------------------------------------------------------------------------- local sessions
@scene("live", strong_ctx=131072)
def live(s):
    if not s.launch("via", "local"):
        return
    s.check("a session started local is published as one", s.current() == ("local", "local", "local:auto"), s.state())
    pid = s.starts()[0]["pid"]
    url, token = read(s.path("gateway")).split()

    def turn(text):
        body = {"max_tokens": 16, "tools": [{"name": "Bash", "input_schema": {"type": "object"}}], "messages": [{"role": "user", "content": "rename one file"}, {"role": "assistant", "content": "ok"}, {"role": "user", "content": text}]}
        link = http.client.HTTPConnection(url.split("//")[1], timeout=30)
        link.request("POST", "/v1/messages", json.dumps(body).encode(), {"Authorization": "Bearer " + token})
        return json.loads(link.getresponse().read())["model"]

    s.check("(setup) the conversation is with the fast model, and stays there", [turn("one"), turn("two")] == ["qwen", "qwen"])
    s.phone("local:strong")
    s.outcome("local -> local is done without a restart", "done")
    s.check("the same claude goes on", len(s.starts()) == 1 and alive(pid) and not s.events("signal") and s.current() == ("local", "local", "local:strong"), s.trace())
    s.check("its next request goes to the chosen model: the conversation's pin is gone", turn("three") == "muse")
    s.check("nothing was written over the TUI", "heimdall" not in s.terminal(), s.terminal())
    status, said = s.hook("Stop")
    s.check("at the end of a turn the person is told; context there would start another turn", status == 0 and set(said or {}) == {"systemMessage"}, said)
    status, said = s.hook("UserPromptSubmit")
    s.check("the model is told with the next prompt", status == 0 and set(said or {}) == {"hookSpecificOutput"} and "local:strong" in json.dumps(said), said)
    s.check("...once", s.hook("UserPromptSubmit") == (0, None) and s.hook("Stop") == (0, None))
    s.forge("claude:default", confirm=True)
    s.outcome("a local-origin session is not moved to the cloud without the laptop's consent (I1)", "failed", "cloud-probe-failed")
    s.check("...not even probed", not s.events("probe") and len(s.starts()) == 1 and s.current()[1] == "local", s.trace())


@scene("update", sid="sid-13f")
def update(s):
    if not s.launch("--backend", "claude-code"):
        return
    s.phone("local:auto")
    if not s.outcome("(setup) on local", "done"):
        return
    s.log_mark("update-restart")
    pid, record = s.starts()[1]["pid"], s.record()
    s.write("update", "")
    s.wait(lambda: '"idle"' in read(s.home + "/.claude/sessions/%d.json" % pid))
    stop = json.loads(read(s.home + "/.claude/sessions/%d.json" % pid))["statusUpdatedAt"] / 1000
    rdir = s.starts()[1]["env"]["HMD_RESTART_DIR"]
    with open(rdir + "/req.tmp", "w") as handle:
        json.dump({"session_id": s.sid, "claude_pid": pid, "stop_ts": stop, "pending": {}}, handle)
    os.rename(rdir + "/req.tmp", rdir + "/req.json")
    os.kill(record["pid"], signal.SIGUSR1)
    s.wait(lambda: len(s.starts()) == 3)
    s.check("the trace is the journey's 06: back on local (I2), the first restart counted (I9)", s.trace() == expected("06-update-restart-stays-local"), "\n".join(s.trace()))
    s.check("the choice and the origin came through (I3)", s.wait(lambda: s.record() and s.record()["child"] not in (None, record["child"])) and s.current() == ("claude", "local", "local:auto"), s.state())
    log = read(s.path("launcher.log")).splitlines()
    s.check("the launcher itself was asked for local: a library that could not read the choice would start local too",
            log[-1].split(" ", 1)[1] == "argv=[--backend local] choice=local:auto origin=claude count=1 published=no", log)
    s.phone("claude:sonnet", confirm=True)
    s.outcome("and it can be switched on from there", "done")


# ---------------------------------------------------------------------------------------------------------------- I2, I3: a launcher that starts again
UNGUARDED = (SUPERVISE_SH, 'if _hmd_sv_is_local "$@"; then return 0; fi', "return 0")


@scene("refusals")
def refusals(s):
    def start(plugin=REPO, **env):
        s.write("claude.log", "")
        done = subprocess.run(["bash", T + "/launcher.sh"], cwd=s.repo, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=90,
                              env=dict(s.env, FAKE_CLAUDE_FIFO="", SC_PLUGIN=plugin, HMD_RESTART_COUNT="1", HMD_RESUME_SESSION_ID=s.sid, **env))
        return done.returncode, done.stdout.decode(), s.starts()

    s.write("script", "@0 exit 0\n")
    moved = {"SC_REENTER": "1", "HMD_SWITCH_CHOICE": "local:auto", "HMD_SWITCH_ORIGIN": "claude"}
    code, said, starts = start(**moved)  # no terminal: not supervised
    s.check("a session moved to local whose launcher cannot supervise starts nothing (I2)", code != 0 and starts == [] and "hmd via local --resume sid-refusals" in said, (code, said, starts))
    code, said, starts = start(HMD_AUTO_RESTART="off", **moved)
    s.check("...also with restarts switched off", code != 0 and starts == [], (code, said, starts))
    code, said, starts = start(SC_COMMAND="local", **moved)
    s.check("...and a command that is local is run as it is", code == 0 and [e["gateway"] for e in starts] == [True] and "HMD_SWITCH_CHOICE" not in starts[0]["env"], (code, said, starts))
    code, said, starts = start(HMD_LAUNCHER_PID="1", HMD_SWITCH_CHOICE="local:auto", HMD_SWITCH_ORIGIN="local", HMD_LOCAL_STRATEGY_FILE="/x")
    s.check("the choice of another launcher is not ours (I3)", code == 0 and [e["gateway"] for e in starts] == [False]
            and not {"HMD_SWITCH_CHOICE", "HMD_SWITCH_ORIGIN", "HMD_LOCAL_STRATEGY_FILE"} & set(starts[0]["env"]), (code, said, starts))
    unguarded = broken_plugin("no-guard", UNGUARDED)
    s.check("mutant: without the guard the cloud claude is started", [e["gateway"] for e in start(plugin=unguarded, **moved)[2]] == [False])


@scene("no-library", sid="sid-no-library")
def no_library(s):
    s.env.update({"SC_PLUGIN": broken_plugin("no-library", (SWITCH_SH, "", None)), "SC_REENTER": "1", "HMD_SWITCH_CHOICE": "local:auto", "HMD_SWITCH_ORIGIN": "claude",
                  "HMD_RESTART_COUNT": "1", "HMD_RESUME_SESSION_ID": s.sid})
    s.pty = subprocess.Popen([sys.executable, "-I", T + "/pty.py", "60", s.path("out"), s.path("rc"), "bash", T + "/launcher.sh"], cwd=s.repo, env=s.env, stdin=subprocess.DEVNULL)
    s.wait(lambda: s.pty.poll() is not None)
    s.check("supervised, but the switch library is gone: nothing is started (I2)", s.starts() == [] and read(s.path("rc")) == "1"
            and "hmd via local --resume sid-no-library" in s.terminal(), (read(s.path("rc")), s.terminal(), s.trace()))


# ------------------------------------------------------------------------------------------------------------------------------------------- mutants
def mutant(name, body, *edits, **options):
    """`body` against a library with one line broken: the scene's trace must no longer be the journey's."""
    def run(s):
        s.env["SC_PLUGIN"] = broken_plugin(name, *edits)
        body(s)
        red = [label.split(": ", 1)[1] for ok, label, _ in s.results if not ok and "(setup)" not in label]
        s.results = [(True, "%s: caught by '%s'" % (s.name, red[0]), "")] if red else [(False, "%s: SURVIVED" % s.name, "\n".join(s.trace()))]
    SCENES.append(("mutant " + name, run, options))


mutant("proof-ignored", preflight_fails, (SWITCH_SH, 'if [ "$(_hmd_sw_field "$out" ok)" != 1 ]; then', "if false; then"))
mutant("files-unchecked", files_gone, (SWITCH_SH, "if ! _hmd_sw_complete new || ! _hmd_sw_complete old; then", "if false; then"))
mutant("late-end-forgotten", late_local, (SWITCH_SH, "stopping) _hmd_sw_settle; _hmd_sw_fail term-ignored ;;", "stopping) _hmd_sw_fail term-ignored ;;"), **LATE_LOCAL)
mutant("late-pick-forgotten", late_local_picked, (SWITCH_SH, '  _hmd_sw_settle\n  _HMD_SW_CHOICE=$_HMD_SW_TO\n', '  _HMD_SW_CHOICE=$_HMD_SW_TO\n'), **LATE_LOCAL)
mutant("back-on-default", never_ready, (SWITCH_SH, ' --session "$sid" --back 1)', ' --session "$sid")'), script="@0 set status=idle\n@2 set status=idle\n", env={"HMD_SWITCH_READY_S": "3"})
mutant("answer-unnoticed", other_answered, (SWITCH_SH, '  _hmd_sw_exact "$reason"\n', ""), script="@0 set status=idle\n@2 set status=idle\n", env={"HMD_SWITCH_READY_S": "3"})
mutant("late-end-unguarded", late_local_forgotten, FORGETS, UNGUARDED, **LATE_LOCAL)
mutant("rollback-to-new", new_dies, (SWITCH_SH, "  _hmd_sw_use old\n", "  _hmd_sw_use new\n"), sid="sid-13d", script="@0 set status=idle\n@1 exit 1\n@2 set status=idle\n")
mutant("choice-forgotten", update, (SWITCH_SH, 'export HMD_SWITCH_CHOICE="$_HMD_SV_CHOICE"', "export HMD_SWITCH_CHOICE="), sid="sid-13f")
mutant("request-not-reread", late_cancel, (SWITCH_SH, '  _hmd_sw_wanted || return 0\n  _hmd_sv_log "switch', '  _hmd_sw_status switching\n  _hmd_sv_log "switch'))


# ---------------------------------------------------------------------------------------------------------------------------- the parts on their own
@scene("sources")
def sources(s):
    text = {name: "\n".join(line for line in read(os.path.join(LIB, name)).splitlines() if not line.lstrip().startswith("#")) for name in (SUPERVISE_SH, SWITCH_SH)}
    signals = {call.strip() for body in text.values() for call in re.findall(r"\bkill [^;|&)\n]*", body)}
    s.check("the supervisor sends TERM only, to its own child or its own preflight (I5)", signals == {
        'kill -0 "$_HMD_SV_PID" 2>/dev/null', 'kill -TERM "$_HMD_SV_PID" 2>/dev/null', 'kill -0 "$_HMD_SW_PROOF" 2>/dev/null',
        'kill -TERM "$_HMD_SW_PROOF" 2>/dev/null', 'kill -0 "$pid" 2>/dev/null'}, signals)
    said = subprocess.run(["bash", "-c", """set -euo pipefail; . "$1"
        _HMD_SW_CLOUD=claude _HMD_SW_CLAUDE=claude _HMD_SW_LOCAL=/x/heimdall-local _HMD_SW_DIR=/x _HMD_SW_EXEC= _HMD_SW_CHOICE= _HMD_SW_BASE=(--agent heimdall) _HMD_SW_OLD=
        for _HMD_SW_NEW in $'ai=claude\\narg=--model\\narg=opus' $'ai=local\\narg=--model\\narg=default' '' 'reason=unknown-id'; do _hmd_sw_use new; echo "$_HMD_SV_BIN ${_HMD_SV_ARGS[*]}"; done""",
                           "_", os.path.join(LIB, SUPERVISE_SH)], stdout=subprocess.PIPE, stderr=subprocess.STDOUT).stdout.decode()
    s.check("only a plan that says claude becomes a cloud command (I1)", said.splitlines() == [
        "claude --model opus --agent heimdall", "/x/heimdall-local run -- claude --model default --agent heimdall"] + ["/x/heimdall-local run -- claude --agent heimdall"] * 2, said)
    clean = subprocess.run(["bash", "-c", 'set -euo pipefail; before=$(compgen -v); . "$1"; trap -p; diff <(echo "$before") <(compgen -v | grep -v "^before$")', "_", os.path.join(LIB, SUPERVISE_SH)],
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    s.check("sourcing defines functions only", clean.stdout == b"", clean.stdout.decode())


@scene("guard")
def guard(s):
    """The one check in front of every start, in each situation: what the last child ran on | the choice and the origin an update restart brought | the state of a switch
    | was its request confirmed -> is a cloud command started?"""
    table = {
        "a session that never was local": ("cloud", "", "", "", "0", True),
        "...nor one before its first start": ("", "", "", "", "0", True),
        "...nor one the phone had put on another Claude": ("", "claude:opus", "claude", "", "0", True),
        "...nor one that started local and was moved to the cloud": ("", "claude:opus", "local", "", "0", True),
        "a restart of a session on local": ("", "local:auto", "claude", "", "0", False),
        "a restart of a session that started local": ("", "", "local", "", "0", False),
        "a session on local, no switch in hand (a stale way back)": ("local", "", "", "", "1", False),
        "...whatever choice is written down": ("local", "claude:default", "claude", "", "1", False),
        "...while a switch is still being proved": ("local", "local:auto", "claude", "preparing", "1", False),
        "...or waits for a safe moment": ("local", "local:auto", "claude", "waiting", "1", False),
        "a confirmed switch from local to the cloud": ("local", "local:auto", "claude", "leaving", "1", True),
        "...one that was not confirmed": ("local", "local:auto", "claude", "leaving", "0", False),
        "a switch to local that failed goes back to the cloud it came from": ("local", "", "claude", "starting", "0", True),
        "...also when its claude had to be ended": ("local", "", "claude", "stopping", "0", True),
        "...and not a second time": ("local", "local:auto", "claude", "restoring", "1", False),
        "a choice that is none of the table": ("", "clod:opus", "claude", "", "1", False)}
    for label, (ran, choice, origin, state, sure, started) in table.items():
        for command, allowed in ((["claude", "--agent", "heimdall"], started), (["/x/heimdall-local", "run", "--", "claude"], True)):
            done = subprocess.run(["bash", "-c", """set -euo pipefail; . "$1"; _hmd_sv_carried
                _HMD_SV_RAN=$2 _HMD_SV_CHOICE=$3 _HMD_SV_ORIGIN=$4 _HMD_SW_STATE=$5 _HMD_SW_CONFIRMED=$6 _HMD_SW_SID=sid-1; shift 6
                if _hmd_sv_allowed "$@"; then echo started; fi""", "_", os.path.join(LIB, SUPERVISE_SH), ran, choice, origin, state, sure] + command,
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT).stdout.decode()
            if allowed != (done == "started\n") or (not allowed and "hmd via local --resume sid-1" not in done):
                s.check(label, False, (command, done))
                break
        else:
            s.check(label, True)


@scene("engine")
def engine(s):
    import io
    import hmd_local_llama
    import hmd_local_strategy
    path = s.path("strategy")
    os.environ["HMD_LOCAL_STRATEGY_FILE"] = path

    class Client:
        base_url, during = "http://x", staticmethod(lambda: None)

        def models(self):
            return {"qwen": 131072, "muse": 131072, "decide": 8192}

        def noul(self, *_):
            return 0.0

        def stream(self, body, timeout=None, stop=None):
            self.during()
            events = ({"type": "message_start", "message": {"model": body["model"]}},
                      {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": "ok"}},
                      {"type": "message_stop"})
            return io.BytesIO(b"".join(b"data: %s\n\n" % json.dumps(event).encode() for event in events)), io.BytesIO()

    client = Client()
    model = hmd_local_strategy.Engine(dict(hmd_local_llama.load_config(s.path("no-such.json")), strategy="strong"), client)
    body = {"tools": [{"name": "Bash"}], "messages": [{"role": "user", "content": "x"}, {"role": "assistant", "content": "y"}, {"role": "user", "content": "z"}]}

    def answered():
        return model.handle(dict(body), False, [])[1]["model"]

    def choose(text):
        s.write("strategy", text)

    s.check("no file: local.json's strategy", answered() == "muse")
    choose("fast\n")
    s.check("the file's strategy from the next request on, whatever the conversation was pinned to", answered() == "qwen")
    choose("strong; rm -rf /\n")
    s.check("anything outside the closed set changes nothing", answered() == "qwen")
    choose("strong\n")
    client.during = lambda: (choose("fast\n"), setattr(client, "during", lambda: None), answered())
    s.check("a request still being answered when the strategy changes...", answered() == "muse")
    s.check("...does not pin the old model again", answered() == "qwen")
    del os.environ["HMD_LOCAL_STRATEGY_FILE"]


@scene("gate")
def gate(s):
    now, pid = int(time.time()), 424242
    os.makedirs(s.home + "/.claude/sessions")
    s.write("ps", "#!/bin/sh\nprintf '%s 1 claude\\n' 424242\ncat \"$SC_DIR/children\" 2>/dev/null\nexit 0\n")
    os.chmod(s.path("ps"), 0o755)

    def ask(*argv, status="idle", since=5, key=60, child="", **env):
        session = {"pid": pid, "sessionId": s.sid, "cwd": s.repo, "status": status, "statusUpdatedAt": (now - since) * 1000, "startedAt": now * 1000}
        with open(s.home + "/.claude/sessions/%d.json" % pid, "w") as handle:
            json.dump(session, handle)
        os.utime(s.path("tty"), (now - key, now - key))
        s.write("children", child)
        done = subprocess.run([REPO + "/bin/heimdall-restart-gate"] + list(argv or ("--for", "switch", "--pid", str(pid))), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=dict(known, **env))
        return done.returncode, done.stdout.decode().strip()

    known = dict(s.env, HMD_SUPERVISED="1", HMD_RESTART_NOW=str(now), HMD_RESTART_PS_CMD=s.path("ps"))
    del known["HMD_SWITCH_SETTLE_S"]
    os.makedirs(s.hh + "/restart")
    s.write("home/.heimdall/no-auto-restart", "")
    s.write("home/.heimdall/restart/last.json", '{"ts": %d, "targets": {"hmd": "1"}}' % now)
    s.write("home/.heimdall/restart/defer-until", str(now + 600))
    os.makedirs(s.repo + "/.git/rebase-merge")
    s.check("safe: idle 5 s, keyboard quiet 60 s; what only an update asks about is not looked at", ask() == (0, "SAFE"), ask())
    s.check("a turn is running", ask(status="busy") == (1, "UNSAFE not-idle"))
    s.check("idle for 2 s only", ask(since=2) == (1, "UNSAFE settling"))
    s.check("a keystroke 20 s ago", ask(key=20) == (1, "UNSAFE user-active"))
    s.check("a background job of claude", ask(child="%d %d /bin/zsh -c make\n" % (pid + 1, pid)) == (1, "UNSAFE task-live"))
    s.check("not supervised", ask(HMD_SUPERVISED="0") == (1, "UNSAFE not-supervised"))
    s.check("a claude nobody knows", ask("--for", "switch", "--pid", "99") == (1, "UNSAFE signal-unreadable"))
    s.check("a wrong option is no verdict", [ask(*argv) for argv in (("--for", "switch"), ("--for", "update", "--pid", "9"), ("--pid", "9"), ("--for", "switch", "--pid", "x"),
                                                                     ("--for", "switch", "--pid", "9", "--now"))] == [(2, "")] * 5)
    s.check("an update still asks about all of it", ask("--req", s.path("none")) == (1, "UNSAFE opt-out"))


def run(entry):
    name, function, options = entry
    s, began = None, time.time()
    try:
        s = Scene(name.replace(" ", "-"), **options)
        function(s)
    except Exception as exc:  # reported as this scene's failure
        if s is None:
            return [(False, name + ": could not be set up", repr(exc))]
        s.check("the scene ran to its end", False, "%r at line %s" % (exc, exc.__traceback__.tb_next and exc.__traceback__.tb_next.tb_lineno))
    finally:
        if s is not None:
            s.close()
            TOOK.append((time.time() - began, name))
    return s.results


TOOK = []
wanted = [entry for entry in SCENES if not ONLY or entry[0] in ONLY]
passes = failures = 0
with concurrent.futures.ThreadPoolExecutor(max_workers=len(wanted) or 1) as pool:
    for results in pool.map(run, wanted):
        for ok, label, detail in results:
            passes += bool(ok)
            failures += not ok
            print("  %s %s" % ("ok  " if ok else "FAIL", label))
            if detail:
                print("       " + detail.replace("\n", "\n       "))
print("\n  supervise-switch: %d passed, %d failed; the slowest scenes: %s" % (passes, failures, ", ".join("%s %d s" % (name, took) for took, name in sorted(TOOK)[:-4:-1])))
sys.exit(1 if failures or not wanted else 0)
EOF
env -i PATH="$PATH" HOME="$T" TMPDIR="$T" LC_ALL=C python3 -I -B "$T/scenes.py" "$REPO" "$T" "$@"
