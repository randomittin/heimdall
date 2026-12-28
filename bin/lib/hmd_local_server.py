#!/usr/bin/env python3
"""Start the local model server when nothing listens at base_url, load its models, and stop it again. Python 3.7+, stdlib only.

The server is local.json's "serve" command (argv, no shell), started only when base_url refuses the connection. It runs in a session of
its own with stdin closed and its output appended to $HEIMDALL_HOME/logs/local-server.log, so it outlives hmd and Ctrl-C in it, and its
environment holds none of the variables a local session strips. A lock file lets two hmd commands start one server. Nothing falls back
anywhere else: a server that does not come up fails the command, with the log.
"""
import contextlib
import fcntl
import json
import os
import re
import signal
import subprocess
import sys
import time

from hmd_local_llama import LocalError, ServerDown, config_path
from hmd_local_session import REMOVED

SERVER_TIMEOUT = 120  # seconds for a started server to answer
LOAD_TIMEOUT = 600  # seconds for one model to load
STOP_TIMEOUT = 10
POLL = 0.25
TAIL_LINES = 8
SPINNER = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"
_CONTROL = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]|[\x00-\x08\x0b-\x1f\x7f]")


def _home():
    return os.path.dirname(config_path())


def log_path():
    return os.path.join(_home(), "logs", "local-server.log")


def _record_path():
    return os.path.join(_home(), "local-server.json")


class Progress(object):
    """What is being waited for, on stderr: one line redrawn on a terminal, one plain line per step anywhere else."""

    def __init__(self, stream=None):
        self.stream = sys.stderr if stream is None else stream
        self.tty = self.stream.isatty()
        self.started = time.monotonic()
        self.current = None  # the step being waited for
        self.said = False  # whether any step was shown
        self._frame = 0

    def _write(self, text):
        self.stream.write(text)
        self.stream.flush()

    def _seconds(self):
        return int(time.monotonic() - self.started)

    def step(self, what):
        if what == self.current:
            return
        self.current, self.said = what, True
        if self.tty:
            self.tick()
        else:
            self._write("%s…\n" % what)

    def tick(self):
        if self.tty and self.current:
            self._frame += 1
            self._write("\r%s %s… %ds\x1b[K" % (SPINNER[self._frame % len(SPINNER)], self.current, self._seconds()))

    def clear(self):
        """Take the live line away, so that an ordinary message can be written."""
        if self.tty and self.current:
            self._write("\r\x1b[K")

    def say(self, line):
        self.clear()
        self._write("hmd local: %s\n" % line)

    def done(self, what):
        """The last line, only when a step was shown."""
        if self.current:
            self.clear()
            self._write("%s in %ds\n" % (what, self._seconds()))
            self.current = None

    def close(self):
        """End a live line that done() did not: what follows starts on a line of its own."""
        if self.tty and self.current:
            self._write("\n")
        self.current = None


