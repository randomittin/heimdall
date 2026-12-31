#!/usr/bin/env bash
# bin/lib/hmd_session_switch.py: the protocol between the phone side and the launcher's supervisor (spec
# docs/superpowers/specs/2026-12-29-phone-model-ai-switch.md, section 11 T1). Real files and processes, a loopback fake
# llama-server, the real bin/heimdall-local and heimdall-model-resolve, a fake `claude`; a temp HOME only.
# Runs on Python 3.9 (the oldest the module supports) when one is there; PYTHON=... picks another.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/session-switch.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

PY="${PYTHON:-}"
if [ -z "$PY" ]; then
  for candidate in python3.9 /usr/bin/python3; do
    "$candidate" -c 'import sys; sys.exit(sys.version_info[:2] != (3, 9))' >/dev/null 2>&1 && { PY="$candidate"; break; }
  done
  PY="${PY:-python3}"
fi

mkdir -p "$TMP/home" "$TMP/bin"
cat > "$TMP/bin/claude" <<'FAKE'
#!/usr/bin/env bash
if [ "${1:-}" = auth ] && [ "${2:-}" = status ]; then [ -n "${FAKE_CLAUDE_LOGGED_OUT:-}" ] && exit 1; exit 0; fi
printf '%s\n' "$@" > "$FAKE_CLAUDE_ARGV"
[ -n "${FAKE_CLAUDE_FAILS:-}" ] && { echo "Invalid API key" >&2; exit 1; }
echo OK
FAKE
chmod +x "$TMP/bin/claude"

unset HMD_LOCAL_SESSION_URL CLAUDE_CONFIG_DIR HEIMDALL_REPO HEIMDALL_REPO_POLICY HMD_LAUNCHER_PID HMD_SWITCH_ORIGIN \
  HMD_SWITCH_CHOICE ANTHROPIC_MODEL HEIMDALL_NO_1M HEIMDALL_MODEL_OPUS HEIMDALL_MODEL_SONNET HEIMDALL_MODEL_HAIKU HEIMDALL_MODEL_FABLE HMD_UI_CONTROLS
export HOME="$TMP/home" HEIMDALL_HOME="$TMP/home/.heimdall" PATH="$TMP/bin:$PATH" FAKE_CLAUDE_ARGV="$TMP/claude.argv"

ROOT="$ROOT" TMP="$TMP" "$PY" - <<'PY'
import contextlib, json, os, socket, stat, subprocess, sys, threading, time, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from importlib.util import module_from_spec, spec_from_file_location

ROOT, TMP, HOME, HH = os.environ["ROOT"], os.environ["TMP"], os.environ["HOME"], os.environ["HEIMDALL_HOME"]
LIB = os.path.join(ROOT, "bin", "lib")
MODULE = os.path.join(LIB, "hmd_session_switch.py")
spec = spec_from_file_location("hmd_session_switch", MODULE)
S = module_from_spec(spec)
spec.loader.exec_module(S)

PASSED, FAILED, PROCS, STRAYS, SERVER_LOG = [], [], [], [], []
ARGV = os.environ["FAKE_CLAUDE_ARGV"]


def check(name, got, want=True):
    if got == want:
        PASSED.append(name)
    else:
        FAILED.append(name)
        print("FAIL %s\n     got:  %r\n     want: %r" % (name, got, want))


def refused(name, want, call):
    try:
        got = call()
    except S.Refused as exc:
        check(name, exc.code, want)
    else:
        check(name, "accepted: %r" % (got,), want)


def cli(*args, cwd=None, **env):
    done = subprocess.run([sys.executable, MODULE] + [str(a) for a in args], env=dict(os.environ, **env), stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, universal_newlines=True, timeout=120, cwd=cwd)
    lines = {}
    for line in done.stdout.splitlines():
        key, _, value = line.partition("=")
        lines.setdefault(key, []).append(value)
    return done.returncode, lines, done.stdout, done.stderr


def wait_for(test, seconds=5.0):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if test():
            return True
        time.sleep(0.02)
    return False


def spawn(argv):
    proc = subprocess.Popen(argv)
    PROCS.append(proc)
    return proc


def supervisor():
    """A process standing in for the supervisor: it traps USR1 (which would otherwise end it) and notes each one."""
    mark = os.path.join(TMP, "usr1-%d" % len(PROCS))
    proc = spawn(["bash", "-c", 'trap \'echo usr1 >> "$0"\' USR1; : > "$0.ready"; while :; do sleep 0.05; done', mark])
    wait_for(lambda: os.path.exists(mark + ".ready"))
    return proc, mark


def put(path, text, mode=0o600):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as handle:
        handle.write(text)
    os.chmod(path, mode)


def get(path):
    with open(path) as handle:
        return handle.read()


def mode(path):
    return stat.S_IMODE(os.stat(path).st_mode)


