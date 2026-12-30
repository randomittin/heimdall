#!/usr/bin/env python3
"""hmd_session_switch.py -- the protocol between the phone side and the launcher's supervisor for switching the model or AI of
a running hmd session (docs/superpowers/specs/2026-12-29-phone-model-ai-switch.md, sections 1 and 3-6). Python 3.9+, stdlib.

FAIL CLOSED. Every doubt -- an untrusted or unreadable file, a reused pid, an unknown backend or origin, a missing consent --
reads as "not switchable" or "unavailable", never as permission to start a cloud child.

CHOICES: a closed table. A phone's choice id is only ever looked up in it; it never reaches argv, env or a path (I6).
    id              claude --model                        local strategy
    claude:default  the person's configured model, else default (configured_model)
    claude:opus     heimdall-model-resolve opus           -
    claude:sonnet   heimdall-model-resolve sonnet         -
    claude:haiku    heimdall-model-resolve haiku          -
    claude:fable    heimdall-model-resolve fable          -     (listed only where that exits 0 for the repo)
    local:auto      default                               local.json's strategy when ensemble/route/waterfall, else the default
    local:fast      default                               fast
    local:strong    default                               strong
Claude windows: opus, sonnet, fable 1000000; haiku and default 200000. An unknown session size blocks every model under 1000000.

FILES in $HEIMDALL_HOME/restart/<launcher pid>/ (0700; files 0600, replaced by atomic rename, read only when ours, not a link
and closed to group and others -- hmd_private_state). <id> is "w-" + 8 hex; times are epoch seconds.
    launcher.json       the live launcher, written by the supervisor (`publish`):
        {"v":1,"pid","started": ps lstart (UTC),"repo": git toplevel realpath,"child": pid|null,"ai": claude|local|third-party|
         agy|cursor|codex|grok,"choice": choice id (null for the last four),"origin": claude|local|third-party,
         "cloud_ready": bool,"routed": bool (fallback routing would send a claude child to a third party),
         "model": the --model the child was given|null,"session": the conversation it was given|null,
         "mark": bytes of that conversation's transcript then|null without a --model: the child is on the model the last turn asked
         for, which is what a resume without --model goes on with. All three anew when a running child gets another choice}
    switch.json         the one request, written by the phone side (submit); a newer one replaces it:
        {"v":1,"id","choice","from": current choice,"cancel": bool,"confirm": bool,"requested_at","expires_at": +900,
         "launcher_started"}
    switch-status.json  written by the supervisor (`status`, `conclude`, `cancel`):
        {"v":1,"launcher_started",
         "pending": null|{"id","choice","status": queued|preparing|switching,"blocked": token|null,"requested_at","expires_at"},
         "last": null|{"id","choice","outcome": done|rolled-back|failed|expired|cancelled,"reason": LAST_REASONS|null,"at"}}
    local-strategy      one line, ensemble|route|fast|strong|waterfall (`strategy`); the gateway reads the file HMD_LOCAL_STRATEGY_FILE
                        names on each request
    notice.json         one shot, for the session's hook: {"v":1,"from","to","outcome": done|rolled-back|failed,"reason","at"}
    switch.lock         flock around every read-modify-write of switch.json and switch-status.json
    preamble            hmd_supervise.sh's copy of the launcher's preamble, which every claude it starts is given
Also: <repo>/.heimdall/ui/switch.rev (REV_REL) is rewritten on every change; $HEIMDALL_HOME/logs/session-switch.log.

PHONE SIDE (import)
    build_state(repo) -> the `ai_switch` block of 5.3. Not switchable: "supported" false, "reason" unsupervised |
        multiple-sessions | backend-unsupported, "choices" []. The current choice is always available, with "confirm" false.
        current.model signed the last answer; null when that came before the current choice (see "mark").
    submit(repo, choice, confirm=False, request_id=None) -> {"id","choice","effective": at-idle|next-request,
        "detail": None|"unchanged"|"cancelled"}; writes switch.json, sends SIGUSR1. Raises Refused(.code), in this order:
        bad-params (request id), unsupervised|multiple-sessions|backend-unsupported, unknown-id, choice-unavailable,
        not-allowed, confirm-required, switch-in-progress, write-failed. The caller owns controls-off, rate limits and audit.
    check_request(build_state(...), choice, confirm) -> the same refusal code or None, without doing anything.
    acknowledged(pid, request_id) -> False while the supervisor has not taken it; then signal_supervisor(record) again (5 s),
        which signals only a launcher that is still published.
    discover(repo) -> (record|None, reason|None);  read_record(pid) -> record|None (None for a dead or reused pid)
    cloud_consent() -> `hmd app remote-cloud on`: the "cloud" switch of companion_remote_switches, off until it defines one.
    Constants: CAP "switch-v1", ACTION "session-switch", REV_REL, CHOICE_IDS.

SUPERVISOR (CLI: python3 hmd_session_switch.py VERB ...). Output is `key=value` lines, a repeated key is a list, booleans are
1/0. Exit 0 ok; 1 refused or failed (stdout `reason=` where noted, else stderr); 2 usage; 3 nothing there (also record,
request, status, conclude, cancel and check when P has no live record).
`routed` is only as fresh as the record: fallback routing is not looked up here, so publish again with the current --routed
before `preflight` and `check`.
    publish  --pid P --repo DIR --ai AI [--child C] [--choice ID] [--origin O] [--cloud-ready auto|0|1] [--routed 0|1]
             [--claude BIN] [--model M] [--session S]   writes launcher.json and prints it. Unset origin/choice: already
             published, else HMD_SWITCH_ORIGIN / HMD_SWITCH_CHOICE when HMD_LAUNCHER_PID is P (I3; a garbled origin reads
             local), else what AI implies. --model/--session: what the child was started with, taken once for each child
    unpublish --pid P        remove launcher.json (before any exec or exit)
    record   --pid P         print launcher.json; 3 when none, untrusted, or P is not that process any more
    request  --pid P         id choice confirm requested_at expires_at expired cancel; 3 when none or already concluded
    status   --pid P --id ID --choice C --state queued|preparing|switching [--blocked TOKEN]
    conclude --pid P --id ID --choice C --outcome done|rolled-back|failed|expired|cancelled [--reason R]   (R: a last reason,
             or a choice reason, reported as the matching one)
    cancel   --pid P --id ID    for `cancel=1`: the waiting request ends cancelled; 1 too late (switching or switched)
    plan     --choice C [--pid P] [--session S]   ai choice mode=restart|live strategy ready_timeout, then `arg=` (append to
             the claude command: --resume S unless there is no transcript yet, --model M) and `env=NAME=VALUE`
             (HMD_SWITCH_CHOICE, HMD_SWITCH_ORIGIN, HMD_LOCAL_STRATEGY_FILE); 1 reason=unknown-id
             --back 1 (with --pid and --session): the running child again, on the model it is on now. That is the --model it was
             given until it has answered, and none after that: the person may have picked another, and the conversation says
             which. `restores=` is that one, to be named when another child has answered in the conversation since
    answered --pid P --session S    0 when the child has answered in S since it started, 1 when not
    preflight --pid P --choice C [--id ID] [--session S] [--claude BIN] [--local-bin PATH]
             0 ok=1; 1 reason=<last reason>. Blocking (run it in the background); its children get no terminal, their output
             goes to the log. A claude target sends one probe, and only for the confirmed request ID, not routed, not from a
             local-gateway environment, and with consent when the session started local. A local target runs
             `heimdall-local start`, checks the model and the size, and asks it for one token; an unknown size fails it
             (with no record to resolve the conversation from, pass --session).
    check    --pid P --choice C [--session S]    the re-check before the swap: 1 reason=<choice reason>. Also run `request`
             again then: a cancel or a newer request wins.
    session  --child C       pid session status of C's claude, or of the claude below C (local); 3 when none
    strategy --pid P --value ensemble|route|fast|strong|waterfall
    notice   --pid P --from C --to C --outcome done|rolled-back|failed [--reason R]   write notice.json, print the line
    consume-notice --pid P   print the line once and remove it; 3 when none
    state    --repo DIR      build_state() as JSON
Choice reasons: session-too-large session-size-unknown context-too-small local-down not-signed-in fallback-switch-on
laptop-consent-needed. Last reasons: see LAST_REASONS.
"""
import argparse
import collections
import contextlib
import json
import os
import re
import signal
import stat
import subprocess
import sys
import time
from importlib.util import module_from_spec, spec_from_file_location