def _process_start(pid):
    """When process `pid` started, as ps tells it; None when there is no such process (or only its corpse)."""
    try:
        found = subprocess.run(["ps", "-o", "state=,lstart=", "-p", str(pid)], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                               env={"PATH": os.environ.get("PATH", os.defpath), "LC_ALL": "C", "TZ": "UTC0"}, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return None
    fields = found.stdout.decode("utf-8", "replace").split()
    if len(fields) < 2 or fields[0].startswith("Z"):
        return None
    return " ".join(fields[1:])


def _read_record():
    """What was written about the server hmd started: its pid and start time among it. None when there is nothing usable."""
    try:
        with open(_record_path(), "r", encoding="utf-8") as handle:
            record = json.load(handle)
    except (OSError, ValueError):
        return None
    usable = isinstance(record, dict) and isinstance(record.get("pid"), int) and record["pid"] > 1
    return record if usable else None


def _write_record(record):
    temporary = "%s.%d" % (_record_path(), os.getpid())
    with os.fdopen(os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as stream:
        json.dump(record, stream)
    os.replace(temporary, _record_path())


def _forget():
    with contextlib.suppress(FileNotFoundError):
        os.remove(_record_path())


def _is_ours(record):
    """Whether the recorded pid is still the process hmd started: the start time has to match too, a pid alone gets reused."""
    return bool(record.get("started")) and _process_start(record["pid"]) == record["started"]


@contextlib.contextmanager
def _locked(progress):
    """Held by the one command that may start or stop the server; the others wait for it."""
    os.makedirs(_home(), exist_ok=True)
    handle = os.open(os.path.join(_home(), "local-server.lock"), os.O_RDWR | os.O_CREAT, 0o600)
    try:
        deadline = time.monotonic() + 2 * SERVER_TIMEOUT
        while True:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() > deadline:
                    raise LocalError("another hmd command still holds the lock on the model server after %d seconds" % (2 * SERVER_TIMEOUT))
                progress.step("waiting for another hmd to start the model server")
                progress.tick()
                time.sleep(POLL)
        yield
    finally:
        os.close(handle)


def _spawn(argv):
    """Run the serve command detached, its output appended to the log. Returns (process, size of the log before it)."""
    os.makedirs(os.path.dirname(log_path()), exist_ok=True)
    handle = os.open(log_path(), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    try:
        os.fchmod(handle, 0o600)
        offset = os.fstat(handle).st_size
        env = {name: value for name, value in os.environ.items() if name not in REMOVED and name != "ANTHROPIC_AUTH_TOKEN"}
        child = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=handle, stderr=handle, cwd=_home(), env=env, start_new_session=True)
    except (OSError, ValueError) as exc:
        raise LocalError("cannot start the serve command %r: %s" % (argv[0], exc))
    finally:
        os.close(handle)
    return child, offset


def _log_tail(offset):
    """The last lines written to the log after `offset`, without control characters."""
    try:
        with open(log_path(), "rb") as handle:
            handle.seek(max(offset, os.fstat(handle.fileno()).st_size - 4096))
            text = handle.read().decode("utf-8", "replace")
    except OSError:
        return ""
    lines = [_CONTROL.sub("", line) for line in text.splitlines()]
    return "".join("\n    " + line for line in [line for line in lines if line.strip()][-TAIL_LINES:])


def _failed(what, offset):
    return LocalError("%s. Nothing was sent anywhere else.\n  log: %s%s" % (what, log_path(), _log_tail(offset)))


def _end(child):
    """Stop a server this command started that never answered."""
    for number in (signal.SIGTERM, signal.SIGKILL):
        with contextlib.suppress(ProcessLookupError, PermissionError):
            os.killpg(child.pid, number)
        with contextlib.suppress(subprocess.TimeoutExpired):
            child.wait(timeout=5)
            return


def _problem(client):
    """None when the server answers, else why not."""
    try:
        client.models()
    except LocalError as exc:
        return exc.message
    return None


def _start(config, client, progress):
    """Bring the server up, under the lock: another command may have done it already, or its server may still be coming up."""
    with _locked(progress):
        if _problem(client) is None:
            return
        record = _read_record()
        progress.step("starting the model server")
        if record and record.get("base_url") == config["base_url"] and _is_ours(record):
            child, offset = None, record.get("offset", 0)
        else:
            child, offset = _spawn(config["serve"])
            record = {"pid": child.pid, "started": _process_start(child.pid), "base_url": config["base_url"], "offset": offset}
            _write_record(record)
        deadline = time.monotonic() + SERVER_TIMEOUT
        while _problem(client) is not None:
            if child is not None and child.poll() is not None:
                _forget()
                raise _failed("the model server exited with status %d before answering at %s" % (child.returncode, config["base_url"]), offset)
            if child is None and not _is_ours(record):
                _forget()
                raise _failed("the model server (pid %d) stopped before answering at %s" % (record["pid"], config["base_url"]), offset)
            if time.monotonic() > deadline:
                if child is None:
                    after = "`hmd local stop` stops the server hmd started earlier"
                else:
                    _end(child)
                    _forget()
                    after = "the server hmd had started was stopped"
                raise _failed("no answer from %s within %d seconds; %s" % (config["base_url"], SERVER_TIMEOUT, after), offset)
            progress.tick()
            time.sleep(POLL)


def connect(config, client, progress):
    """client.models(), starting the server first when base_url refuses the connection and local.json says how."""
    try:
        return client.models()
    except ServerDown as exc:
        if not exc.refused:
            raise
        if not config["serve"]:
            raise LocalError('%s\n  To have hmd start it, add "serve": ["/path/to/your/server-script"] to %s.' % (exc.message, config_path()))
    try:
        _start(config, client, progress)
    except OSError as exc:
        raise LocalError("cannot start the local model server: %s" % exc)
    return client.models()


def _load(client, model, progress):
    """Ask for `model` and wait until it is loaded: None, or why it is not."""
    refusal = None
    if client.states().get(model, {}).get("value") not in ("loading", "downloading", "loaded", "sleeping"):
        try:
            client.load(model)
        except LocalError as exc:
            refusal = exc.message  # another command may have asked first: the state tells
    deadline = time.monotonic() + LOAD_TIMEOUT
    while True:
        state = client.states().get(model)
        if state is None:
            return "the server no longer lists it"
        value = state.get("value")
        if value in ("loaded", "sleeping"):
            return None
        if state.get("failed"):
            return "the server says it failed (exit status %s; see %s)" % (state.get("exit_code"), log_path())
        if refusal and value not in ("loading", "downloading"):
            return refusal
        if time.monotonic() > deadline:
            return "still %s after %d seconds" % (value, LOAD_TIMEOUT)
        progress.tick()
        time.sleep(POLL)


def preload(config, client, progress):
    """Load the judge, fast and strong models that are not loaded, in that order. One that fails is named, and client.models() leaves
    it out from then on."""
    states, wanted = client.states(), []
    for role in ("judge", "fast", "strong"):
        model = config["roles"][role]
        if model not in wanted and states.get(model, {}).get("value") in ("unloaded", "downloaded", "downloading", "loading"):
            wanted.append(model)
    for number, model in enumerate(wanted, 1):
        progress.step("loading %s (%d/%d)" % (model, number, len(wanted)))
        problem = _load(client, model, progress)
        if problem:
            client.broken.add(model)
            progress.say("the model %r failed to load: %s" % (model, _CONTROL.sub("", problem)))


def ready(config, client, load=False, progress=None):
    """client.models() of a server that answers, started first if need be; with `load`, with its models loaded."""
    progress = progress or Progress()
    try:
        served = connect(config, client, progress)
        if load:
            preload(config, client, progress)
            served = client.models()
        if any(config["roles"][role] in served for role in ("fast", "strong")):
            progress.done("local models ready" if load else "model server ready")
        return served
    finally:
        progress.close()


def stop(say):
    """SIGTERM the server hmd started, after checking that the pid still is that process (its start time matches). An exit status."""
    progress = Progress()
    with _locked(progress):
        progress.close()  # ends the "waiting" line, when there was one
        record = _read_record()
        if record is None:
            say("hmd has no record of a model server it started; nothing was stopped")
            return 1
        pid, started = record["pid"], _process_start(record["pid"])
        if started is None:
            _forget()
            say("the model server hmd started (pid %d) is not running" % pid)
            return 0
        if started != record.get("started"):
            _forget()
            say("pid %d now belongs to another process (started %s, not %s); nothing was signalled" % (pid, started, record.get("started")))
            return 1
        try:
            with contextlib.suppress(ProcessLookupError):  # it can exit between the check and the signal
                if os.getpgid(pid) == pid:  # it leads the session hmd gave it: the whole server, not only its wrapper
                    os.killpg(pid, signal.SIGTERM)
                else:
                    os.kill(pid, signal.SIGTERM)
        except OSError as exc:
            say("cannot signal the model server (pid %d): %s" % (pid, exc))
            return 1
        deadline = time.monotonic() + STOP_TIMEOUT
        while _process_start(pid) == started:
            if time.monotonic() > deadline:
                say("sent SIGTERM to the model server (pid %d), which is still running" % pid)
                return 1
            time.sleep(POLL)
        _forget()
        say("stopped the model server (pid %d)" % pid)
        return 0
