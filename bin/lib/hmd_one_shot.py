#!/usr/bin/env python3
"""hmd_one_shot.py -- what ran this hook: a one-shot `claude -p`, a claude that can take another turn, or something else.

A one-shot (print mode, one prompt) prints what every turn says at the end, so a hook that takes one more turn, or pops a queued
phone message into it, changes the person's answer. Read from the claude process itself -- its real argument list, never a
flattened `ps` line, and its own session record -- not from CLAUDE_CODE_ENTRYPOINT: a session started from inside a headless one
inherits that. The record only rules out a background session. Its kind "interactive" is no sign of a session that can go on:
while that was honoured, a real `claude -p` 2.1.358 run was still taken for one.

verdict(pid of the shell that ran the hook):
  ONE_SHOT  certain: -p/--print is an option of that claude, with no streaming input and no --bg, and its record does not say bg.
  TURNS     a claude that can take a turn, and everything that cannot be told (arguments unreadable, any failure): deliver.
  OTHER     a program that is not claude ran the hook (agy's adapter, a script): the caller keeps its own rule.
CLI: `python3 hmd_one_shot.py <pid>` exits 0 for ONE_SHOT, 1 otherwise.
"""
import ctypes
import json
import os
import sys

ONE_SHOT, TURNS, OTHER = "one-shot", "turns", "other"
SHELLS = frozenset(("sh", "bash", "zsh", "dash"))
MAX_HOPS = 4                # the hook's own shell layers, then claude
MAX_ARGS_BYTES = 1 << 20    # macOS ARG_MAX
RECORD_CAP = 65536


def argv_of(pid):
    """The argument list `pid` was started with, or None when it cannot be read."""
    if pid <= 1:
        return None
    if sys.platform == "darwin":
        # sysctl CTL_KERN / KERN_PROCARGS2: int argc, the executable's path, NUL padding, then each argument NUL-terminated.
        buf = ctypes.create_string_buffer(MAX_ARGS_BYTES)
        size = ctypes.c_size_t(MAX_ARGS_BYTES)
        if ctypes.CDLL(None).sysctl((ctypes.c_int * 3)(1, 49, pid), 3, buf, ctypes.byref(size), None, 0) != 0:
            return None
        raw = buf.raw[:size.value]
        argc = int.from_bytes(raw[:4], sys.byteorder)
        args = raw[raw.index(b"\0", 4):].lstrip(b"\0").split(b"\0")[:argc]
        return [os.fsdecode(a) for a in args] if args and len(args) == argc else None
    try:
        with open("/proc/%d/cmdline" % pid, "rb") as handle:
            raw = handle.read(MAX_ARGS_BYTES)
    except OSError:
        return None
    return [os.fsdecode(a) for a in raw.split(b"\0")[:-1]] or None


def _is_claude(argv):
    base = os.path.basename(argv[0])
    if base in ("claude", "claude.exe") or "/claude/versions/" in argv[0]:
        return True
    return base in ("node", "bun") and len(argv) > 1 and (os.path.basename(argv[1]) == "claude" or "claude-code" in argv[1])


def _hook_shell(argv):
    """The `sh -c` a hook command runs in: the only layer stepped over on the way up to claude."""
    return os.path.basename(argv[0]) in SHELLS and any(a.startswith("-") and not a.startswith("--") and "c" in a for a in argv[1:3])


def _print_mode(args):
    if "--" in args:
        args = args[:args.index("--")]      # what follows is text, never an option
    if not ("-p" in args or "--print" in args) or "--bg" in args or "--background" in args:
        return False
    return "--input-format=stream-json" not in args and ("--input-format", "stream-json") not in zip(args, args[1:])


def _record_says_background(pid):
    base = os.environ.get("HMD_CLAUDE_SESSIONS_DIR") or os.path.join(
        os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude"), "sessions")
    try:
        with open(os.path.join(base, "%d.json" % pid), "rb") as handle:
            record = json.loads(handle.read(RECORD_CAP))
        return record["pid"] == pid and record["kind"] == "bg"
    except (OSError, ValueError, KeyError, TypeError):
        return False


def _parent(pid):
    """The parent of `pid`, asked of the kernel and not of ps: /bin/ps is setuid, which a sandbox refuses to run."""
    if sys.platform == "darwin":
        # libproc PROC_PIDTBSDINFO (3): struct proc_bsdinfo opens flags, status, xstatus, pid, ppid, each a uint32.
        info = (ctypes.c_uint32 * 64)()
        if ctypes.CDLL(None).proc_pidinfo(pid, 3, ctypes.c_uint64(0), info, ctypes.sizeof(info)) <= 0:
            raise OSError("cannot ask about pid %d" % pid)
        return info[4]
    with open("/proc/%d/stat" % pid, "rb") as handle:
        return int(handle.read().rsplit(b")", 1)[1].split()[1])


def verdict(pid):
    try:
        for _ in range(MAX_HOPS):
            argv = argv_of(pid)
            if argv is None:
                break
            if _is_claude(argv):
                return ONE_SHOT if _print_mode(argv[1:]) and not _record_says_background(pid) else TURNS
            if not _hook_shell(argv):
                return OTHER
            pid = _parent(pid)
    except Exception:   # whatever went wrong, it is not certainty
        return TURNS
    return TURNS


if __name__ == "__main__":
    sys.exit(0 if len(sys.argv) == 2 and sys.argv[1].isdigit() and verdict(int(sys.argv[1])) == ONE_SHOT else 1)
