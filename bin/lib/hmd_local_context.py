#!/usr/bin/env python3
"""Is a model call made for a repo, outside any session, to stay on this machine? Python 3.7+, stdlib only.

The phone companion's processes (ui, relay client, dashboard producer loop) outlive sessions and may have been started by none, so their
environment alone does not say. A local session therefore leaves a mark while it runs: $HEIMDALL_HOME/local-sessions/<pid>, holding the
directory it works in. hmd_local_session writes it; dashboard_producers.run_model reads it through why_local.
"""
import json
import os
from importlib.util import module_from_spec, spec_from_file_location

MARKS = "local-sessions"
SETTINGS_MAX_BYTES = 1024 * 1024
UNREADABLE = "?"  # a repo's settings file that is there but says nothing that can be read


def _home(home=None):
    return home or os.environ.get("HEIMDALL_HOME") or os.path.join(os.path.expanduser("~"), ".heimdall")


def _read(path):
    try:
        with open(path) as stream:
            return stream.read(4096).strip()
    except (OSError, UnicodeError):
        return ""


def mark(home=None):
    """Record this process as a local session working in the current directory; the path to remove when it ends, None when it could
    not be written."""
    directory = os.path.join(_home(home), MARKS)
    path = os.path.join(directory, "%d" % os.getpid())
    try:
        os.makedirs(directory, mode=0o700, exist_ok=True)
        with open(path, "w") as stream:
            stream.write(os.path.realpath(os.getcwd()))
    except OSError:
        return None
    return path


def _running(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except OSError:
        return True
    return True


def live_session(root, home=None):
    """True when a local session that is still running works in `root` or below it, or when that cannot be told."""
    directory = os.path.join(_home(home), MARKS)
    try:
        names = os.listdir(directory)
    except FileNotFoundError:
        return False
    except OSError:
        return True
    top = os.path.realpath(root)
    for name in names:
        if not name.isdigit() or not _running(int(name)):
            continue
        where = _read(os.path.join(directory, name))
        if where == top or where.startswith(top + os.sep):
            return True
    return False


def _repo_choice(root):
    """What `root`'s .planning/settings.json selects: "" when it selects nothing or is not there, UNREADABLE when it is there but
    cannot be read or parsed (or is larger than SETTINGS_MAX_BYTES)."""
    try:
        with open(os.path.join(root, ".planning", "settings.json"), "rb") as stream:
            data = stream.read(SETTINGS_MAX_BYTES + 1)
        if len(data) > SETTINGS_MAX_BYTES:
            return UNREADABLE
        settings = json.loads(data.decode("utf-8-sig"))
    except (FileNotFoundError, NotADirectoryError):
        return ""
    except (OSError, ValueError, RecursionError):
        return UNREADABLE  # it may say local
    try:
        picked = settings["ai_backend"]["selected"]
    except (KeyError, TypeError):
        return ""
    return picked if isinstance(picked, str) else ""


def _trusted(root):
    """Has the person said yes to `root`'s own files (hmd_repo_trust.py, loaded by path like this module)? When that cannot be told: no."""
    try:
        spec = spec_from_file_location("hmd_repo_trust", os.path.join(os.path.dirname(os.path.abspath(__file__)), "hmd_repo_trust.py"))
        trust = module_from_spec(spec)
        spec.loader.exec_module(trust)
        return trust.answer(root)[0]
    except Exception:
        return False


def saved_backend(root, home=None):
    """The backend saved for `root`, else for this machine, as bin/heimdall's _hmd_saved_backend reads them; "" when none is, UNREADABLE
    when the repo's file cannot say. In a repo that is not trusted the file cannot replace the machine's choice, except by `local`."""
    picked = _repo_choice(root)
    own = _read(os.path.join(_home(home), "ai-backend"))
    if not picked or picked == "none":
        return own
    return picked if picked in ("local", UNREADABLE, own) or _trusted(root) else own


def why_local(root, home=None, env=None):
    """Why a model call for `root` must be answered by the local models; None when it need not be."""
    env = os.environ if env is None else env
    if env.get("HMD_LOCAL_SESSION_URL"):
        return "asked from inside a local session"
    backend = env.get("HMD_BACKEND") or saved_backend(root, home)
    if backend == "local":
        return "local is the backend"
    if backend == UNREADABLE:
        return ".planning/settings.json cannot be read or parsed: taken as local"
    if live_session(root, home):
        return "a local session is running in this repo"
    return None
