"""The status line's state file, one per project: the id of an important plugin that is still missing.

hmd's suggester writes it, the status line (bin/heimdall-face) reads it and computes nothing:
$HEIMDALL_HOME/plugin-segment.d/<the project's real path with % for />, holding one id or nothing; a local session's are in
plugin-segment-local.d beside it. bin/heimdall-plugin-suggest builds the same names in bash, so keep the two together."""
import contextlib
import os
import re
import stat

DIR_NAMES = ("plugin-segment.d", "plugin-segment-local.d")  # cloud, local: neither is shown what the other noted
ID_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}")
NAME_BYTES = 200  # a file name holds 255: the end of a long path is kept
MAX_PARENTS = 8
LOCAL_VARS = ("HMD_LOCAL_SESSION_URL", "HMD_LOCAL_SESSION_SETTINGS")  # there at all counts, even emptied


def local_marks(environ=os.environ):
    """The variables that say a session's models run on this machine. bin/heimdall-plugin-suggest reads the same ones."""
    return any(name in environ for name in LOCAL_VARS) or environ.get("HMD_BACKEND", "").strip().lower() == "local"


def directory(local=None):
    """This session's folder of state files, or the one asked for."""
    home = os.environ.get("HEIMDALL_HOME") or os.path.expanduser("~/.heimdall")
    return os.path.join(home, DIR_NAMES[local_marks() if local is None else local])


def path_for(project):
    name = os.fsencode(os.path.realpath(project).replace(os.sep, "%"))[-NAME_BYTES:]
    return os.path.join(directory(), os.fsdecode(name))


def _first_word(path):
    if not stat.S_ISREG(os.stat(path).st_mode):  # a pipe in its place would stall the status line
        raise OSError("not a file: %s" % path)
    with open(path, encoding="utf-8", errors="replace") as handle:
        return handle.read(80).strip()


def write(project, ident):
    """Note what `project` is missing ('' for nothing). The time of the file says how fresh the look is."""
    with contextlib.suppress(OSError):
        os.makedirs(directory(), mode=0o700, exist_ok=True)
        if os.path.exists(path_for(project)) and not os.path.isfile(path_for(project)):
            return
        with open(path_for(project), "w", encoding="utf-8") as out:
            out.write(ident + "\n" if ident else "")
        os.utime(path_for(project))


def read(project):
    """The id to show for `project` (or for a folder above it), or ''."""
    here = os.path.realpath(project)
    for _ in range(MAX_PARENTS):
        try:
            text = _first_word(path_for(here))
        except OSError:
            up = os.path.dirname(here)
            if up == here:
                break
            here = up
            continue
        return text if ID_RE.fullmatch(text) else ""
    return ""


def clear(ident=None):
    """Stop showing `ident` anywhere, or everything when no id is given."""
    for where in (directory(False), directory(True)):
        try:
            names = os.listdir(where)
        except OSError:
            continue
        for name in names:
            path = os.path.join(where, name)
            with contextlib.suppress(OSError):
                if ident is None or _first_word(path) == ident:
                    os.unlink(path)
