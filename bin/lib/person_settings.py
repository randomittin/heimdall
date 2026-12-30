#!/usr/bin/env python3
"""person_settings.py -- write a person's settings.json or cli-config.json without ever losing it.

A file that is not a JSON object this can read, is read-only or cannot be written is left byte for byte, and one line on stderr names it. Otherwise it is
replaced by one atomic rename, through a symlink (the link stays) and with the permissions it had. An absent or empty file is a fresh start, and a UTF-8
byte-order mark is read. bin/heimdall-statusline-register-agy imports it; run as a command it guards the vendored Cursor registrar, which may not be edited:

    person_settings.py cursor [--quiet] REGISTRAR [register|status|unregister] [--root DIR]

The registrar rewrites a file it cannot parse from nothing, so it only ever sees a copy of a file that was read as a JSON object, and what it writes is put
back only when the real file may be written. --quiet drops the registrar's own notices; the line about a file left alone is always printed.
"""
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile

NOT_AN_OBJECT = "is not a JSON object this can read"
READ_ONLY = "is read-only"
UNWRITABLE = "could not be written"
CURSOR_SKIPPED = {"register": "cursor statusline not registered", "status": "cursor statusline not registered", "unregister": "cursor statusline not removed"}


class Unusable(Exception):
    """The file has to stay as it is; str() says why."""


def refuse(what, path, why):
    sys.stderr.write("[heimdall] %s: %s %s, so it was left unchanged\n" % (what, path, why))


def read_text(path):
    """The text of `path` without a byte-order mark; None when it is not there."""
    try:
        with open(path, encoding="utf-8-sig", newline="") as handle:
            return handle.read()
    except FileNotFoundError:
        return None
    except (OSError, ValueError):
        raise Unusable(NOT_AN_OBJECT)


def parse(text):
    """The object in `text`; {} for an absent or empty file."""
    try:
        data = json.loads(text) if text and text.strip() else {}
    except (ValueError, RecursionError):
        raise Unusable(NOT_AN_OBJECT)
    if not isinstance(data, dict):
        raise Unusable(NOT_AN_OBJECT)
    return data


def load(path):
    return parse(read_text(path))


def writable(path):
    try:
        mode = os.stat(path).st_mode
    except FileNotFoundError:
        return True
    except OSError:
        return False
    return bool(mode & 0o222) and os.access(path, os.W_OK)


def move_over(temp, target):
    """Rename `temp` over `target`, giving it the permissions `target` had."""
    if os.path.exists(target):
        os.chmod(temp, stat.S_IMODE(os.stat(target).st_mode))
    os.replace(temp, target)


def save(path, data):
    """`path` := data as JSON."""
    if not writable(path):
        raise Unusable(READ_ONLY)
    target = os.path.realpath(path)
    folder = os.path.dirname(target) or "."
    temp = ""
    try:
        os.makedirs(folder, exist_ok=True)
        handle, temp = tempfile.mkstemp(dir=folder, prefix=".settings.", suffix=".tmp")
        with os.fdopen(handle, "w", encoding="utf-8") as out:
            json.dump(data, out, indent=2)
            out.write("\n")
        move_over(temp, target)
    except OSError:
        raise Unusable(UNWRITABLE)
    finally:
        if temp and os.path.exists(temp):
            os.unlink(temp)


def run_registrar(registrar, args, config):
    # The registrar is vendored and starts python from its current directory, so it runs from /, which is never an opened repository.
    return subprocess.run([os.path.abspath(registrar)] + args, cwd="/", env=dict(os.environ, HEIMDALL_CURSOR_CLI_CONFIG=config), stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, universal_newlines=True)


def guarded(registrar, args, verb, path):
    """The registrar's run against `path`, its edit applied only if the file could be read and may be written."""
    target = os.path.realpath(path)
    text = read_text(path)
    parse(text)
    if text is None:  # nothing to lose: the registrar creates it
        return run_registrar(registrar, args, target)
    try:
        work = tempfile.mkdtemp(prefix=".hmd-cli-config.", dir=os.path.dirname(target))
    except OSError:
        work = tempfile.mkdtemp(prefix="hmd-cli-config.")
    try:
        copy = os.path.join(work, "cli-config.json")
        with open(copy, "w", encoding="utf-8", newline="") as out:
            out.write(text)
        done = run_registrar(registrar, args, copy)
        changed = read_text(copy) != text
        if (changed or (verb == "status" and done.stdout.strip() == "would-register")) and not writable(target):
            raise Unusable(READ_ONLY)
        if changed:
            move_over(copy, target)
        return done
    except OSError:
        raise Unusable(UNWRITABLE)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def cursor(argv):
    quiet = argv[:1] == ["--quiet"]
    registrar, args = argv[quiet], argv[quiet + 1:]
    verb = next((arg for arg in args if arg in CURSOR_SKIPPED), "register")
    path = os.environ.get("HEIMDALL_CURSOR_CLI_CONFIG") or os.path.join(os.environ.get("HOME", ""), ".cursor", "cli-config.json")
    try:
        done = guarded(registrar, args, verb, path)
    except Unusable as exc:
        print("skipped")
        refuse(CURSOR_SKIPPED[verb], path, exc)
        return 1
    sys.stdout.write(done.stdout)
    if not quiet:
        sys.stderr.write(done.stderr)
    return done.returncode


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "cursor":
        sys.exit(cursor(sys.argv[2:]))
    sys.stderr.write(__doc__)
    sys.exit(2)
