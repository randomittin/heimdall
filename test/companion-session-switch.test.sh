#!/usr/bin/env bash
# test/companion-session-switch.test.sh
#
# The phone side of switching the model or AI of a running hmd session (docs/superpowers/specs/2026-12-29-phone-model-ai-switch.md,
# sections 4.3, 5 and 6): the sealed `session-switch` command driven through the REAL bin/heimdall-relay-client against
# test/lib/fake-relay.py (the paired phone is this driver, sealing with the real bin/lib/hmd_relay_e2e.py), the `ai_switch` state block,
# `switch-v1`, `hmd app remote-cloud`, and the direct route. A stand-in launcher is a process that only traps SIGUSR1, publishing its
# record through the real bin/lib/hmd_session_switch.py verbs; the local models are test/lib/fake_llama.py. Temp HOME / HEIMDALL_HOME per
# repo, nothing of the operator's is read or signalled; the suite reaps every process it starts.
#
# The rate limit of section 6 (3 switches a minute, 10 an hour) and the global budget are why the repos are many: a refusal of the
# action's own spends nothing, an accepted or attempted switch spends a token.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPROOT="$(mktemp -d "${TMPDIR:-/tmp}/companion-switch.XXXXXX")"
trap 'rm -rf "$TMPROOT"' EXIT
export TMPDIR="$TMPROOT"

echo "companion-session-switch (session-switch through the real relay client)"
for tool in python3 git; do
  command -v "$tool" >/dev/null 2>&1 || { printf 'FATAL: required tool missing: %s\n\n0 passed, 1 failed\n' "$tool"; exit 1; }
done

# nothing from the operator's session may reach the clients under test
unset CLAUDE_SESSION_ID SESSION_ID CLAUDE_CODE_SESSION_ID CLAUDE_CONFIG_DIR CLAUDE_CODE_ENTRYPOINT HMD_AGENT_TYPE HMD_JUDGMENT \
  HMD_UI_CONTROLS HMD_LOCAL_SESSION_URL HMD_LAUNCHER_PID HMD_SWITCH_ORIGIN HMD_SWITCH_CHOICE HEIMDALL_REPO HEIMDALL_REPO_POLICY \
  HEIMDALL_NO_1M HEIMDALL_MODEL_OPUS HEIMDALL_MODEL_SONNET HEIMDALL_MODEL_HAIKU HEIMDALL_MODEL_FABLE HMD_RELAY_EVENT_LOG
export HMD_SESSION_LOGIN_STORE=file HEIMDALL_FALLBACK_ASSUME_REACHABLE=0 HEIMDALL_FALLBACK_PROBE_TIMEOUT=1 HMD_UI_COMPANION_PANELS=0

ROOT="$ROOT" TMPROOT="$TMPROOT" python3 - <<'PY'
import atexit, json, os, re, signal, socket, stat, subprocess, sys, threading, time, urllib.error, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from importlib.util import module_from_spec, spec_from_file_location

ROOT, TMP = os.environ["ROOT"], os.environ["TMPROOT"]
LIB = os.path.join(ROOT, "bin", "lib")
RELAY_CLIENT = os.path.join(ROOT, "bin", "heimdall-relay-client")
APP = os.path.join(ROOT, "bin", "heimdall-app")
UI_BIN = os.path.join(ROOT, "bin", "heimdall-ui")
FAKE_RELAY = os.path.join(ROOT, "test", "lib", "fake-relay.py")
FAKE_LLAMA = os.path.join(ROOT, "test", "lib", "fake_llama.py")
PROTOCOL = os.path.join(LIB, "hmd_session_switch.py")
CHILD = 424242  # the claude below a launcher: only its sessions/<pid>.json is ever read
PASSED, FAILED, PROCS = [], [], []


def check(name, ok, detail=""):
    if ok:
        PASSED.append(name)
        print("  ok   %s" % name)
    else:
        FAILED.append(name)
        print("  FAIL %s%s" % (name, "\n       got: %.600r" % (detail,) if detail != "" else ""))


def refused(name, ack, code):
    check(name, ack.get("ok") is False and ack.get("detail") == code, ack)