HERE = os.path.dirname(os.path.realpath(__file__))
BIN = os.path.dirname(HERE)

CAP = "switch-v1"
ACTION = "session-switch"
REV_REL = os.path.join(".heimdall", "ui", "switch.rev")

Choice = collections.namedtuple("Choice", "id ai tier label")
CHOICES = (
    Choice("claude:default", "claude", "default", "Claude (default model)"),
    Choice("claude:opus", "claude", "opus", "Claude Opus"),
    Choice("claude:sonnet", "claude", "sonnet", "Claude Sonnet"),
    Choice("claude:haiku", "claude", "haiku", "Claude Haiku"),
    Choice("claude:fable", "claude", "fable", "Claude Fable"),
    Choice("local:auto", "local", "auto", "Local models (auto)"),
    Choice("local:fast", "local", "fast", "Local models (fast)"),
    Choice("local:strong", "local", "strong", "Local models (strong)"),
)
CHOICE_IDS = tuple(choice.id for choice in CHOICES)
_BY_ID = {choice.id: choice for choice in CHOICES}

ORIGINS = ("claude", "local", "third-party")
OTHER_BACKENDS = ("agy", "cursor", "codex", "grok")
AIS = ORIGINS + OTHER_BACKENDS
PENDING_STATES = ("queued", "preparing", "switching")
OUTCOMES = ("done", "rolled-back", "failed", "expired", "cancelled")
LAST_REASONS = ("local-start-failed", "local-model-missing", "cloud-probe-failed", "session-too-large", "start-failed",
                "ready-timeout", "term-ignored")
_AS_LAST_REASON = {"session-size-unknown": "session-too-large", "context-too-small": "session-too-large",
                   "local-down": "local-start-failed", "not-signed-in": "cloud-probe-failed",
                   "fallback-switch-on": "cloud-probe-failed", "laptop-consent-needed": "cloud-probe-failed", "unknown-id": None}

ANSWER_RESERVE = 31072  # hmd_local_session.ANSWER_RESERVE: room for the answer
MIN_ROOM = 40000        # hmd's own full prompt takes about 37000 tokens
LEAN_ROOM = 16000       # the lean one of local sessions about 5000 (hmd_local_prompt)
FULL_WINDOW = 1000000   # no conversation outgrows it, so its size need not be known
# the account's default model is not known to hmd, so it is taken as the small one
WINDOWS = {"default": 200000, "opus": FULL_WINDOW, "sonnet": FULL_WINDOW, "haiku": 200000, "fable": FULL_WINDOW}

REQUEST_TTL = 900
READY_TIMEOUT = {"claude": 90, "local": 180}
AUTH_TIMEOUT = 15
CLOUD_PROBE_TIMEOUT = 60
LOCAL_START_TIMEOUT = 900    # as long as the request lives
LOCAL_REQUEST_TIMEOUT = 600
PROBE_TIMEOUT = 1
CACHE_SECONDS = 10
STATE_LIMIT = 65536
TRANSCRIPT_SCAN = 64 * 1024 * 1024
LOG_ROTATE = 1 << 20

SESSION_ID_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]{0,63}")
REQUEST_ID_RE = re.compile(r"w-[0-9a-f]{8}")
MODEL_RE = re.compile(r"[A-Za-z0-9._\[\]-]{1,64}")
# what --model may be given: also a provider's own name, never an option
MODEL_ARG_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:/@\[\]-]{0,199}")
TOKEN_RE = re.compile(r"[a-z0-9][a-z0-9_-]{0,39}")
PID_DIR_RE = re.compile(r"[1-9][0-9]{0,9}")

_MODULES = {}
_PROBES = {}       # base_url -> (time, served or None)
_FABLE = {}        # (repo, policy override) -> (time, listed)
_TRANSCRIPTS = {}  # path -> ((size, mtime_ns), info)


class Refused(Exception):
    """A request turned down; `code` is the refusal of section 5.2."""

    def __init__(self, code):
        super().__init__(code)
        self.code = code


def _sibling(name):
    """A bin/lib module loaded by path, once."""
    if name not in _MODULES:
        spec = spec_from_file_location(name, os.path.join(HERE, name + ".py"))
        module = module_from_spec(spec)
        spec.loader.exec_module(module)
        _MODULES[name] = module
    return _MODULES[name]


def _int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def _choice(value):
    return _BY_ID.get(value) if isinstance(value, str) else None


def _matches(pattern, value):
    return isinstance(value, str) and pattern.fullmatch(value) is not None


# -- state files --------------------------------------------------------------------------------------------------------------
def heimdall_home(home=None):
    """`home`, else $HEIMDALL_HOME, else ~/.heimdall; None when there is no HOME either."""
    return home or _sibling("companion_remote_switches").heimdall_home()


def _writable_home(home):
    home = heimdall_home(home)
    if not home:
        raise OSError("no HEIMDALL_HOME or HOME to keep the switch state in")
    return home


def _rel(pid):
    return "restart/%d" % pid


def _read(home, pid, name):
    return _sibling("hmd_private_state").read_json(home, _rel(pid), name, STATE_LIMIT, 0o077, 0o022)


def _write(home, pid, name, data):
    os.makedirs(home, mode=0o700, exist_ok=True)
    _sibling("hmd_private_state").write(home, _rel(pid), name, data)


def _write_json(home, pid, name, value):
    _write(home, pid, name, json.dumps(value, sort_keys=True, separators=(",", ":")).encode("utf-8"))


def _remove(home, pid, name):
    return _sibling("hmd_private_state").remove(home, _rel(pid), name)


def _locked(home, pid):
    os.makedirs(home, mode=0o700, exist_ok=True)
    return _sibling("hmd_private_state").lock(home, _rel(pid), "switch.lock")


def _log(home, text):
    """Best effort: a diagnostic that cannot be written must not change what happens."""
    line = "%s %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), text)
    with contextlib.suppress(OSError):
        os.makedirs(home, mode=0o700, exist_ok=True)
        _sibling("hmd_private_state").append(home, "logs", "session-switch.log", line.encode("utf-8", "replace"),
                                             rotate_at=LOG_ROTATE)


def _touch_rev(home, repo):
    """The UI server watches this file: rewriting it sends a new state frame."""
    try:
        _sibling("hmd_private_state").write(repo, os.path.dirname(REV_REL), os.path.basename(REV_REL), b"%d\n" % time.time_ns())
    except OSError as exc:
        _log(home, "cannot touch %s in %s: %s" % (REV_REL, repo, exc))


