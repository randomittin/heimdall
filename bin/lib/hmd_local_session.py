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
import tempfile

from hmd_local_gateway import Gateway

# Removed from the environment; blanked (or turned off) in --settings, where they cannot be removed.
REMOVED = {"ANTHROPIC_API_KEY": "", "ANTHROPIC_CUSTOM_HEADERS": "", "CLAUDE_CODE_OAUTH_TOKEN": "",
           "CLAUDE_CODE_USE_BEDROCK": "0", "CLAUDE_CODE_USE_VERTEX": "0", "CLAUDE_CODE_USE_FOUNDRY": "0"}
LOOPBACK = "127.0.0.1,localhost,::1"


def routing(url, token, base):
    """What must be true of every model call in the session."""
    values = {
        "ANTHROPIC_BASE_URL": url,
        "ANTHROPIC_AUTH_TOKEN": token,
        "HMD_LOCAL_SESSION_URL": url,
        "HMD_HEADROOM_DISABLE": "1",
        "HEIMDALL_WRAP_SHIM_ACTIVE": "local",
    }
    for name in ("NO_PROXY", "no_proxy"):
        values[name] = ",".join(part for part in (base.get(name), LOOPBACK) if part)
    return values


def child_env(url, token, base):
    env = {name: value for name, value in base.items() if name not in REMOVED}
    env.update(routing(url, token, base))
    env.setdefault("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1")
    env.setdefault("API_TIMEOUT_MS", "1800000")
    return env


def with_settings(command, path):
    """command with --settings put last (before any `--`), so no earlier --settings overrides it."""
    end = command.index("--") if "--" in command[1:] else len(command)
    return command[:end] + ["--settings", path] + command[end:]


def _write_settings(directory, url, token, base):
    path = os.path.join(directory, "settings.json")
    values = dict(REMOVED)
    values.update(routing(url, token, base))
    handle = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(handle, "w") as stream:
        json.dump({"env": values}, stream)
    return path


def _outlive(signum, frame):
    """Ctrl-C reaches claude from the terminal; the gateway has to outlive it."""
    return None


def run(engine, command):
    """Run command against a fresh gateway and return its exit status (128+N when signal N ended it)."""
    gateway = Gateway(engine)
    gateway.start()
    directory = tempfile.mkdtemp(prefix="hmd-local-")
    previous = {signal.SIGINT: signal.signal(signal.SIGINT, _outlive)}
    try:
        base = dict(os.environ)
        settings = _write_settings(directory, gateway.url, gateway.token, base)
        child = subprocess.Popen(with_settings(command, settings), env=child_env(gateway.url, gateway.token, base))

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
    return status if status >= 0 else 128 - status