def load(path, name):
    spec = spec_from_file_location(name, path)
    module = module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


E2E = load(os.path.join(LIB, "hmd_relay_e2e.py"), "hmd_relay_e2e")


def cleanup():
    for proc in reversed(PROCS):
        if proc.poll() is None:
            proc.terminate()
    for proc in reversed(PROCS):
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


atexit.register(cleanup)
signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))


def spawn(argv, **kwargs):
    kwargs.setdefault("stdin", subprocess.DEVNULL)
    kwargs.setdefault("stdout", subprocess.DEVNULL)
    kwargs.setdefault("stderr", subprocess.DEVNULL)
    proc = subprocess.Popen(argv, **kwargs)
    PROCS.append(proc)
    return proc


def wait_for(test, seconds=15.0, step=0.05):
    end = time.monotonic() + seconds
    while True:
        got = test()
        if got:
            return got
        if time.monotonic() >= end:
            return got
        time.sleep(step)


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def get(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read()


def put(path, text, mode=0o600):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)
    os.chmod(path, mode)


class World:
    """One repo with its own HOME and HEIMDALL_HOME, so no two phases can see each other's launchers or switches."""

    def __init__(self, name):
        base = os.path.join(TMP, name)
        self.home = os.path.join(base, "home")
        self.hh = os.path.join(self.home, ".heimdall")
        os.makedirs(os.path.join(self.home, ".claude"))
        os.makedirs(os.path.join(base, "repo"))
        self.repo = os.path.realpath(os.path.join(base, "repo"))
        self.base = base
        self.env = dict(os.environ, HOME=self.home, HEIMDALL_HOME=self.hh)
        for args in (["init", "-q"], ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "x"]):
            subprocess.run(["git", "-C", self.repo] + args, env=self.env, check=True, stdout=subprocess.DEVNULL)
        sid = "11111111-2222-3333-4444-555555555555"
        put(os.path.join(self.home, ".claude", "sessions", "%d.json" % CHILD),
            json.dumps({"pid": CHILD, "sessionId": sid, "status": "idle"}))
        turn = {"type": "assistant", "isSidechain": False, "message": {"model": "claude-opus-5-6", "usage": {
            "input_tokens": 48000, "cache_read_input_tokens": 100, "cache_creation_input_tokens": 100, "output_tokens": 11}}}
        put(os.path.join(self.home, ".claude", "projects", "-work-repo", sid + ".jsonl"), json.dumps(turn) + "\n")

    def local(self, base_url):
        put(os.path.join(self.hh, "local.json"), json.dumps({"base_url": base_url, "roles": {"fast": "qwen", "strong": "muse"}}))

    def protocol(self, *args):
        done = subprocess.run([sys.executable, PROTOCOL] + [str(a) for a in args], env=self.env, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, universal_newlines=True, timeout=60)
        if done.returncode != 0:
            raise RuntimeError("protocol %s: %s %s" % (args, done.stdout, done.stderr))

    def publish(self, proc, *extra, ai="claude"):
        self.protocol("publish", "--pid", proc.pid, "--repo", self.repo, "--ai", ai, "--child", CHILD, "--cloud-ready", "1", *extra)

    def file(self, proc, name):
        return os.path.join(self.hh, "restart", str(proc.pid), name)

    def audit(self):
        path = os.path.join(self.repo, ".heimdall", "ui", "controls-audit.jsonl")
        return [json.loads(line) for line in get(path).splitlines()] if os.path.exists(path) else []


def launcher(world):
    """A process standing in for the supervisor: it traps USR1 (untrapped it would end it) and counts each one."""
    mark = os.path.join(world.base, "usr1-%d" % len(PROCS))
    code = ("import signal, sys, time\n"
            "mark = sys.argv[1]\n"
            "def got(*_):\n"
            "    with open(mark, 'a') as handle:\n"
            "        handle.write('usr1\\n')\n"
            "signal.signal(signal.SIGUSR1, got)\n"
            "open(mark + '.ready', 'w').close()\n"
            "while True:\n"
            "    time.sleep(0.2)\n")
    proc = spawn([sys.executable, "-c", code, mark])
    wait_for(lambda: os.path.exists(mark + ".ready"))
    return proc, lambda: len(get(mark).splitlines()) if os.path.exists(mark) else 0