# -- the launcher's record ----------------------------------------------------------------------------------------------------
def process_start(pid):
    """When process `pid` started, as ps tells it; None when there is none (or only its corpse). A pid alone gets reused."""
    try:
        done = subprocess.run(["ps", "-o", "state=,lstart=", "-p", str(pid)], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, timeout=10,
                              env={"PATH": os.environ.get("PATH", os.defpath), "LC_ALL": "C", "TZ": "UTC0"})
    except (OSError, subprocess.SubprocessError):
        return None
    fields = done.stdout.decode("utf-8", "replace").split()
    if len(fields) < 2 or fields[0].startswith("Z"):
        return None
    return " ".join(fields[1:])


def repo_root(path):
    """The git toplevel holding `path`, else its realpath: both sides name a repo the same way."""
    real = os.path.realpath(path)
    probe = real
    while not os.path.exists(os.path.join(probe, ".git")):
        parent = os.path.dirname(probe)
        if parent == probe:
            return real
        probe = parent
    return probe


def _valid_record(data, pid):
    if not isinstance(data, dict) or data.get("v") != 1 or not _int(data.get("pid")) or data["pid"] != pid:
        return False
    ai, child = data.get("ai"), data.get("child")
    if ai not in AIS or data.get("origin") not in ORIGINS:
        return False
    if not (isinstance(data.get("started"), str) and isinstance(data.get("repo"), str) and os.path.isabs(data["repo"])):
        return False
    if not (child is None or (_int(child) and child > 1)):
        return False
    if not (isinstance(data.get("cloud_ready"), bool) and isinstance(data.get("routed"), bool)):
        return False
    model, session, mark = data.get("model"), data.get("session"), data.get("mark")
    if not ((model is None or _matches(MODEL_ARG_RE, model)) and (session is None or _matches(SESSION_ID_RE, session))
            and (mark is None or (_int(mark) and mark >= 0))):
        return False
    if ai in OTHER_BACKENDS:
        return data.get("choice") is None
    choice = _choice(data.get("choice"))
    return choice is not None and choice.ai == ("local" if ai == "local" else "claude")


def read_record(pid, home=None):
    """The record of the live launcher `pid`; None when absent, untrusted, malformed, or `pid` is another process by now."""
    home = heimdall_home(home)
    if not home or not _int(pid) or pid <= 1:
        return None
    data = _read(home, pid, "launcher.json")
    if not _valid_record(data, pid) or process_start(pid) != data["started"]:
        return None
    return data


def discover(repo, home=None):
    """(record, None) for the one switchable launcher of `repo`, else (None or that record, why not)."""
    home = heimdall_home(home)
    root = repo_root(repo)
    found = []
    for name in _sibling("hmd_private_state").names(home, "restart") if home else ():
        if PID_DIR_RE.fullmatch(name):
            record = read_record(int(name), home)
            if record and record["repo"] == root:
                found.append(record)
    if len(found) != 1:
        return None, "multiple-sessions" if found else "unsupervised"
    return found[0], "backend-unsupported" if found[0]["ai"] in OTHER_BACKENDS else None