def restart_file(pid, name):
    return os.path.join(HH, "restart", str(pid), name)


def turn(total, model="claude-opus-5-6", **extra):
    entry = {"type": "assistant", "isSidechain": False,
             "message": {"model": model, "usage": {"input_tokens": total - 6, "cache_read_input_tokens": 3,
                                                   "cache_creation_input_tokens": 2, "output_tokens": 1}}}
    entry.update(extra)
    return json.dumps(entry)


def transcript(sid, *lines):
    path = os.path.join(HOME, ".claude", "projects", "-work-repo", sid + ".jsonl")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "a") as handle:
        handle.write("".join(line + "\n" for line in lines))


def session_file(pid, sid, status="idle"):
    put(os.path.join(HOME, ".claude", "sessions", "%d.json" % pid), json.dumps({"pid": pid, "sessionId": sid, "status": status}))


def new_repo(name, fable=False):
    path = os.path.realpath(os.path.join(TMP, name))
    os.makedirs(os.path.join(path, ".git"), exist_ok=True)
    if fable:
        put(os.path.join(path, ".planning", "repo-policy.json"), '{"allow_non_zdr_models": true}')
    return path


class World(object):
    """One supervised session: a launcher, its claude child, the child's session file and transcript, a published record."""

    def __init__(self, name, ai="claude", tokens=5000, repo=None, fable=False, publish=(), **env):
        self.repo = repo or new_repo(name, fable)
        self.proc, self.mark = supervisor()
        self.pid = self.proc.pid
        self.child = spawn(["sleep", "90"]).pid
        self.sid = str(uuid.uuid4())
        session_file(self.child, self.sid)
        if tokens is not None:
            transcript(self.sid, turn(tokens))
        code, _, _, err = cli("publish", "--pid", self.pid, "--repo", self.repo, "--ai", ai, "--child", self.child, *publish, **env)
        check("publish %s" % name, (code, err), (0, ""))

    def state(self):
        return S.build_state(self.repo)

    def reason(self, choice):
        return next(c for c in self.state()["choices"] if c["id"] == choice)["reason"]

    def usr1(self):
        return len(get(self.mark).split()) if os.path.exists(self.mark) else 0


MODELS = {"qwen": 131072, "muse": 32768}
LISTED_ARGS = {}  # model -> what the listing gives instead of an argument list
CALLS = []


class Llama(BaseHTTPRequestHandler):
    def log_message(self, form, *args):
        SERVER_LOG.append(form % args)

    def reply(self, obj):
        body = json.dumps(obj).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.reply({"data": [{"id": name, "status": {"value": "loaded", "args": LISTED_ARGS.get(name, ["llama-server", "--ctx-size", str(size)])}}
                             for name, size in MODELS.items()]})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
        CALLS.append((self.path, body))
        self.reply({"type": "message", "content": [{"type": "text", "text": "O"}]})


SERVER = ThreadingHTTPServer(("127.0.0.1", 0), Llama)
threading.Thread(target=SERVER.serve_forever, daemon=True).start()


def closed_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def set_local(port=None, roles=None, **extra):
    data = {"base_url": "http://127.0.0.1:%d" % (port or SERVER.server_address[1]),
            "roles": roles or {"fast": "qwen", "strong": "muse", "judge": "decide"}}
    data.update(extra)
    put(os.path.join(HH, "local.json"), json.dumps(data))
    S._PROBES.clear()