class Phone:
    """A real relay client bound to a fake relay, and the paired phone's side of it."""

    def __init__(self, world, deadline="8"):
        base = os.path.join(world.base, "relay")
        self.log, self.ctl = os.path.join(base, "log"), os.path.join(base, "ctl")
        os.makedirs(self.log)
        os.makedirs(self.ctl)
        port, ui_port = free_port(), free_port()
        spawn([sys.executable, FAKE_RELAY, "serve", str(port), "--log", self.log, "--ctl", self.ctl])
        wait_for(lambda: socket.socket().connect_ex(("127.0.0.1", port)) == 0)
        private, public = E2E.generate_keypair()
        put(os.path.join(self.ctl, "bind-device"), E2E.pub_b64(public))
        events = os.path.join(base, "client.out")
        with open(events, "w") as out, open(os.path.join(base, "client.err"), "w") as err:
            spawn([RELAY_CLIENT, "--relay", "http://127.0.0.1:%d" % port, "--repo", world.repo, "--ui-port", str(ui_port)],
                  stdout=out, stderr=err, env=dict(world.env, HMD_UI_CONTROL_DEADLINE_S=deadline))
        bound = wait_for(lambda: '"event":"device_bound"' in get(events).replace(" ", ""), 20)
        if not bound:
            raise RuntimeError("relay client never bound: %s" % get(os.path.join(base, "client.err")))
        pair = next(json.loads(line) for line in get(events).splitlines() if '"pair_init"' in line)
        self.sid = pair["qr"]["session_id"]
        self.key = E2E.derive_session_key(private, E2E.pub_from_b64(pair["qr"]["hmd_pubkey"]), self.sid)
        self.seq, self.read, self.opened = 0, 0, []

    def frames(self):
        """The frames hmd sent so far, opened: (type, plaintext)."""
        path = os.path.join(self.log, "frames.ndjson")
        if not os.path.exists(path):
            return self.opened
        with open(path, encoding="utf-8") as handle:
            lines = handle.read().split("\n")[:-1]  # the last piece is empty or a line still being written
        for line in lines[self.read:]:
            env = json.loads(line)
            if env.get("sender") != "hmd":
                continue
            plain = E2E.open_(self.key, env["seq"], "hmd", env.get("nonce"), env.get("ciphertext"))
            self.opened.append((env.get("type"), json.loads(plain.decode("utf-8"))))
        self.read = len(lines)
        return self.opened

    def send(self, params, action="session-switch"):
        """The sealed command; its ack, or {} when none came."""
        self.seq += 1
        nonce, sealed = E2E.seal(self.key, self.seq, "device", json.dumps({"action": action, "params": params}).encode("utf-8"))
        envelope = {"v": 1, "session_id": self.sid, "seq": self.seq, "sender": "device", "type": "command",
                    "nonce": nonce, "ciphertext": sealed, "payload": None}
        name = os.path.join(self.ctl, "%03d" % self.seq)
        put(name + ".tmp", json.dumps(envelope))
        os.rename(name + ".tmp", name + ".json")
        return wait_for(lambda: next((p for _t, p in self.frames() if p.get("of_seq") == self.seq), None)) or {}

    def state(self, test=lambda switch: True, seconds=15):
        """The newest state frame, once its ai_switch passes `test`; {} when none did in time."""
        def newest():
            frame = next((p for t, p in reversed(self.frames()) if t == "state" and "ai_switch" in p.get("state", {})), None)
            return frame if frame and test(frame["state"]["ai_switch"]) else None
        return wait_for(newest, seconds, 0.2) or {}


def app(world, args, tty=False):
    """`hmd app ...` through bin/heimdall-app; with tty, on a real pseudo-terminal as a person would type it."""
    command = [APP] + args
    if tty:
        wrapper = "import os, pty, sys\nsys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))\n"
        command = [sys.executable, "-c", wrapper] + command
    done = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=world.env,
                          cwd=world.repo, timeout=60)
    return done.returncode, done.stdout.decode("utf-8", "replace").replace("\r", "")