def cloud_ready(claude="claude", env=None):
    """Whether claude is signed in (`claude auth status`, no model call) in an environment that reaches the cloud."""
    env = dict(os.environ if env is None else env)
    if env.get("HMD_LOCAL_SESSION_URL"):
        return False  # routed to a local gateway: not the cloud
    try:
        done = subprocess.run([claude, "auth", "status"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, env=env, timeout=AUTH_TIMEOUT, start_new_session=True)
    except (OSError, subprocess.SubprocessError):
        return False
    return done.returncode == 0


def cloud_consent(home=None):
    """`hmd app remote-cloud on`, typed at the laptop: the "cloud" switch of companion_remote_switches."""
    return _sibling("companion_remote_switches").switch_enabled("cloud", heimdall_home(home))


def _inherited(pid, env):
    """HMD_SWITCH_ORIGIN / HMD_SWITCH_CHOICE, honoured only when HMD_LAUNCHER_PID is this launcher (I3). An origin that is
    there but unknown reads as the most restrictive one: local (cloud then needs the laptop consent)."""
    found = {}
    if env.get("HMD_LAUNCHER_PID") == str(pid):
        origin = env.get("HMD_SWITCH_ORIGIN")
        if origin:
            found["origin"] = origin if origin in ORIGINS else "local"
        found["choice"] = env.get("HMD_SWITCH_CHOICE")
    return found


def initial_choice(ai, home):
    """The choice a launcher that starts on `ai` is on."""
    if ai != "local":
        return "claude:default"
    strategy = (local_config(home) or {}).get("strategy")
    return {"fast": "local:fast", "strong": "local:strong"}.get(strategy, "local:auto")


def _given(previous, record, model, session, env):
    """The "model", "session" and "mark" of `record`: taken when its child is a new one, kept while that runs on the same choice."""
    if record["child"] is None or any(previous.get(name) != record[name] for name in ("child", "ai")):
        # any other name (cursor and grok have their own) is of no use here, and no reason to go without a record
        model = model if _matches(MODEL_ARG_RE, model) else None
        session = session if _matches(SESSION_ID_RE, session) else None
        return {"model": model, "session": session, "mark": transcript_info(session, env)["size"] if model else None}
    if previous["choice"] == record["choice"]:
        return {name: previous.get(name) for name in ("model", "session", "mark")}
    # between the local models, in the claude that runs: its next answer is the first of the new one
    talk = _conversation(previous, None, env)
    return {"model": None if _tells_model(previous, talk) else previous.get("model"), "session": talk["session"], "mark": talk["size"]}


def publish(pid, repo, ai, child=None, choice=None, origin=None, ready=None, routed=False, claude="claude", model=None, session=None,
            home=None, env=None):
    """Write and return the record of the launcher `pid`: by the supervisor once its trap is installed, and after every change.
    What is not given is kept, inherited or implied (see the `publish` verb); `ready` is cloud_ready."""
    env = os.environ if env is None else env
    home = _writable_home(home)
    started = process_start(pid)
    if started is None:
        raise OSError("cannot publish: no process %d" % pid)
    previous, inherited = read_record(pid, home) or {}, _inherited(pid, env)
    origin = origin or previous.get("origin") or inherited.get("origin") or (ai if ai in ORIGINS else "third-party")
    if ai not in OTHER_BACKENDS and not choice:
        family = "local" if ai == "local" else "claude"
        kept = [_choice(value) for value in (previous.get("choice"), inherited.get("choice"))]
        choice = next((known.id for known in kept if known and known.ai == family), None) or initial_choice(ai, home)
    if ready is None:
        ready = ai == "claude" or (ai not in OTHER_BACKENDS and cloud_ready(claude, env))
    record = {"v": 1, "pid": pid, "started": started, "repo": repo_root(repo), "child": child, "ai": ai,
              "choice": None if ai in OTHER_BACKENDS else choice, "origin": origin, "cloud_ready": ready, "routed": bool(routed)}
    record.update(_given(previous, record, model, session, env))
    if not _valid_record(record, pid):
        raise ValueError("not a record of the protocol: ai %r, choice %r, origin %r, child %r" % (ai, choice, origin, child))
    _write_json(home, pid, "launcher.json", record)
    return record


def unpublish(pid, home=None):
    """Remove the record (before any exec or exit). What was concluded stays."""
    return _remove(_writable_home(home), pid, "launcher.json")


# -- the conversation ---------------------------------------------------------------------------------------------------------
def claude_dir(env=None):
    env = os.environ if env is None else env
    return env.get("CLAUDE_CONFIG_DIR") or os.path.join(env.get("HOME") or os.path.expanduser("~"), ".claude")


def _object_in(path, limit=-1):
    """The JSON object in one of claude's files, or None."""
    try:
        if not stat.S_ISREG(os.stat(path).st_mode):
            return None
        with open(path, "rb") as handle:
            data = json.loads(handle.read(limit).decode("utf-8"))
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def _session_of(pid, env):
    """claude's own record of process `pid` (<claude>/sessions/<pid>.json), or None."""
    data = _object_in(os.path.join(claude_dir(env), "sessions", "%d.json" % pid), STATE_LIMIT)
    if data is None or data.get("pid", pid) != pid or not _matches(SESSION_ID_RE, data.get("sessionId")):
        return None
    status = data.get("status")
    return {"pid": pid, "session": data["sessionId"], "status": status if _matches(TOKEN_RE, status) else None}


def claude_session(child, env=None):
    """{"pid","session","status"} of the claude of the launcher's child `child`: its own, else that of a process below it (in a
    local session the gateway sits between them); None when there is none."""
    if not _int(child) or child <= 1:
        return None
    found = _session_of(child, env)
    if found:
        return found
    try:
        listing = subprocess.run(["ps", "-A", "-o", "pid=,ppid="], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                 stderr=subprocess.DEVNULL, timeout=10).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    below = {}
    for line in listing.decode("ascii", "replace").split("\n"):
        pair = line.split()
        if len(pair) == 2 and pair[0].isdigit() and pair[1].isdigit():
            below.setdefault(int(pair[1]), []).append(int(pair[0]))
    level = [child]
    for _depth in range(3):
        level = [pid for parent in level for pid in below.get(parent, ())]
        for pid in level:
            found = _session_of(pid, env)
            if found:
                return found
    return None


def find_transcript(session, env=None):
    """(path or None, looked): the newest <claude>/projects/*/<session>.jsonl; looked is False when it could not be searched."""
    base = os.path.join(claude_dir(env), "projects")
    newest = (0, None)
    try:
        for name in os.listdir(base):
            path = os.path.join(base, name, session + ".jsonl")
            try:
                info = os.stat(path)
            except (FileNotFoundError, NotADirectoryError):
                continue
            if stat.S_ISREG(info.st_mode) and info.st_mtime_ns >= newest[0]:
                newest = (info.st_mtime_ns, path)
    except OSError:
        return None, False
    return newest[1], True


def _lines_from_the_end(handle, size):
    """The lines of the open binary file, last first. ValueError once TRANSCRIPT_SCAN bytes have not been enough."""
    position, partial, step = size, b"", 65536
    while position:
        if size - position >= TRANSCRIPT_SCAN:
            raise ValueError("no turn in the last %d bytes" % TRANSCRIPT_SCAN)
        take = min(step, position)
        position -= take
        handle.seek(position)
        lines = (handle.read(take) + partial).split(b"\n")
        partial = lines[0]
        yield from reversed(lines[1:])
        step = min(step * 2, 8 * 1024 * 1024)
    yield partial


def _turn(line):
    """{"tokens","model","asked"} when `line` is an assistant turn of the main conversation that says how big it was, else None.
    model signed the answer, asked is the one claude wanted: a local gateway answers for any. ValueError when the size cannot be
    counted."""
    if b'"assistant"' not in line:
        return None
    try:
        entry = json.loads(line.decode("utf-8"))
    except ValueError:
        return None
    if not isinstance(entry, dict) or entry.get("type") != "assistant" or entry.get("isSidechain") is True \
            or entry.get("isApiErrorMessage") is True:
        return None
    message = entry.get("message")
    if not isinstance(message, dict) or message.get("model") == "<synthetic>" or message.get("usage") is None:
        return None
    usage = message["usage"]
    if not isinstance(usage, dict):
        raise ValueError("usage is not an object")
    counts = [usage.get(key) or 0 for key in ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens",
                                              "output_tokens")]
    if not all(_int(count) and count >= 0 for count in counts):
        raise ValueError("a token count is not a count")
    if not sum(counts):
        return None
    model, asked = message.get("model"), entry.get("requestedModel")
    if asked is None and isinstance(model, str) and model.startswith("claude-"):
        asked = model  # an older claude keeps only the signature; one of a local model says nothing about what was asked
    return {"tokens": sum(counts), "model": model if _matches(MODEL_RE, model) else None,
            "asked": asked if _matches(MODEL_ARG_RE, asked) else None}


def transcript_info(session, env=None):
    """{"tokens","model","asked","at","size","exists"} of a conversation. tokens: input + cache read + cache creation + output of
    its last turn, 0 before the first one, None when that cannot be told; model and asked: see _turn; at: where in the transcript
    that turn begins, None without one; size: of the transcript. exists: None when the transcripts could not be searched."""
    unknown = {"tokens": None, "model": None, "asked": None, "at": None, "size": 0, "exists": None}
    if not _matches(SESSION_ID_RE, session):
        return unknown
    path, looked = find_transcript(session, env)
    if path is None:
        return dict(unknown, tokens=0, exists=False) if looked else unknown
    result = dict(unknown, tokens=0, exists=True)
    try:
        with open(path, "rb") as handle:
            stamp = os.fstat(handle.fileno())
            key = (stamp.st_size, stamp.st_mtime_ns)
            cached = _TRANSCRIPTS.get(path)
            if cached and cached[0] == key:
                return dict(cached[1])
            result["size"] = begin = stamp.st_size
            for line in _lines_from_the_end(handle, stamp.st_size):
                begin -= len(line)
                turn = _turn(line)
                if turn:
                    result.update(turn, at=begin)
                    break
                begin -= 1  # the line break in front of it
    except (OSError, ValueError):
        return dict(result, tokens=None)
    if len(_TRANSCRIPTS) >= 32:
        _TRANSCRIPTS.clear()
    _TRANSCRIPTS[path] = (key, result)
    return dict(result)


def _conversation(record, session, env):
    """transcript_info() of the conversation under `record` (`session`: its id when already known), with its "session"."""
    if session is None:
        found = claude_session(record["child"], env) if record["child"] else None
        session = found["session"] if found else None
    return dict(transcript_info(session, env), session=session)


def _tells_model(record, talk):
    """Whether the last turn of the conversation `talk` says which model the launcher's child is on: not while the child was
    given one, or another choice, and has not answered since."""
    mark = record.get("mark")
    return mark is None or (talk["at"] is not None and (talk["session"] != record.get("session") or talk["at"] >= mark))


# -- availability -------------------------------------------------------------------------------------------------------------
def configured_model(env=None):
    """The model claude starts on by itself in this folder, for --model: "default" when the person has configured none, None when
    what is configured is no model name. `--model default` is not that: it is the built-in one, whatever is configured. As claude
    2.1.358 has it: ANTHROPIC_MODEL (an `env` block of the settings sets it over the environment's) before `model`, and of the
    settings the folder's local ones before the folder's before the person's. An empty name is none, and hides those after it."""
    env = os.environ if env is None else env
    folder = os.path.join(os.getcwd(), ".claude")
    paths = [os.path.join(folder, "settings.local.json"), os.path.join(folder, "settings.json"),
             os.path.join(claude_dir(env), "settings.json")]
    files = [found for found in map(_object_in, paths) if found]
    pins = [found["env"].get("ANTHROPIC_MODEL") for found in files if isinstance(found.get("env"), dict)]
    pins.append(env.get("ANTHROPIC_MODEL"))
    name = ""
    for names in (pins, [found.get("model") for found in files]):
        name = name or next((value.strip() for value in names if isinstance(value, str)), "")
    name = name or "default"
    return name if _matches(MODEL_ARG_RE, name) else None


