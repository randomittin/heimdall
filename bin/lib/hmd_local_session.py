#!/usr/bin/env python3
"""Run claude against a gateway that lives as long as claude does. Python 3.7+, stdlib only.

Every routing and credential variable that could send a model call elsewhere is replaced, in the child's environment and again in a
--settings file, because an `env` block in the user's settings.json overrides the environment (headroom mounts one).
"""
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile

import hmd_local_context
import hmd_local_prompt
from hmd_local_gateway import Gateway

# Removed from the environment; blanked (or turned off) in --settings, where they cannot be removed.
REMOVED = {"ANTHROPIC_API_KEY": "", "ANTHROPIC_CUSTOM_HEADERS": "", "CLAUDE_CODE_OAUTH_TOKEN": "",
           "ANTHROPIC_UNIX_SOCKET": "", "CLAUDE_CODE_API_BASE_URL": "",
           "CLAUDE_CODE_USE_BEDROCK": "0", "CLAUDE_CODE_USE_VERTEX": "0", "CLAUDE_CODE_USE_FOUNDRY": "0",
           "CLAUDE_CODE_USE_ANTHROPIC_AWS": "0", "CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD": "0", "CLAUDE_CODE_USE_MANTLE": "0",
           "CLAUDE_CODE_USE_GATEWAY": "0", "CLAUDE_CODE_USE_GATEWAY_AUTH": "0"}
LOOPBACK = "127.0.0.1,localhost,::1"
# The plugin copy this session runs. Claude Code gives hooks CLAUDE_PLUGIN_ROOT but not tool shells, so "${CLAUDE_PLUGIN_ROOT:-$HOME/.heimdall}"
# typed there loaded the installed hmd, which can be older and know nothing of a local session: its gate helper sends the session to Anthropic.
PLUGIN_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.realpath(__file__))))
# Claude Code takes a claude-* model's own window (up to 1M) for granted and would compact long after a local model is full. It compacts
# at CLAUDE_CODE_AUTO_COMPACT_WINDOW instead, which it raises to 100000 when lower. The reserve is room for the answer.
MIN_COMPACT_WINDOW = 100000
ANSWER_RESERVE = 31072


def compact_window(context):
    """The auto-compact window for a model holding `context` tokens; None when unknown or too small for one."""
    if not context or context - ANSWER_RESERVE < MIN_COMPACT_WINDOW:
        return None
    return context - ANSWER_RESERVE


def routing(url, token, base, context=None):
    """What must be true of every model call in the session. `context`: the tokens its largest model holds."""
    values = {
        "ANTHROPIC_BASE_URL": url,
        "ANTHROPIC_AUTH_TOKEN": token,
        "HMD_LOCAL_SESSION_URL": url,
        "HMD_HEADROOM_DISABLE": "1",
        "HEIMDALL_WRAP_SHIM_ACTIVE": "local",
    }
    for name in ("NO_PROXY", "no_proxy"):
        values[name] = ",".join(part for part in (base.get(name), LOOPBACK) if part)
    window = compact_window(context)
    if window:
        values["CLAUDE_CODE_AUTO_COMPACT_WINDOW"] = str(window)
    return values


def child_env(url, token, base, context=None):
    env = {name: value for name, value in base.items() if name not in REMOVED}
    env.update(routing(url, token, base, context))
    env["CLAUDE_PLUGIN_ROOT"] = PLUGIN_ROOT
    env.setdefault("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1")
    env.setdefault("API_TIMEOUT_MS", "1800000")
    return env


def with_settings(command, path):
    """command with --settings put last (before any `--`), so no earlier --settings overrides it."""
    end = command.index("--") if "--" in command[1:] else len(command)
    return command[:end] + ["--settings", path] + command[end:]


def _write_settings(directory, url, token, base, context, more):
    path = os.path.join(directory, "settings.json")
    values = dict(REMOVED)
    values.update(routing(url, token, base, context))
    values["HMD_LOCAL_SESSION_SETTINGS"] = path
    handle = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(handle, "w") as stream:
        json.dump(dict(more, env=values), stream)
    return path


def _outlive(signum, frame):
    """Ctrl-C reaches claude from the terminal; the gateway has to outlive it."""
    return None


def run(engine, command, context=None, lean=None):
    """Run command against a fresh gateway (`context`: see routing) and return its exit status (128+N when signal N ended it). `lean`: the
    options of hmd_local_prompt.lean when the session gets that prompt; None leaves the command as it is."""
    gateway = Gateway(engine)
    gateway.start()
    directory = tempfile.mkdtemp(prefix="hmd-local-")
    previous = {signal.SIGINT: signal.signal(signal.SIGINT, _outlive)}
    mark = hmd_local_context.mark()  # tells the phone companion's processes that this repo is local right now
    if mark is None:
        sys.stderr.write("hmd local: this session could not be recorded under HEIMDALL_HOME: a phone paired outside it is not told "
                         "that it is local\n")
    try:
        base = dict(os.environ)
        more = {}
        if lean is not None:
            command, more = hmd_local_prompt.lean(command, directory, PLUGIN_ROOT, **lean)
        settings = _write_settings(directory, gateway.url, gateway.token, base, context, more)
        env = child_env(gateway.url, gateway.token, base, context)
        env["HMD_LOCAL_SESSION_SETTINGS"] = settings  # a nested launch hands claude the same file
        child = subprocess.Popen(with_settings(command, settings), env=env)

        def forward(signum, frame):
            child.send_signal(signum)

        for signum in (signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT):
            previous[signum] = signal.signal(signum, forward)
        status = child.wait()
    finally:
        for signum, handler in previous.items():
            signal.signal(signum, handler)
        gateway.stop()
        shutil.rmtree(directory, ignore_errors=True)
        if mark and os.path.exists(mark):
            os.unlink(mark)
    return status if status >= 0 else 128 - status