llama_port = os.path.join(TMP, "llama.port")
spawn([sys.executable, FAKE_LLAMA, "--port-file", llama_port, "--log", os.path.join(TMP, "llama.log")])
wait_for(lambda: os.path.exists(llama_port) and get(llama_port).strip())
LLAMA = "http://127.0.0.1:%s" % get(llama_port).strip()


class Odd(BaseHTTPRequestHandler):
    """A local server answering /v1/models with something nested too deep to read: the laptop cannot tell what it can do. (A listing
    that only has the wrong parts is not that: it reads as no local server.)"""

    def log_message(self, *_):
        return

    def do_GET(self):
        body = b"[" * 500000
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


odd_server = ThreadingHTTPServer(("127.0.0.1", 0), Odd)
threading.Thread(target=odd_server.serve_forever, daemon=True).start()
ODD = "http://127.0.0.1:%d" % odd_server.server_address[1]
black_hole = socket.socket()  # connections are accepted by the kernel and never answered
black_hole.bind(("127.0.0.1", 0))
black_hole.listen(64)
BLACK_HOLE = "http://127.0.0.1:%d" % black_hole.getsockname()[1]


def phase_refusals_and_cloud():
    """Every refusal of 5.2 in its order, I1, the laptop consent, the audit line and the rate limit."""
    a = World("a")
    a.local(LLAMA)
    phone = Phone(a)
    first = phone.state()
    switch = first.get("state", {}).get("ai_switch")
    check("no launcher: ai_switch says unsupervised and offers nothing", switch == {
        "v": 1, "supported": False, "reason": "unsupervised", "origin": None, "current": None, "session_tokens": None,
        "choices": [], "pending": None, "last": None}, switch)
    check("while unsupported there is no switch-v1 cap and no session-switch action",
          first and "switch-v1" not in first["caps"] and "session-switch" not in first["state"]["controls"]["actions"],
          first.get("caps"))

    for params in ({}, {"choice": 7}, {"choice": "local:auto", "extra": 1}, {"choice": "local:auto", "confirm": "yes"}):
        refused("bad-params for %s (before unsupervised)" % json.dumps(params), phone.send(params), "bad-params")
    refused("a forced command on a session that cannot be switched: unsupervised", phone.send({"choice": "local:auto"}),
            "unsupervised")
    controls = os.path.join(LIB, "companion_ui_controls.py")
    subprocess.run([sys.executable, controls, "off", "--repo", a.repo], env=a.env, check=True, stdout=subprocess.DEVNULL)
    refused("the kill switch answers first: controls-off, even for bad params", phone.send({"choice": 7}), "controls-off")
    subprocess.run([sys.executable, controls, "on", "--repo", a.repo], env=a.env, check=True, stdout=subprocess.DEVNULL)

    one, signals = launcher(a)
    two, _ = launcher(a)
    a.publish(one)
    a.publish(two)
    refused("two live launchers: multiple-sessions", phone.send({"choice": "local:auto"}), "multiple-sessions")
    a.protocol("unpublish", "--pid", two.pid)
    a.publish(one, ai="codex")
    refused("another CLI: backend-unsupported", phone.send({"choice": "local:auto"}), "backend-unsupported")

    a.publish(one)
    frame = phone.state(lambda s: s["supported"])
    switch = frame.get("state", {}).get("ai_switch", {})
    check("supported: the running choice, with model and size from the transcript",
          switch.get("current") == {"ai": "claude", "choice": "claude:default", "model": "claude-opus-5-6"}
          and switch.get("session_tokens") == 48211 and switch.get("origin") == "claude", switch)
    offered = {c["id"]: c for c in switch.get("choices", [])}
    check("cloud choices ask to confirm, local ones do not, a model that is too small says so",
          offered.get("claude:opus", {}).get("confirm") is True and offered["claude:opus"]["available"]
          and offered.get("local:auto", {}).get("confirm") is False and offered["local:auto"]["available"]
          and offered.get("local:strong", {}).get("reason") == "context-too-small", offered)
    check("supported: the frame lists switch-v1 and session-switch is usable",
          "switch-v1" in frame.get("caps", []) and "session-switch" in frame["state"]["controls"]["actions"], frame.get("caps"))
    check("no absolute path or e-mail in ai_switch", not re.search(r"/(Users|home|private|tmp|var)/|@", json.dumps(switch)), switch)

    refused("an id outside the table: unknown-id", phone.send({"choice": "claude:gpt"}), "unknown-id")
    refused("a path is not a choice: unknown-id", phone.send({"choice": "../../etc/passwd", "confirm": True}), "unknown-id")
    refused("a model the conversation does not fit: choice-unavailable", phone.send({"choice": "local:strong"}),
            "choice-unavailable")
    refused("a change to the cloud needs confirm: confirm-required", phone.send({"choice": "claude:opus"}), "confirm-required")
    a.protocol("status", "--pid", one.pid, "--id", "w-0000000a", "--choice", "local:fast", "--state", "switching")
    refused("while it is switching: switch-in-progress", phone.send({"choice": "local:auto"}), "switch-in-progress")
    a.protocol("conclude", "--pid", one.pid, "--id", "w-0000000a", "--choice", "local:fast", "--outcome", "failed")

    # I1: a session that started local goes to the cloud only with the laptop's consent and confirm:true
    a.publish(one, "--origin", "local", "--choice", "local:auto", ai="local")
    asked = a.file(one, "switch.json")
    refused("I1: from a local start without consent: not-allowed", phone.send({"choice": "claude:opus", "confirm": True}),
            "not-allowed")
    refused("not-allowed comes before confirm-required", phone.send({"choice": "claude:opus"}), "not-allowed")
    consent = os.path.join(a.hh, "remote-cloud.json")
    code, out = app(a, ["remote-cloud", "on"])
    check("remote-cloud on without a terminal is refused and writes nothing",
          code != 0 and "terminal" in out and not os.path.exists(consent), (code, out))
    code, out = app(a, ["remote-cloud", "on"], tty=True)
    check("remote-cloud on typed at a terminal writes the consent, 0600",
          code == 0 and "remote cloud: on" in out and json.loads(get(consent))["enabled"] is True
          and stat.S_IMODE(os.stat(consent).st_mode) == 0o600, (code, out))
    code, out = app(a, ["remote-cloud", "off"])
    code2, out2 = app(a, ["remote-cloud", "status"])
    check("remote-cloud off needs no terminal and status says off",
          code == 0 and code2 == 0 and "remote cloud: off" in out2, (out, out2))
    refused("consent withdrawn: not-allowed again", phone.send({"choice": "claude:opus", "confirm": True}), "not-allowed")
    app(a, ["remote-cloud", "on"], tty=True)
    guard = subprocess.run(["bash", "-c", '. "$0"; hmd_local_guard app remote-cloud on', os.path.join(LIB, "hmd-local-launch.sh")],
                           env=dict(a.env, HMD_LOCAL_SESSION_URL="http://127.0.0.1:1"), stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=30)
    check("inside a local session hmd refuses remote-cloud (hmd_local_guard)", guard.returncode == 3, guard)
    refused("consent without confirm: confirm-required", phone.send({"choice": "claude:opus"}), "confirm-required")
    check("nothing was written for any refused request", not os.path.exists(asked))

    before = signals()
    ack = phone.send({"choice": "claude:opus", "confirm": True, "rid": "s-1"})
    check("I1: consent and confirm: accepted, at-idle, a fresh w- id and no detail",
          ack.get("ok") is True and re.fullmatch(r"w-[0-9a-f]{8}", ack.get("id", "")) is not None and "detail" not in ack
          and ack.get("result") == {"choice": "claude:opus", "effective": "at-idle"}, ack)
    request = json.loads(get(asked)) if os.path.exists(asked) else {}
    check("switch.json holds the confirmed request and where it came from (0600)",
          request.get("id") == ack.get("id") and request.get("choice") == "claude:opus" and request.get("from") == "local:auto"
          and request.get("confirm") is True and request.get("cancel") is False and stat.S_IMODE(os.stat(asked).st_mode) == 0o600,
          request)
    check("the launcher was signalled", wait_for(lambda: signals() > before), signals())
    frame = phone.state(lambda s: (s.get("pending") or {}).get("id") == ack.get("id"))
    check("the phone sees it queued", frame.get("state", {}).get("ai_switch", {}).get("pending", {}).get("status") == "queued",
          frame.get("state", {}).get("ai_switch"))
    line = a.audit()[-1]
    check("one audit line: the action, choice and confirm, the device, the id, via relay",
          line["action"] == "session-switch" and line["ok"] is True and line["params"] == {"choice": "claude:opus", "confirm": True}
          and line["id"] == ack.get("id") and re.fullmatch(r"[0-9a-f]{8}", line["device"]) and line["via"] == "relay", line)

    ack = phone.send({"choice": "local:auto"})
    check("choosing the running choice cancels the waiting request",
          ack.get("ok") is True and ack.get("detail") == "cancelled" and json.loads(get(asked))["cancel"] is True, ack)
    os.remove(asked)
    os.mkdir(asked)
    refused("the request cannot be written: write-failed", phone.send({"choice": "claude:opus", "confirm": True}), "write-failed")
    os.rmdir(asked)
    ack = phone.send({"choice": "claude:opus", "confirm": True})
    check("the fourth switch in a minute: rate-limited with a wait",
          ack.get("ok") is False and ack.get("detail") == "rate-limited" and 1 <= ack.get("retry_after_s", 0) <= 20
          and not os.path.exists(asked), ack)
    refused("its own refusals still come before rate-limited", phone.send({"choice": "claude:gpt"}), "unknown-id")
    logged = json.dumps(a.audit())
    check("an id outside the table is never written to the audit log", "claude:gpt" not in logged and "passwd" not in logged)