def resolve_model(tier, repo=None, env=None):
    """The --model string of a Claude tier (bin/heimdall-model-resolve under the repo's policy); None when it may not be used."""
    if tier == "default":
        return configured_model(env)
    env = dict(os.environ if env is None else env)
    if repo:
        env["HEIMDALL_REPO"] = repo
    try:
        done = subprocess.run(["bash", os.path.join(BIN, "heimdall-model-resolve"), tier], stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return None
    model = done.stdout.decode("utf-8", "replace").strip()
    return model if done.returncode == 0 and _matches(MODEL_RE, model) else None


def _listed(choice, repo, env):
    """claude:fable is offered only where the repo's policy lets it be resolved."""
    if choice.tier != "fable":
        return True
    key = (repo, (os.environ if env is None else env).get("HEIMDALL_REPO_POLICY"))
    cached = _FABLE.get(key)
    if not cached or time.monotonic() - cached[0] >= CACHE_SECONDS:
        cached = _FABLE[key] = (time.monotonic(), resolve_model("fable", repo, env) is not None)
    return cached[1]


def listed_choice(choice_id, repo=None, env=None):
    """The choice `choice_id` names -- looked up, never parsed -- when this repo offers it, else None."""
    choice = _choice(choice_id)
    return choice if choice and _listed(choice, repo, env) else None


def local_config(home):
    """local.json over the documented defaults, or None when it cannot be understood."""
    llama = _sibling("hmd_local_llama")
    try:
        return llama.load_config(os.path.join(home, "local.json"))
    except llama.LocalError:
        return None


def strategy_for(choice, config):
    if choice.tier != "auto":
        return choice.tier
    configured = (config or {}).get("strategy")
    return configured if configured in ("ensemble", "route", "waterfall") else _sibling("hmd_local_llama").DEFAULT_STRATEGY


def _role(choice):
    return "strong" if choice.tier == "strong" else "fast"


def _malformed(llama):
    """What reading a local server's answers can raise: its own errors, and those of a listing whose parts are not what they should be."""
    return (llama.LocalError, AttributeError, LookupError, TypeError, ValueError)


def _served(base_url):
    """{model: context size or None} of a local server that answers within a second (loopback only), else None. Cached."""
    cached = _PROBES.get(base_url)
    if cached and time.monotonic() - cached[0] < CACHE_SECONDS:
        return cached[1]
    llama = _sibling("hmd_local_llama")

    class Quick(llama.Llama):
        def _json(self, method, path, payload, timeout):
            return super()._json(method, path, payload, min(timeout, PROBE_TIMEOUT))

    try:
        served = Quick(base_url).models()
    except _malformed(llama):
        served = None
    _PROBES[base_url] = (time.monotonic(), served)
    return served


def size_reason(context, tokens, room=MIN_ROOM):
    """Why a model holding `context` tokens cannot take a conversation of `tokens` (section 1.2), or None."""
    if context is None or context - ANSWER_RESERVE < room:
        return "context-too-small"
    if tokens is None:
        return "session-size-unknown"
    return "session-too-large" if tokens > context - ANSWER_RESERVE else None


def _local_room(config):
    """The room a local model must leave a conversation: less when its sessions get the lean prompt."""
    llama = _sibling("hmd_local_llama")
    try:
        return LEAN_ROOM if llama.prompt_profile(config) == "lean" else MIN_ROOM
    except llama.LocalError:
        return MIN_ROOM


def _cloud_reason(choice, record, tokens, consent):
    if record["routed"]:
        return "fallback-switch-on"
    if not record["cloud_ready"]:
        return "not-signed-in"
    window = WINDOWS[choice.tier]
    if tokens is not None or window < FULL_WINDOW:
        reason = size_reason(window, tokens)
        if reason:
            return reason
    # last, so that it is reported only when nothing else stands in the way: `not-allowed` comes after `choice-unavailable`
    return "laptop-consent-needed" if record["origin"] == "local" and not consent else None


def _local_reason(choice, config, tokens):
    if config is None:
        return "local-down"
    served = _served(config["base_url"])
    if served is None:
        if not config["serve"]:
            return "local-down"
        # hmd starts it; the preflight checks the fit once the server can be asked
        return "session-size-unknown" if tokens is None else None
    model = config["roles"][_role(choice)]
    if model not in served:
        return "local-down"
    return size_reason(served[model], tokens, _local_room(config))


def _reason(choice, record, tokens, home):
    if choice.ai == "local":
        return _local_reason(choice, local_config(home), tokens)
    return _cloud_reason(choice, record, tokens, record["origin"] == "local" and cloud_consent(home))


def unavailable(record, choice_id, session=None, home=None, env=None):
    """Why `choice_id` cannot be applied to this launcher now (a choice reason, or unknown-id), else None: the re-check before
    the swap. The current choice is what runs, so it is never unavailable."""
    home = heimdall_home(home)
    if choice_id == record["choice"]:
        return None
    choice = listed_choice(choice_id, record["repo"], env)
    if choice is None:
        return "unknown-id"
    return _reason(choice, record, _conversation(record, session, env)["tokens"], home)


# -- requests and status ------------------------------------------------------------------------------------------------------
def _pending(item):
    if not (isinstance(item, dict) and _matches(REQUEST_ID_RE, item.get("id")) and _choice(item.get("choice"))
            and item.get("status") in PENDING_STATES and _int(item.get("requested_at")) and _int(item.get("expires_at"))):
        return None
    blocked = item.get("blocked")
    return {"id": item["id"], "choice": item["choice"], "status": item["status"],
            "blocked": blocked if _matches(TOKEN_RE, blocked) else None,
            "requested_at": item["requested_at"], "expires_at": item["expires_at"]}


def _last(item):
    if not (isinstance(item, dict) and _matches(REQUEST_ID_RE, item.get("id")) and _choice(item.get("choice"))
            and item.get("outcome") in OUTCOMES and _int(item.get("at"))):
        return None
    reason = item.get("reason")
    return {"id": item["id"], "choice": item["choice"], "outcome": item["outcome"],
            "reason": reason if reason in LAST_REASONS else None, "at": item["at"]}


def _read_status(home, record):
    data = _read(home, record["pid"], "switch-status.json")
    if not data or data.get("v") != 1 or data.get("launcher_started") != record["started"]:
        return {"pending": None, "last": None}
    return {"pending": _pending(data.get("pending")), "last": _last(data.get("last"))}


def _asked(home, record):
    """switch.json as it is; None when absent, untrusted, malformed or addressed to another process."""
    data = _read(home, record["pid"], "switch.json")
    if not (data and data.get("v") == 1 and data.get("launcher_started") == record["started"]
            and _matches(REQUEST_ID_RE, data.get("id")) and _choice(data.get("choice")) and _choice(data.get("from"))
            and isinstance(data.get("confirm"), bool) and isinstance(data.get("cancel"), bool)
            and _int(data.get("requested_at")) and _int(data.get("expires_at"))):
        return None
    return data


def read_request(record, home=None, now=None):
    """The request waiting for the supervisor, with "expired" and "cancel"; None when there is none or it is concluded."""
    home = heimdall_home(home)
    data = _asked(home, record)
    if data is None:
        return None
    last = _read_status(home, record)["last"]
    if last and last["id"] == data["id"]:
        return None
    now = int(time.time()) if now is None else now
    return dict(data, expired=now >= data["expires_at"], cancel=data["cancel"] or data["choice"] == record["choice"])


def _save_status(home, record, pending, last):
    _write_json(home, record["pid"], "switch-status.json",
                {"v": 1, "launcher_started": record["started"], "pending": pending, "last": last})
    _touch_rev(home, record["repo"])


def _drop_request(home, record, request_id):
    """Remove switch.json while it still holds `request_id` (call under the lock: a newer request stays)."""
    asked = _asked(home, record)
    if asked and asked["id"] == request_id:
        _remove(home, record["pid"], "switch.json")


def set_pending(record, request_id, choice_id, status, blocked=None, home=None, now=None):
    """The supervisor's progress on a request; `blocked` is the restart gate's reason token."""
    if not (_matches(REQUEST_ID_RE, request_id) and _choice(choice_id) and status in PENDING_STATES):
        raise ValueError("not a request status: %r %r %r" % (request_id, choice_id, status))
    home = _writable_home(home)
    now = int(time.time()) if now is None else now
    with _locked(home, record["pid"]):
        seen = _read_status(home, record)
        known = next((item for item in (_asked(home, record), seen["pending"]) if item and item["id"] == request_id), None)
        _save_status(home, record, {"id": request_id, "choice": choice_id, "status": status,
                                    "blocked": blocked if _matches(TOKEN_RE, blocked) else None,
                                    "requested_at": known["requested_at"] if known else now,
                                    "expires_at": known["expires_at"] if known else now + REQUEST_TTL}, seen["last"])


def conclude(record, request_id, choice_id, outcome, reason=None, home=None, now=None):
    """The end of a request. `reason` may be a choice reason, which is reported as the matching last reason."""
    reason = _AS_LAST_REASON.get(reason, reason)
    if not (_matches(REQUEST_ID_RE, request_id) and _choice(choice_id) and outcome in OUTCOMES
            and (reason is None or reason in LAST_REASONS)):
        raise ValueError("not a conclusion: %r %r %r %r" % (request_id, choice_id, outcome, reason))
    home = _writable_home(home)
    now = int(time.time()) if now is None else now
    with _locked(home, record["pid"]):
        pending = _read_status(home, record)["pending"]
        if pending and pending["id"] == request_id:
            pending = None
        _save_status(home, record, pending,
                     {"id": request_id, "choice": choice_id, "outcome": outcome, "reason": reason, "at": now})
        _drop_request(home, record, request_id)


def cancel(record, request_id, home=None, now=None):
    """Carry out a cancel request: the waiting one ends `cancelled`. False when it came too late (switching or switched)."""
    home = _writable_home(home)
    now = int(time.time()) if now is None else now
    with _locked(home, record["pid"]):
        asked, pending = _asked(home, record), _read_status(home, record)["pending"]
        mine = bool(asked and asked["id"] == request_id)
        late = bool(pending and pending["status"] == "switching") or (mine and asked["from"] != record["choice"])
        if not late and (pending or mine):
            ended = pending or {"id": request_id, "choice": record["choice"]}
            _save_status(home, record, None, {"id": ended["id"], "choice": ended["choice"], "outcome": "cancelled",
                                              "reason": None, "at": now})
        _drop_request(home, record, request_id)
    return not late


# -- the phone side -----------------------------------------------------------------------------------------------------------
def _blank(reason):
    return {"v": 1, "supported": False, "reason": reason, "origin": None, "current": None, "session_tokens": None,
            "choices": [], "pending": None, "last": None}


def _describe(record, home, env, now):
    talk = _conversation(record, None, env)
    choices = []
    for choice in CHOICES:
        current = choice.id == record["choice"]
        if not (current or _listed(choice, record["repo"], env)):
            continue
        why = None if current else _reason(choice, record, talk["tokens"], home)
        choices.append({"id": choice.id, "ai": choice.ai, "label": choice.label, "available": why is None, "reason": why,
                        "confirm": choice.ai == "claude" and not current})
    status = _read_status(home, record)
    pending, asked = status["pending"], read_request(record, home, now)
    # a request the supervisor has not taken yet is already waiting -- unless it is switching to an earlier one
    if asked and not (asked["expired"] or asked["cancel"]) \
            and not (pending and (pending["status"] == "switching" or pending["id"] == asked["id"])):
        pending = {"id": asked["id"], "choice": asked["choice"], "status": "queued", "blocked": None,
                   "requested_at": asked["requested_at"], "expires_at": asked["expires_at"]}
    return {"v": 1, "supported": True, "reason": None, "origin": record["origin"],
            "current": {"ai": record["ai"], "choice": record["choice"], "model": talk["model"] if _tells_model(record, talk) else None},
            "session_tokens": talk["tokens"], "choices": choices, "pending": pending, "last": status["last"]}


def build_state(repo, home=None, env=None, now=None):
    """The `ai_switch` block of section 5.3 for `repo`."""
    home = heimdall_home(home)
    record, reason = discover(repo, home)
    return _blank(reason) if reason else _describe(record, home, env, now)


def check_request(state, choice_id, confirm=False):
    """The first refusal of section 5.2, from `unsupervised` to `switch-in-progress`, that the request meets; else None."""
    if not state["supported"]:
        return state["reason"]
    entry = next((item for item in state["choices"] if item["id"] == choice_id), None)
    if entry is None:
        return "unknown-id"
    if entry["reason"] is not None:
        return "not-allowed" if entry["reason"] == "laptop-consent-needed" else "choice-unavailable"
    if entry["confirm"] and confirm is not True:
        return "confirm-required"
    if state["pending"] and state["pending"]["status"] == "switching":
        return "switch-in-progress"
    return None


def effective(ai, choice_id):
    """When `choice_id` takes hold in a session on `ai`: only local to local needs no restart."""
    choice = _choice(choice_id)
    return "next-request" if ai == "local" and choice and choice.ai == "local" else "at-idle"


def signal_supervisor(record, home=None):
    """SIGUSR1 to the launcher, only while it is still published: it writes its record after installing the trap and removes it
    before any exec or exit, and an untrapped USR1 would end it. A reused pid is left alone."""
    current = read_record(record["pid"], home)  # also checks the pid's start time
    if current is None or current["started"] != record["started"]:
        return False
    try:
        os.kill(record["pid"], signal.SIGUSR1)
    except OSError:
        return False
    return True


def acknowledged(pid, request_id, home=None):
    """Whether the supervisor has taken the request, or it is gone; False while it should be signalled again."""
    home = heimdall_home(home)
    record = read_record(pid, home)
    if record is None:
        return False
    asked = _asked(home, record)
    if asked is None or asked["id"] != request_id:
        return True
    status = _read_status(home, record)
    return any(item and item["id"] == request_id for item in (status["pending"], status["last"]))


def submit(repo, choice_id, confirm=False, request_id=None, home=None, env=None, now=None):
    """The phone side of `session-switch`: check, write switch.json, signal the supervisor. Raises Refused."""
    if request_id is not None and not _matches(REQUEST_ID_RE, request_id):
        raise Refused("bad-params")
    home = heimdall_home(home)
    now = int(time.time()) if now is None else now
    record, reason = discover(repo, home)
    state = _blank(reason) if reason else _describe(record, home, env, now)
    code = check_request(state, choice_id, confirm)
    if code:
        raise Refused(code)
    pending = state["pending"]
    answer = {"id": request_id or "w-" + os.urandom(4).hex(), "choice": choice_id,
              "effective": effective(record["ai"], choice_id), "detail": None}
    if pending and pending["choice"] == choice_id:  # already waiting: nothing to start over
        return dict(answer, id=pending["id"], detail="unchanged")
    cancelling = choice_id == record["choice"]
    if cancelling:
        if not pending:
            return dict(answer, detail="unchanged")
        answer["detail"] = "cancelled"
    request = {"v": 1, "id": answer["id"], "choice": choice_id, "from": record["choice"], "cancel": cancelling,
               "confirm": confirm is True, "requested_at": now, "expires_at": now + REQUEST_TTL,
               "launcher_started": record["started"]}
    try:
        with _locked(home, record["pid"]):
            latest = _read_status(home, record)["pending"]
            if latest and latest["status"] == "switching":
                raise Refused("switch-in-progress")
            _write_json(home, record["pid"], "switch.json", request)
    except OSError as exc:
        _log(home, "cannot write the request for launcher %d: %s" % (record["pid"], exc))
        raise Refused("write-failed") from exc
    _touch_rev(home, record["repo"])
    signal_supervisor(record, home)
    return answer


# -- what the supervisor does with a choice -----------------------------------------------------------------------------------
def write_strategy(pid, value, home=None):
    """The strategy a running local gateway applies from its next request."""
    if value not in _sibling("hmd_local_llama").STRATEGIES:
        raise ValueError("unknown strategy %r" % value)
    _write(_writable_home(home), pid, "local-strategy", (value + "\n").encode("ascii"))


def plan(choice_id, pid=None, session=None, back=False, home=None, env=None):
    """How to start the launcher's child on `choice_id`, or with `back` the running one again (see the `plan` verb). Raises
    Refused("unknown-id")."""
    home = _writable_home(home)
    if session is not None and not _matches(SESSION_ID_RE, session):
        raise ValueError("not a session id: %r" % session)
    record = read_record(pid, home) if pid else None
    repo = record["repo"] if record else repo_root(os.getcwd())
    talk = dict(transcript_info(session, env), session=session)
    if back:  # what runs may go on, whatever may be started now
        choice = _choice(choice_id) if record else None
        model = None if choice is None or _tells_model(record, talk) else record.get("model")
    else:
        choice = listed_choice(choice_id, repo, env)
        model = None
        if choice:
            model = resolve_model(choice.tier, repo, env) if choice.ai == "claude" else "default"
    if choice is None or (model is None and not back):
        raise Refused("unknown-id")
    args = []
    if session and talk["exists"] is not False:
        args += ["--resume", session]
    if model:  # every new choice names one: a resume would go on with the conversation's
        args += ["--model", model]
    environment = ["HMD_SWITCH_CHOICE=" + choice.id]
    if record:
        environment.append("HMD_SWITCH_ORIGIN=" + record["origin"])
    strategy = None
    if choice.ai == "local":
        strategy = strategy_for(choice, local_config(home))
        if pid:
            environment.append("HMD_LOCAL_STRATEGY_FILE=" + os.path.join(home, _rel(pid), "local-strategy"))
    live = record and effective(record["ai"], choice.id) == "next-request"
    return {"ai": choice.ai, "choice": choice.id, "mode": "live" if live else "restart", "strategy": strategy,
            "ready_timeout": READY_TIMEOUT[choice.ai], "restores": None if model else talk["asked"], "args": args,
            "env": environment}


def _run(argv, env, cwd, timeout, log):
    """The exit status of argv; None when it cannot run or outlives `timeout`. Nothing reaches the terminal the TUI owns: no
    stdin, output to the `log` descriptor, a session of its own."""
    try:
        child = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=log, stderr=log, env=env, cwd=cwd,
                                 start_new_session=True)
    except (OSError, ValueError) as exc:
        os.write(log, ("cannot run %s: %s\n" % (argv[0], exc)).encode("utf-8", "replace"))
        return None
    try:
        return child.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        return None
    finally:
        if child.poll() is None:
            with contextlib.suppress(OSError):
                os.killpg(child.pid, signal.SIGKILL)
            child.wait()