def scenarios():
    set_local()

    # -- the closed table: every id maps to fixed argv -----------------------------------------------------------------
    ids = ["claude:default", "claude:opus", "claude:sonnet", "claude:haiku", "claude:fable", "local:auto", "local:fast", "local:strong"]
    check("the choice ids", list(S.CHOICE_IDS), ids)
    model = {"claude:opus": "opus", "claude:sonnet": "sonnet[1m]", "claude:haiku": "haiku", "claude:fable": "fable"}
    strategy = {"local:auto": "waterfall", "local:fast": "fast", "local:strong": "strong"}
    w = World("argv", fable=True)
    for choice in ids:
        code, out, _, _ = cli("plan", "--choice", choice, "--pid", w.pid, "--session", w.sid)
        check("plan argv %s" % choice, (code, out.get("arg")), (0, ["--resume", w.sid, "--model", model.get(choice, "default")]))
        check("plan strategy and mode %s" % choice, (out.get("strategy"), out.get("mode")), ([strategy.get(choice, "")], ["restart"]))
        want = {"HMD_SWITCH_CHOICE": choice, "HMD_SWITCH_ORIGIN": "claude"}
        if choice in strategy:
            want["HMD_LOCAL_STRATEGY_FILE"] = restart_file(w.pid, "local-strategy")
        check("plan env %s" % choice, dict(e.split("=", 1) for e in out.get("env", [])), want)
    out = cli("plan", "--choice", "claude:opus", "--pid", w.pid, "--session", str(uuid.uuid4()))[1]
    check("no transcript yet: no --resume", out.get("arg"), ["--model", "opus"])

    plain = World("plain")
    for bad in ("claude:gpt", "local:auto ", "../../x", "claude:opus --dangerously-skip-permissions", ""):
        code, out, _, _ = cli("plan", "--choice", bad, "--pid", plain.pid, "--session", plain.sid)
        check("plan refuses %r" % bad, (code, out.get("reason"), out.get("arg")), (1, ["unknown-id"], None))
        check("a request for %r is refused" % bad, S.check_request(plain.state(), bad, True), "unknown-id")
    state = plain.state()
    check("fable is listed only with the policy", [c["id"] for c in state["choices"]], [i for i in ids if i != "claude:fable"])
    code, out, _, _ = cli("plan", "--choice", "claude:fable", "--pid", plain.pid, "--session", plain.sid)
    check("an unlisted fable is refused", (code, out.get("reason")), (1, ["unknown-id"]))

    # -- claude:default is the model the person has configured: what claude 2.1.358 starts on without --model, as measured --
    conf = World("configured", ai="local", publish=("--origin", "claude"))
    user = os.path.join(HOME, ".claude", "settings.json")
    project, own = [os.path.join(conf.repo, ".claude", name) for name in ("settings.json", "settings.local.json")]
    haiku, arn = {"model": "claude-haiku-4-5"}, "arn:aws:bedrock:us-east-2:123456789012:application-inference-profile/abc"

    @contextlib.contextmanager
    def settings(files):
        for path, data in files.items():
            put(path, data if isinstance(data, str) else json.dumps(data))
        try:
            yield
        finally:
            for path in files:
                os.remove(path)

    for what, files, env, want in (
            ("nothing configured", {}, {}, "default"),
            ("the user's settings", {user: haiku}, {}, "claude-haiku-4-5"),
            ("the project's go before the user's", {user: haiku, project: {"model": "sonnet[1m]"}}, {}, "sonnet[1m]"),
            ("the project's local ones before both", {user: haiku, project: {"model": "sonnet"}, own: {"model": "opus"}}, {}, "opus"),
            ("ANTHROPIC_MODEL before any model setting", {user: haiku, own: {"model": "opus"}}, {"ANTHROPIC_MODEL": "sonnet"}, "sonnet"),
            ("...and one in the settings before the environment's", {user: {"model": "opus", "env": {"ANTHROPIC_MODEL": "haiku"}}},
             {"ANTHROPIC_MODEL": "sonnet"}, "haiku"),
            ("...the project's local one first", {user: {"env": {"ANTHROPIC_MODEL": "haiku"}}, own: {"env": {"ANTHROPIC_MODEL": "opus"}}}, {}, "opus"),
            ("...an empty one is none", {user: haiku}, {"ANTHROPIC_MODEL": ""}, "claude-haiku-4-5"),
            ("an empty model hides the ones below it", {user: haiku, project: {"model": ""}}, {}, "default"),
            ("null does not", {user: haiku, project: {"model": None}}, {}, "claude-haiku-4-5"),
            ("a provider's own name", {user: {"model": arn}}, {}, arn),
            ("settings that cannot be read", {user: haiku, project: "{", own: "[]"}, {}, "claude-haiku-4-5"),
            ("what would be an option is no model, and no other is taken for it", {user: {"model": "--continue"}}, {}, "unknown-id")):
        with settings(files):
            out = cli("plan", "--choice", "claude:default", "--pid", conf.pid, "--session", conf.sid, cwd=conf.repo, **env)[1]
        check("claude:default: %s" % what, out.get("arg", out.get("reason"))[-1:], [want])
    S.submit(conf.repo, "claude:default", confirm=True, request_id="w-0000000d")
    with settings({user: haiku}):
        code = cli("preflight", "--pid", conf.pid, "--choice", "claude:default", "--id", "w-0000000d", cwd=conf.repo)[0]
    check("the probe asks for that model too", (code, get(ARGV).split("\n")[3:5]), (0, ["--model", "claude-haiku-4-5"]))

    # -- the way back: the model that was running. A resume without --model goes on with the one the last turn asked for (2.1.358) --
    def way_back(world):
        out = cli("plan", "--choice", world.state()["current"]["choice"], "--pid", world.pid, "--session", world.sid, "--back", "1")[1]
        return out.get("arg", []), out.get("restores")

    def publish(world, child, *more):
        session_file(child, world.sid)
        return cli("publish", "--pid", world.pid, "--repo", world.repo, "--child", child, "--session", world.sid, *more)[0]

    ran = World("ran", tokens=None)
    check("the way back to a claude without a conversation is the same start again", way_back(ran), ([], [""]))
    transcript(ran.sid, turn(4000, model="claude-haiku-4-5"))
    check("one that was given no model is given none: the conversation has it", way_back(ran), (["--resume", ran.sid], ["claude-haiku-4-5"]))
    second = spawn(["sleep", "90"]).pid
    publish(ran, second, "--ai", "claude", "--choice", "claude:sonnet", "--model", "sonnet[1m]")
    check("one that was given a model and has not answered yet is given it again", way_back(ran), (["--resume", ran.sid, "--model", "sonnet[1m]"], [""]))
    check("(it has not answered)", cli("answered", "--pid", ran.pid, "--session", ran.sid)[0], 1)
    transcript(ran.sid, turn(4100, model="claude-sonnet-5-6", requestedModel="claude-sonnet-5-6"))
    check("(now it has)", cli("answered", "--pid", ran.pid, "--session", ran.sid)[0], 0)
    check("one that has answered is not: the person may have picked another since", way_back(ran), (["--resume", ran.sid], ["claude-sonnet-5-6"]))
    publish(ran, spawn(["sleep", "90"]).pid, "--ai", "local", "--choice", "local:auto", "--model", "default")
    transcript(ran.sid, turn(4200, model="qwen", requestedModel="claude-opus-5-6"))
    check("in a local session it is what claude asked for, not the local model that answered", way_back(ran), (["--resume", ran.sid], ["claude-opus-5-6"]))
    transcript(ran.sid, turn(4300, model="qwen"))
    check("...which is never named", way_back(ran), (["--resume", ran.sid], [""]))

    odd = World("odd", ai="cursor", publish=("--model=GPT 5 (high)", "--session=cursor:the last one"))
    check("names that only another CLI knows do not cost its record", odd.state()["reason"], "backend-unsupported")
    cli("publish", "--pid", odd.pid, "--repo", odd.repo, "--ai", "claude", "--child", odd.child, "--model=--agent", "--session=the last one")
    record = S.read_record(odd.pid) or {}
    check("nor do such ones a claude's: they are not kept", [record.get(name, "no record") for name in ("model", "session", "mark")], [None] * 3)
    check("...and another AI is another child, not another choice of the same", odd.state()["current"], {"ai": "claude", "choice": "claude:default", "model": "claude-opus-5-6"})

    # -- the model the phone shows: that of the last answer, and none while what runs now has not answered ----------------------
    seen = World("seen")

    def shown():
        state = seen.state()
        return state["current"]["choice"], state["current"]["model"], state["session_tokens"]

    check("a claude that was given no model goes on with the conversation's", shown(), ("claude:default", "claude-opus-5-6", 5000))
    child = spawn(["sleep", "90"]).pid
    publish(seen, child, "--ai", "local", "--choice", "local:auto", "--model", "default")
    check("after a switch there is none: the last answer is the previous model's", shown(), ("local:auto", None, 5000))
    transcript(seen.sid, json.dumps({"type": "user", "message": {"content": "go on"}}), turn(9000, model="claude-haiku-4-5", isSidechain=True))
    publish(seen, child, "--ai", "local", "--choice", "local:auto", "--model", "default")
    check("...also when the record is written again after a prompt", shown(), ("local:auto", None, 5000))
    transcript(seen.sid, turn(5100, model="qwen", requestedModel="claude-opus-5-6"))
    check("until the new claude has answered", shown(), ("local:auto", "qwen", 5100))
    publish(seen, child, "--ai", "local", "--choice", "local:strong")
    check("the same when another local model takes over in the running claude", shown(), ("local:strong", None, 5100))
    check("(which has a model of its own to come back on)", way_back(seen), (["--resume", seen.sid], ["claude-opus-5-6"]))
    transcript(seen.sid, turn(5200, model="muse", requestedModel="claude-opus-5-6"))
    check("...until that one has", shown(), ("local:strong", "muse", 5200))
    publish(seen, spawn(["sleep", "90"]).pid, "--ai", "claude", "--choice", "claude:haiku", "--model", "haiku")
    check("and back on the cloud", shown(), ("claude:haiku", None, 5200))
    session_file(S.discover(seen.repo)[0]["child"], str(uuid.uuid4()))
    check("/clear: a conversation without an answer has none either", shown(), ("claude:haiku", None, 0))

    # -- the state block of section 5.3 --------------------------------------------------------------------------------
    check("state keys", sorted(state), ["choices", "current", "last", "origin", "pending", "reason", "session_tokens",
                                        "supported", "v"])
    check("state head", (state["v"], state["supported"], state["reason"], state["origin"], state["session_tokens"],
                         state["pending"], state["last"]), (1, True, None, "claude", 5000, None, None))
    check("current", state["current"], {"ai": "claude", "choice": "claude:default", "model": "claude-opus-5-6"})
    check("choice keys", sorted(state["choices"][0]), ["ai", "available", "confirm", "id", "label", "reason"])
    check("confirm: every cloud change, nothing else", [c["id"] for c in state["choices"] if c["confirm"]],
          ["claude:opus", "claude:sonnet", "claude:haiku"])
    check("all available but the small model", [c["id"] for c in state["choices"] if not c["available"]], ["local:strong"])
    check("state verb", json.loads(cli("state", "--repo", plain.repo)[2])["current"]["choice"], "claude:default")

    # -- the size rule: context - 31072 >= max(tokens, room); room: 16000 with the lean prompt of local sessions, else 40000 --
    big = World("size", tokens=100000)
    check("100000 tokens fit the fast model", (big.reason("local:fast"), big.reason("local:auto")), (None, None))
    check("a 32768 model is too small", big.reason("local:strong"), "context-too-small")
    transcript(big.sid, turn(100001))
    check("100001 tokens counted", big.state()["session_tokens"], 100001)
    check("100001 tokens do not fit", (big.reason("local:fast"), big.reason("local:auto")), ("session-too-large", "session-too-large"))
    check("32768 stays context-too-small", big.reason("local:strong"), "context-too-small")
    check("too large is choice-unavailable", S.check_request(big.state(), "local:fast"), "choice-unavailable")
    transcript(big.sid, turn(168929))
    check("haiku holds 200000", (big.reason("claude:haiku"), big.reason("claude:opus")), ("session-too-large", None))

    # -- transcript: the last main-conversation assistant turn ---------------------------------------------------------
    tx = World("transcript", tokens=1234)
    transcript(tx.sid, turn(999999, isSidechain=True), turn(888888, model="<synthetic>"), turn(777777, isApiErrorMessage=True),
               json.dumps({"type": "user", "message": {"content": "x" * (2 * 1024 * 1024)}}), '{"type":"assistant", cut off')
    check("sidechain, synthetic, error and cut lines skipped", tx.state()["session_tokens"], 1234)
    check("its model", tx.state()["current"]["model"], "claude-opus-5-6")
    transcript(tx.sid, turn(4321, model="bad model!"))
    check("an odd model name reads null", (tx.state()["session_tokens"], tx.state()["current"]["model"]), (4321, None))
    fresh = World("fresh", tokens=None)
    check("no transcript yet is zero tokens", fresh.state()["session_tokens"], 0)
    os.remove(os.path.join(HOME, ".claude", "sessions", "%d.json" % fresh.child))
    check("unknown session size", (fresh.state()["session_tokens"], fresh.reason("local:fast")), (None, "session-size-unknown"))
    check("unknown size: no small cloud window, 1M ones stay", (fresh.reason("claude:haiku"), fresh.reason("claude:opus")),
          ("session-size-unknown", None))

    # -- records: liveness, trust, count, backend ----------------------------------------------------------------------
    dead = World("dead")
    dead.proc.kill()
    dead.proc.wait()
    state = dead.state()
    check("a dead pid's record is ignored", (state["supported"], state["reason"], state["choices"]), (False, "unsupervised", []))
    check("record verb on a dead pid", cli("record", "--pid", dead.pid)[0], 3)
    reused = World("reused")
    path = restart_file(reused.pid, "launcher.json")
    record = json.loads(get(path))
    check("record mode", (mode(path), mode(os.path.dirname(path))), (0o600, 0o700))
    put(path, json.dumps(dict(record, started="Thu Jan 1 00:00:00 1970")))
    check("a reused pid is ignored", reused.state()["reason"], "unsupervised")
    check("a reused pid is not signalled", (S.signal_supervisor(dict(record, started="x")), reused.usr1()), (False, 0))

    one = World("two")
    two = World("two-b", repo=one.repo)
    check("two records", (one.state()["reason"], one.state()["choices"]), ("multiple-sessions", []))
    refused("a request with two records", "multiple-sessions", lambda: S.submit(one.repo, "local:fast"))
    two.proc.kill()
    two.proc.wait()
    check("one left", one.state()["supported"], True)

    link = World("link")
    path = restart_file(link.pid, "launcher.json")
    planted = os.path.join(TMP, "planted.json")
    os.rename(path, planted)
    os.symlink(planted, path)
    check("a symlinked record is refused", (link.state()["reason"], cli("record", "--pid", link.pid)[0]), ("unsupervised", 3))
    os.remove(path)
    os.rename(planted, path)
    check("the same file unlinked is read", link.state()["supported"], True)
    os.chmod(path, 0o644)
    check("a group-readable record is refused", link.state()["reason"], "unsupervised")

    other = World("cursor", ai="cursor")
    state = other.state()
    check("another CLI", (state["supported"], state["reason"], state["choices"]), (False, "backend-unsupported", []))
    check("no record at all", S.build_state(new_repo("nobody"))["reason"], "unsupervised")

    # -- local server down ---------------------------------------------------------------------------------------------
    down = World("down")
    locals_ = ("local:auto", "local:fast", "local:strong")
    set_local(closed_port())
    check("down with no serve", [down.reason(c) for c in locals_], ["local-down"] * 3)
    set_local(closed_port(), serve=["false"])
    check("down with serve stays available", [down.reason(c) for c in locals_], [None] * 3)
    for odd in (5, {"--ctx-size": 1, "x": 2}, ["--ctx-size", "\u00b2"]):
        LISTED_ARGS["qwen"] = odd
        set_local()
        try:
            seen = down.reason("local:auto")
        except Exception as exc:
            seen = repr(exc)
        check("a server that lists %s as arguments is no server" % ascii(odd), seen, "local-down")
    LISTED_ARGS.clear()
    set_local()

    # -- cloud gates ---------------------------------------------------------------------------------------------------
    routed = World("routed", publish=("--routed", "1"))
    check("fallback routing", routed.reason("claude:opus"), "fallback-switch-on")
    signed_out = World("signed-out", ai="local", FAKE_CLAUDE_LOGGED_OUT="1")
    check("not signed in", signed_out.reason("claude:opus"), "not-signed-in")

    loc = World("via-local", ai="local", tokens=3000)
    check("a local origin", (loc.state()["origin"], loc.state()["current"]["choice"]), ("local", "local:auto"))
    check("cloud needs the laptop consent", loc.reason("claude:opus"), "laptop-consent-needed")
    refused("no consent", "not-allowed", lambda: S.submit(loc.repo, "claude:opus", confirm=True))
    switches = S._sibling("companion_remote_switches")
    switches.SWITCHES.setdefault("cloud", "remote-cloud.json")  # the switch task T4 adds
    switches.set_switch("cloud", True)
    refused("consent without confirm", "confirm-required", lambda: S.submit(loc.repo, "claude:opus"))
    answer = S.submit(loc.repo, "claude:opus", confirm=True)
    check("consent and confirm", (answer["choice"], answer["effective"], answer["detail"]), ("claude:opus", "at-idle", None))
    check("consented preflight passes", S.preflight(loc.pid, "claude:opus", request_id=answer["id"]), None)
    switches.set_switch("cloud", False)
    os.remove(ARGV)
    check("consent revoked before the swap", S.preflight(loc.pid, "claude:opus", request_id=answer["id"]), "cloud-probe-failed")
    check("and no cloud call was made", os.path.exists(ARGV), False)

    # -- requests and status -------------------------------------------------------------------------------------------
    req = World("req")
    asked = restart_file(req.pid, "switch.json")
    check("the current choice, nothing waiting", S.submit(req.repo, "claude:default")["detail"], "unchanged")
    check("nothing written", os.path.exists(asked), False)
    refused("a cloud change needs confirm", "confirm-required", lambda: S.submit(req.repo, "claude:opus"))
    refused("a foreign request id", "bad-params", lambda: S.submit(req.repo, "local:fast", request_id="../x"))
    first = S.submit(req.repo, "local:auto", request_id="w-00000001")
    check("ack", first, {"id": "w-00000001", "choice": "local:auto", "effective": "at-idle", "detail": None})
    check("request mode", mode(asked), 0o600)
    check("USR1 delivered", wait_for(lambda: req.usr1() == 1))
    check("queued before the ack", req.state()["pending"]["status"], "queued")
    check("unacknowledged", S.acknowledged(req.pid, "w-00000001"), False)
    code, out, _, _ = cli("request", "--pid", req.pid)
    check("request verb", (code, out.get("id"), out.get("choice"), out.get("confirm"), out.get("cancel"), out.get("expired")),
          (0, ["w-00000001"], ["local:auto"], ["0"], ["0"], ["0"]))
    code = cli("status", "--pid", req.pid, "--id", "w-00000001", "--choice", "local:auto", "--state", "queued",
               "--blocked", "not-idle")[0]
    pending = req.state()["pending"]
    check("blocked is shown", (code, pending["status"], pending["blocked"]), (0, "queued", "not-idle"))
    check("acknowledged", S.acknowledged(req.pid, "w-00000001"), True)
    check("rev touched", os.path.exists(os.path.join(req.repo, S.REV_REL)), True)
    cli("status", "--pid", req.pid, "--id", "w-00000001", "--choice", "local:auto", "--state", "preparing")
    check("preparing", req.state()["pending"]["status"], "preparing")
    S.submit(req.repo, "local:fast", request_id="w-00000002")
    check("a different choice replaces it", req.state()["pending"]["choice"], "local:fast")
    cli("conclude", "--pid", req.pid, "--id", "w-00000001", "--choice", "local:auto", "--outcome", "failed", "--reason", "local-down")
    check("concluding the old one keeps the new request", json.loads(get(asked))["id"], "w-00000002")
    last = req.state()["last"]
    check("last", (last["id"], last["outcome"], last["reason"]), ("w-00000001", "failed", "local-start-failed"))
    cli("status", "--pid", req.pid, "--id", "w-00000002", "--choice", "local:fast", "--state", "switching")
    refused("while switching", "switch-in-progress", lambda: S.submit(req.repo, "local:auto"))
    refused("no cancel while switching", "switch-in-progress", lambda: S.submit(req.repo, "claude:default"))
    cli("conclude", "--pid", req.pid, "--id", "w-00000002", "--choice", "local:fast", "--outcome", "done")
    state = req.state()
    check("done", (state["last"]["outcome"], state["pending"], os.path.exists(asked)), ("done", None, False))
    check("no request left", cli("request", "--pid", req.pid)[0], 3)

    S.submit(req.repo, "local:fast", request_id="w-00000003")
    cli("status", "--pid", req.pid, "--id", "w-00000003", "--choice", "local:fast", "--state", "queued")
    check("the current choice cancels", S.submit(req.repo, "claude:default", request_id="w-00000004")["detail"], "cancelled")
    check("a cancel is marked", cli("request", "--pid", req.pid)[1].get("cancel"), ["1"])
    cli("cancel", "--pid", req.pid, "--id", "w-00000004")
    state = req.state()
    check("cancelled", (state["last"]["id"], state["last"]["outcome"], state["pending"], os.path.exists(asked)),
          ("w-00000003", "cancelled", None, False))

    S.submit(req.repo, "local:fast", request_id="w-00000005")
    S.submit(req.repo, "claude:default", request_id="w-00000006")
    cli("publish", "--pid", req.pid, "--repo", req.repo, "--ai", "local", "--child", req.child, "--choice", "local:fast")
    cli("conclude", "--pid", req.pid, "--id", "w-00000005", "--choice", "local:fast", "--outcome", "done")
    check("a late cancel is still a cancel, never a way back to cloud", cli("request", "--pid", req.pid)[1].get("cancel"), ["1"])
    cli("cancel", "--pid", req.pid, "--id", "w-00000006")
    state = req.state()
    check("too late: the switch stands", (state["last"]["id"], state["last"]["outcome"], os.path.exists(asked)),
          ("w-00000005", "done", False))
    cli("cancel", "--pid", req.pid, "--id", "w-000000ff")
    check("cancelling nothing changes nothing", req.state()["last"], state["last"])

    held = World("held-fable", publish=("--choice", "claude:fable"))
    check("a running fable stays listed without the policy",
          [(c["available"], c["confirm"]) for c in held.state()["choices"] if c["id"] == "claude:fable"], [(True, False)])

    late = World("expired")
    S.submit(late.repo, "local:fast", now=int(time.time()) - 1000)
    check("expired after 900s", (cli("request", "--pid", late.pid)[1].get("expired"), late.state()["pending"]), (["1"], None))

    live = World("live", ai="local")
    check("local to local is live", S.submit(live.repo, "local:fast")["effective"], "next-request")
    check("its plan says so", cli("plan", "--choice", "local:fast", "--pid", live.pid, "--session", live.sid)[1].get("mode"), ["live"])
    code, out, _, _ = cli("check", "--pid", big.pid, "--choice", "local:fast", "--session", big.sid)
    check("size re-check before the swap", (code, out.get("reason")), (1, ["session-too-large"]))
    check("re-check passes", cli("check", "--pid", plain.pid, "--choice", "local:fast", "--session", plain.sid)[0], 0)

    # -- the claude below a gateway ------------------------------------------------------------------------------------
    mark = os.path.join(TMP, "grandchild")
    gateway = spawn(["bash", "-c", 'sleep 90 & echo $! > "$0.tmp"; mv "$0.tmp" "$0"; wait', mark])
    wait_for(lambda: os.path.exists(mark))
    grandchild = int(get(mark))
    STRAYS.append(grandchild)
    session_file(grandchild, "grand-1", "busy")
    code, out, _, _ = cli("session", "--child", gateway.pid)
    check("the claude below the gateway", (code, out.get("pid"), out.get("session"), out.get("status")),
          (0, [str(grandchild)], ["grand-1"], ["busy"]))
    check("no session anywhere", cli("session", "--child", one.pid)[0], 3)

    # -- preflight: the real heimdall-local against the fake server, the fake claude -----------------------------------
    pre = World("pre-local")

    def preflight(world, choice, *more, **env):
        code, _, out, err = cli("preflight", "--pid", world.pid, "--choice", choice, "--session", world.sid, *more, **env)
        return code, out, err

    check("local preflight, nothing on the terminal", preflight(pre, "local:fast"), (0, "ok=1\n", ""))
    LISTED_ARGS["qwen"] = 5
    check("a malformed listing", preflight(pre, "local:fast", "--local-bin", "/usr/bin/true"), (1, "reason=local-start-failed\n", ""))
    LISTED_ARGS.clear()
    check("one-token probe of the fast model", [(p, b.get("model"), b.get("max_tokens")) for p, b in CALLS[-1:]],
          [("/v1/messages", "qwen", 1)])
    check("strong cannot hold it", preflight(pre, "local:strong"), (1, "reason=session-too-large\n", ""))
    set_local(roles={"fast": "ghost", "strong": "muse", "judge": "decide"})
    check("model not served", preflight(pre, "local:fast"), (1, "reason=local-model-missing\n", ""))
    set_local(closed_port(), serve=["false"])
    check("server that exits on start", preflight(pre, "local:fast"), (1, "reason=local-start-failed\n", ""))
    set_local()

    cloud = World("pre-cloud")
    if os.path.exists(ARGV):
        os.remove(ARGV)
    check("no request, no probe", preflight(cloud, "claude:opus"), (1, "reason=cloud-probe-failed\n", ""))
    check("and no cloud call", os.path.exists(ARGV), False)
    S.submit(cloud.repo, "claude:opus", confirm=True, request_id="w-0000000a")
    check("cloud preflight", preflight(cloud, "claude:opus", "--id", "w-0000000a"), (0, "ok=1\n", ""))
    check("the probe argv", get(ARGV).split("\n")[:-1],
          ["--safe-mode", "-p", "Reply OK", "--model", "opus", "--tools", "", "--no-session-persistence"])
    check("a probe that fails", preflight(cloud, "claude:opus", "--id", "w-0000000a", FAKE_CLAUDE_FAILS="1"),
          (1, "reason=cloud-probe-failed\n", ""))
    check("an environment routed to a gateway", preflight(cloud, "claude:opus", "--id", "w-0000000a",
                                                          HMD_LOCAL_SESSION_URL="http://127.0.0.1:1"),
          (1, "reason=cloud-probe-failed\n", ""))
    asked = restart_file(cloud.pid, "switch.json")
    put(asked, json.dumps(dict(json.loads(get(asked)), confirm=False)))
    check("an unconfirmed request", preflight(cloud, "claude:opus", "--id", "w-0000000a"), (1, "reason=cloud-probe-failed\n", ""))

    # -- strategy file, notice, what survives a restart ----------------------------------------------------------------
    path = restart_file(pre.pid, "local-strategy")
    check("strategy file", (cli("strategy", "--pid", pre.pid, "--value", "strong")[0], get(path), mode(path)), (0, "strong\n", 0o600))
    check("an unknown strategy", cli("strategy", "--pid", pre.pid, "--value", "turbo")[0], 2)
    line = "[heimdall] phone switched this session: claude:default -> local:auto - same conversation\n"
    code, _, out, _ = cli("notice", "--pid", pre.pid, "--from", "claude:default", "--to", "local:auto", "--outcome", "done")
    check("notice", (code, out), (0, line))
    check("consumed once", cli("consume-notice", "--pid", pre.pid)[2], line)
    check("then nothing", cli("consume-notice", "--pid", pre.pid)[0], 3)

    keep = World("inherit")

    def republish(**env):
        cli("unpublish", "--pid", keep.pid)
        out = cli("publish", "--pid", keep.pid, "--repo", keep.repo, "--ai", "claude", "--child", keep.child, **env)[1]
        return out.get("origin"), out.get("choice")

    carried = {"HMD_SWITCH_ORIGIN": "local", "HMD_SWITCH_CHOICE": "claude:sonnet"}
    check("origin and choice survive an update restart", republish(HMD_LAUNCHER_PID=str(keep.pid), **carried),
          (["local"], ["claude:sonnet"]))
    check("another launcher's env is ignored", republish(HMD_LAUNCHER_PID="1", **carried), (["claude"], ["claude:default"]))
    check("a garbled origin reads local", republish(HMD_LAUNCHER_PID=str(keep.pid), HMD_SWITCH_ORIGIN="??")[0], ["local"])
    held_record = S.read_record(keep.pid)
    cli("unpublish", "--pid", keep.pid)
    check("unpublished", keep.state()["reason"], "unsupervised")
    # an exec keeps pid and start time, and the new shell has no trap yet: USR1 would end it
    check("an unpublished launcher is never signalled", (S.signal_supervisor(held_record), keep.usr1()), (False, 0))

    sys.path.insert(0, LIB)
    import hmd_local_session
    check("the answer reserve is the local session's", S.ANSWER_RESERVE, hmd_local_session.ANSWER_RESERVE)


try:
    scenarios()
finally:
    for proc in PROCS:
        proc.kill()
        proc.wait()
    for pid in STRAYS:
        with contextlib.suppress(OSError):
            os.kill(pid, 9)
    SERVER.shutdown()

print("session-switch-protocol: %d passed, %d failed (python %d.%d)" % (len(PASSED), len(FAILED), *sys.version_info[:2]))
if FAILED and SERVER_LOG:
    print("fake llama-server saw: %s" % SERVER_LOG[-5:])
sys.exit(1 if FAILED else 0)
PY