def phase_local_and_resend():
    """Local to local, the rid and unchanged answers, unavailable, and the signal sent again while unacknowledged."""
    b = World("b")
    b.local(LLAMA)
    one, signals = launcher(b)
    b.publish(one, "--origin", "local", ai="local")
    phone = Phone(b)
    phone.state(lambda s: s["supported"])
    asked = b.file(one, "switch.json")
    ack = phone.send({"choice": "local:fast", "rid": "s-2"})
    check("local to local: accepted without confirm, effective next-request",
          ack.get("ok") is True and ack.get("result") == {"choice": "local:fast", "effective": "next-request"}, ack)
    first, written = ack.get("id"), os.stat(asked).st_ino
    dup = phone.send({"choice": "local:fast", "rid": "s-2"})
    check("a repeated rid gets the stored ack with dup and writes nothing",
          dup.get("dup") is True and dup.get("id") == first and os.stat(asked).st_ino == written, dup)
    again = phone.send({"choice": "local:fast"})
    check("already waiting: unchanged, the same id",
          again.get("ok") is True and again.get("detail") == "unchanged" and again.get("id") == first, again)
    b.local(ODD)
    refused("what the laptop cannot tell: unavailable", phone.send({"choice": "local:auto"}), "unavailable")
    b.local(LLAMA)
    check("unacknowledged: the launcher is signalled again after 5 s", wait_for(lambda: signals() >= 2, 10), signals())
    b.protocol("status", "--pid", one.pid, "--id", first, "--choice", "local:fast", "--state", "queued")
    time.sleep(0.5)
    return signals, signals(), time.monotonic()