def _cloud_problem(record, choice, request_id, home, env, now):
    """Why not even a probe may be sent (I1), or None."""
    if record is None:
        return "no live launcher record"
    if env.get("HMD_LOCAL_SESSION_URL"):
        return "this environment routes claude to a local gateway"
    if record["routed"]:
        return "fallback routing would send it to a third party"
    if record["origin"] == "local" and not cloud_consent(home):
        return "the session started local: `hmd app remote-cloud on` is needed"
    asked = read_request(record, home, now)
    if not (asked and asked["id"] == request_id and asked["choice"] == choice.id and asked["confirm"]
            and not asked["expired"] and not asked["cancel"]):
        return "no confirmed request for it is waiting"
    return None


def _preflight_cloud(record, choice, request_id, claude, home, env, now, log):
    problem = _cloud_problem(record, choice, request_id, home, env, now)
    model = None if problem else resolve_model(choice.tier, record["repo"], env)
    if model is None:
        _log(home, "preflight %s: %s" % (choice.id, problem or "the model may not be used here"))
        return "cloud-probe-failed"
    status = _run([claude, "--safe-mode", "-p", "Reply OK", "--model", model, "--tools", "", "--no-session-persistence"],
                  env, record["repo"], CLOUD_PROBE_TIMEOUT, log)
    if status == 0:
        return None
    _log(home, "preflight %s: the probe %s" % (choice.id, "did not finish" if status is None else "exited %d" % status))
    return "cloud-probe-failed"