def phase_timeout():
    """The 5 s bound (here 1 s) runs out before the request is written."""
    c = World("c")
    c.local(BLACK_HOLE)
    one, _ = launcher(c)
    c.publish(one)
    phone = Phone(c, deadline="1")
    phone.state(lambda s: s["supported"])
    refused("past the deadline: timeout", phone.send({"choice": "claude:opus", "confirm": True}), "timeout")
    check("and nothing was written", not os.path.exists(c.file(one, "switch.json")))


def phase_direct_route():
    """POST /api/control and GET /api/state of the real `hmd ui`: the same dispatcher and block, the new codes' HTTP status."""
    d = World("d")
    port = free_port()
    out = os.path.join(d.base, "ui.out")
    with open(out, "w") as handle:
        spawn([UI_BIN, "--repo", d.repo, "--port", str(port), "--no-open"], stdout=handle, stderr=subprocess.STDOUT,
              env=dict(d.env, HEIMDALL_WATCH_ROOT=d.repo), cwd=d.repo)
    url = wait_for(lambda: re.search(r"^http://127\.0\.0\.1:%d/\?(?:t|token)=([A-Za-z0-9_-]+)$" % port, get(out), re.M), 30)
    if not url:
        check("hmd ui started", False, get(out))
        return
    base, token = "http://127.0.0.1:%d" % port, url.group(1)

    def post(params):
        body = json.dumps({"action": "session-switch", "params": params}).encode("utf-8")
        request = urllib.request.Request("%s/api/control?token=%s" % (base, token), body, {"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(request, timeout=30) as answer:
                return answer.status, json.loads(answer.read())
        except urllib.error.HTTPError as error:
            return error.code, json.loads(error.read())

    with urllib.request.urlopen("%s/api/state?token=%s" % (base, token), timeout=30) as answer:
        switch = json.loads(answer.read()).get("ai_switch")
    check("/api/state carries ai_switch", bool(switch) and switch["reason"] == "unsupervised", switch)
    status, body = post({"choice": "local:auto"})
    check("direct route: unsupervised is HTTP 409", (status, body.get("detail")) == (409, "unsupervised"), (status, body))
    one, _ = launcher(d)
    d.local(LLAMA)
    d.publish(one)
    status, body = post({"choice": "claude:gpt"})
    check("direct route: unknown-id is HTTP 409", (status, body.get("detail")) == (409, "unknown-id"), (status, body))
    status, body = post({"choice": "local:strong"})
    check("direct route: choice-unavailable is HTTP 409", (status, body.get("detail")) == (409, "choice-unavailable"),
          (status, body))


def phase_in_process():
    """What a relay frame cannot show: the registration, and how fresh the ui's copy of the block is."""
    e = World("e")
    e.local(LLAMA)
    one, _ = launcher(e)
    e.publish(one)
    saved = dict(os.environ)
    os.environ.update(HOME=e.home, HEIMDALL_HOME=e.hh)
    try:
        controls = load(os.path.join(LIB, "companion_ui_controls.py"), "controls_under_test")
        spec = controls._ACTIONS.get("session-switch") or {}
        check("registered risky-write, 3 a minute and 10 an hour",
              spec.get("cls") == "risky-write" and spec.get("rate") == ((3.0, 3 / 60.0), (10.0, 10 / 3600.0)), spec)
        side = controls._sibling("companion_session_switch")
        ui = load(os.path.join(ROOT, "sentinels", "hmd-ui.py"), "hmd_ui_under_test")
        check("hmd ui watches switch.rev", ".heimdall/ui/switch.rev" in ui.WATCH_SOURCES, ui.WATCH_SOURCES)
        held = side.state(e.repo)
        e.publish(one, ai="codex")  # publish does not touch switch.rev
        check("a partial pass keeps the answer it has while switch.rev has not moved", side.state(e.repo, cached=True) == held)
        put(os.path.join(e.repo, ".heimdall", "ui", "switch.rev"), "1\n")
        moved = side.state(e.repo, cached=True)
        check("a moved switch.rev is seen at once", moved.get("reason") == "backend-unsupported", moved)
        e.publish(one)
        good = side.state(e.repo)
        e.local(ODD)
        check("when the laptop cannot tell, the last good block stays (an absent key reads as an old laptop)",
              side.state(e.repo) == good)
    finally:
        os.environ.clear()
        os.environ.update(saved)


try:
    phase_refusals_and_cloud()
    signals, counted, taken_at = phase_local_and_resend()
    phase_timeout()
    phase_direct_route()
    phase_in_process()
    time.sleep(max(0.0, taken_at + 6.0 - time.monotonic()))
    check("once the launcher took it, it is not signalled again", signals() == counted, (counted, signals()))
except Exception as exc:
    import traceback
    traceback.print_exc()
    check("the driver ran to the end", False, "%s: %s" % (type(exc).__name__, exc))
print("\n%d passed, %d failed" % (len(PASSED), len(FAILED)))
sys.exit(1 if FAILED else 0)
PY