def _preflight_local(record, choice, session, local_bin, home, env, log):
    status = _run([local_bin, "start"], dict(env, HEIMDALL_HOME=home), record["repo"] if record else None,
                  LOCAL_START_TIMEOUT, log)
    config = local_config(home)
    if status != 0 or config is None:
        _log(home, "preflight %s: `%s start` failed or local.json cannot be read" % (choice.id, local_bin))
        return "local-start-failed"
    llama = _sibling("hmd_local_llama")
    model = config["roles"][_role(choice)]
    try:
        client = llama.Llama(config["base_url"])
        state = client.states().get(model)
        if state is None or state.get("failed"):
            return "local-model-missing"
        talk = _conversation(record, session, env) if record else transcript_info(session, env)
        if size_reason(client.models().get(model), talk["tokens"], _local_room(config)):
            return "session-too-large"
        client._json("POST", "/v1/messages", {"model": model, "max_tokens": 1,
                                               "messages": [{"role": "user", "content": "Reply OK"}]}, LOCAL_REQUEST_TIMEOUT)
    except _malformed(llama) as exc:
        _log(home, "preflight %s: %s" % (choice.id, getattr(exc, "message", None) or repr(exc)))
        return "local-start-failed"
    return None


def preflight(pid, choice_id, request_id=None, session=None, claude="claude", local_bin=None, home=None, env=None, now=None):
    """Prove the target before the old session is touched (4.1, steps 1 and 2): None when proved, else the reason the request
    fails with (unknown-id for a choice that is not offered). A claude target needs the confirmed request `request_id`."""
    home = _writable_home(home)
    env = dict(os.environ if env is None else env)
    record = read_record(pid, home)
    choice = listed_choice(choice_id, record["repo"] if record else None, env)
    if choice is None:
        return "unknown-id"
    os.makedirs(home, mode=0o700, exist_ok=True)
    log = _sibling("hmd_private_state").open_append(home, "logs", "session-switch.log")
    try:
        if choice.ai == "claude":
            return _preflight_cloud(record, choice, request_id, claude, home, env, now, log)
        return _preflight_local(record, choice, session, local_bin or os.path.join(BIN, "heimdall-local"), home, env, log)
    finally:
        os.close(log)


def notice_text(previous, chosen, outcome, reason=None):
    """The line the person in the session is told (section 4.2)."""
    if outcome == "done":
        return "[heimdall] phone switched this session: %s -> %s - same conversation" % (previous, chosen)
    why = " (%s)" % reason if reason else ""
    if outcome == "rolled-back":
        return "[heimdall] phone switch to %s failed%s - back on %s, same conversation" % (chosen, why, previous)
    return "[heimdall] phone switch to %s failed%s - still on %s" % (chosen, why, previous)


def _notice_line(data):
    if not (data and data.get("v") == 1 and _choice(data.get("from")) and _choice(data.get("to"))
            and data.get("outcome") in ("done", "rolled-back", "failed")
            and (data.get("reason") is None or data.get("reason") in LAST_REASONS)):
        return None
    return notice_text(data["from"], data["to"], data["outcome"], data.get("reason"))


def write_notice(pid, previous, chosen, outcome, reason=None, home=None):
    """Leave the one-shot notice for the session's hook and return its line."""
    notice = {"v": 1, "from": previous, "to": chosen, "outcome": outcome, "reason": _AS_LAST_REASON.get(reason, reason),
              "at": int(time.time())}
    line = _notice_line(notice)
    if line is None:
        raise ValueError("not a notice: %r %r %r %r" % (previous, chosen, outcome, reason))
    _write_json(_writable_home(home), pid, "notice.json", notice)
    return line


def consume_notice(pid, home=None):
    """The notice line, once (two hooks can fire together: the rename picks the one that gets it), else None."""
    home = _writable_home(home)
    taken = "notice.taken-%s" % os.urandom(4).hex()
    try:
        _sibling("hmd_private_state").rename(home, _rel(pid), "notice.json", taken)
    except OSError:
        return None
    data = _read(home, pid, taken)
    _remove(home, pid, taken)
    return _notice_line(data)


# -- command line -------------------------------------------------------------------------------------------------------------
_VERBS = {  # verb: (required options, optional ones)
    "publish": ("pid repo ai", "child choice origin cloud-ready routed claude model session"),
    "unpublish": ("pid", ""),
    "record": ("pid", ""),
    "request": ("pid", ""),
    "status": ("pid id choice state", "blocked"),
    "conclude": ("pid id choice outcome", "reason"),
    "cancel": ("pid id", ""),
    "plan": ("choice", "pid session back"),
    "answered": ("pid session", ""),
    "preflight": ("pid choice", "id session claude local-bin"),
    "check": ("pid choice", "session"),
    "session": ("child", ""),
    "strategy": ("pid value", ""),
    "notice": ("pid from to outcome", "reason"),
    "consume-notice": ("pid", ""),
    "state": ("repo", ""),
}


def _parse(argv):
    parser = argparse.ArgumentParser(prog="hmd_session_switch.py", description="Session switch verbs; see the module docstring.")
    verbs = parser.add_subparsers(dest="verb", required=True)
    for verb, (required, optional) in _VERBS.items():
        sub = verbs.add_parser(verb)
        for name in required.split() + optional.split():
            sub.add_argument("--" + name, dest=name.replace("-", "_"), required=name in required.split(),
                             type=int if name in ("pid", "child") else str)
    return vars(parser.parse_args(argv))


def _emit(pairs):
    """key=value lines; a list value repeats its key."""
    for key, value in pairs:
        for item in value if isinstance(value, list) else [value]:
            text = "" if item is None else str(int(item)) if isinstance(item, bool) else str(item)
            if "\n" in text or "\r" in text:
                raise OSError("%s holds a line break" % key)
            sys.stdout.write("%s=%s\n" % (key, text))


def _flag(value, unset=None):
    if value in (None, "auto"):
        return unset
    if value not in ("0", "1"):
        raise ValueError("a flag is 0 or 1, not %r" % value)
    return value == "1"


def _launcher_verb(verb, o):
    """The verbs about one live launcher."""
    record = read_record(o["pid"])
    if record is None:
        return 3
    if verb == "record":
        _emit(record.items())
    elif verb == "request":
        asked = read_request(record)
        if asked is None:
            return 3
        _emit((key, asked[key]) for key in ("id", "choice", "confirm", "requested_at", "expires_at", "expired", "cancel"))
    elif verb == "status":
        set_pending(record, o["id"], o["choice"], o["state"], o["blocked"])
    elif verb == "conclude":
        conclude(record, o["id"], o["choice"], o["outcome"], o["reason"])
    elif verb == "cancel":
        return 0 if cancel(record, o["id"]) else 1
    elif verb == "answered":
        return 0 if _tells_model(record, _conversation(record, o["session"], None)) else 1
    else:
        reason = unavailable(record, o["choice"], o["session"])
        if reason:
            _emit([("reason", reason)])
            return 1
    return 0


def _run_verb(verb, o):
    if verb == "publish":
        _emit(publish(o["pid"], o["repo"], o["ai"], o["child"], o["choice"], o["origin"], _flag(o["cloud_ready"]),
                      _flag(o["routed"], False), o["claude"] or "claude", o["model"], o["session"]).items())
    elif verb == "unpublish":
        unpublish(o["pid"])
    elif verb == "plan":
        planned = plan(o["choice"], o["pid"], o["session"], _flag(o["back"], False))
        _emit([(key, planned[key]) for key in ("ai", "choice", "mode", "strategy", "ready_timeout", "restores")]
              + [("arg", planned["args"]), ("env", planned["env"])])
    elif verb == "preflight":
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))  # unwinds through _run, which ends its child
        reason = preflight(o["pid"], o["choice"], o["id"], o["session"], o["claude"] or "claude", o["local_bin"])
        _emit([("reason", reason)] if reason else [("ok", True)])
        return 1 if reason else 0
    elif verb == "session":
        found = claude_session(o["child"])
        if not found:
            return 3
        _emit(found.items())
    elif verb == "strategy":
        write_strategy(o["pid"], o["value"])
    elif verb == "notice":
        print(write_notice(o["pid"], o["from"], o["to"], o["outcome"], o["reason"]))
    elif verb == "consume-notice":
        line = consume_notice(o["pid"])
        if line is None:
            return 3
        print(line)
    elif verb == "state":
        print(json.dumps(build_state(o["repo"]), sort_keys=True))
    else:
        return _launcher_verb(verb, o)
    return 0


def main(argv):
    options = _parse(argv)
    try:
        return _run_verb(options.pop("verb"), options)
    except Refused as exc:
        _emit([("reason", exc.code)])
        return 1
    except ValueError as exc:
        sys.stderr.write("hmd_session_switch: %s\n" % exc)
        return 2
    except BrokenPipeError:
        raise
    except OSError as exc:
        sys.stderr.write("hmd_session_switch: %s\n" % exc)
        return 1


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except BrokenPipeError:
        sys.exit(0)
    except KeyboardInterrupt:
        sys.exit(130)
