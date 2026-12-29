#!/usr/bin/env python3
"""`hmd --reinstall`: a fresh copy of the plugin in ~/.heimdall that keeps what the person has there.

~/.heimdall is the plugin clone AND the person's state: consent records (app/, where a recorded `hmd app disconnect` lives), continue/ and handoff/ records, signing
keys, settings, ledgers. Removing it loses them, and a lost "off" reads as the default (on). So nothing is removed until a new install holds all of it:
  1. the installer is downloaded first: a failed download changes nothing;
  2. the old install is renamed aside, in the same directory;
  3. the installer builds a new one, deciding the install profile from the old record;
  4. everything the old one held that is not part of the program is COPIED into the new one;
  5. only then is the old one removed.
A failure or an interruption after step 2 removes the half-made install and renames the old one back. Caches that are rebuilt on the next run are not carried."""
import os
import shutil
import signal
import subprocess
import sys
import tempfile

INSTALLER_URL = "https://raw.githubusercontent.com/randomittin/heimdall/main/install.sh"
# Rebuilt on the next run, and a stale one is a reason to reinstall.
CACHES = frozenset((".python3-path", ".last-update-check", "update-check.json", ".gate-in-flight", ".sigil-cache", "vis-cache", "read-dedup", "__pycache__"))
SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)


class Interrupted(BaseException):
    """A signal asked this run to stop: not an Exception, so nothing on the way out mistakes it for an ordinary failure."""


def interrupted(signum, _frame):
    raise Interrupted("interrupted by signal %d" % signum)


def tracked(tree):
    """The paths git tracks in `tree`, or an empty set when it cannot say -- then nothing counts as the program and everything is carried."""
    dot = os.path.join(tree, ".git")
    if not os.path.isdir(dot):
        return frozenset()
    env = {name: value for name, value in os.environ.items() if not name.startswith("GIT_")}
    try:
        out = subprocess.run(["git", "--git-dir=" + dot, "--work-tree=" + tree, "ls-files", "-z"], env=env, check=True, capture_output=True).stdout
    except (OSError, subprocess.CalledProcessError):
        return frozenset()
    return frozenset(os.fsdecode(path) for path in out.split(b"\0") if path)


def directories_of(paths):
    found = set()
    for path in paths:
        while "/" in path:
            path = path.rsplit("/", 1)[0]
            found.add(path)
    return found


def carry(old, new, program, program_dirs, rel=""):
    """Copy into `new` everything under `old`/`rel` that is not in `program`; the old file wins over one the installer just wrote. A directory the program does not
    own keeps the mode it had (the stores refuse a loosened one). Raises when something cannot be put where it was."""
    with os.scandir(os.path.join(old, rel)) as entries:
        for entry in sorted(entries, key=lambda item: item.name):
            path = rel + "/" + entry.name if rel else entry.name
            if path == ".git" or entry.name in CACHES:
                continue
            target = os.path.join(new, path)
            if entry.is_dir(follow_symlinks=False):
                if not os.path.isdir(target):
                    os.mkdir(target)  # raises when a file holds the name
                carry(old, new, program, program_dirs, path)
                if path not in program_dirs:
                    shutil.copystat(entry.path, target)
                continue
            if path in program or not (entry.is_symlink() or entry.is_file(follow_symlinks=False)):
                continue  # the new release's own file, or a socket or pipe: nothing to keep
            if os.path.isdir(target):
                raise IsADirectoryError(21, "the new install has a directory where you keep a file", target)
            if entry.is_symlink():
                if os.path.lexists(target):
                    os.remove(target)
                os.symlink(os.readlink(entry.path), target)
            else:
                shutil.copy2(entry.path, target)


def download(script):
    try:
        done = subprocess.run(["curl", "-fsSL", "-o", script, INSTALLER_URL], stdin=subprocess.DEVNULL)
    except OSError:
        return False
    return done.returncode == 0 and os.path.isfile(script) and os.path.getsize(script) > 0


def profile_seed(box, old, home):
    """A runtime home for the installer to decide the profile from: the old record, or the mark that makes it `full` (no record reads as full). None when there was no
    install, or when HEIMDALL_HOME names another directory: the record there is left alone and the installer reads it."""
    named = os.environ.get("HEIMDALL_HOME")
    if old is None or (named and os.path.abspath(named) != home):
        return None
    seed = os.path.join(box, "seed")
    os.mkdir(seed)
    record = os.path.join(old, "profile.json")
    if os.path.isfile(record):
        shutil.copy2(record, seed)
    else:
        open(os.path.join(seed, "setup-done"), "w").close()
    return seed


def install(script, seed):
    env = dict(os.environ)
    if seed:
        env["HEIMDALL_HOME"] = seed
    with open(script, "rb") as source:  # on stdin, as `curl | bash` runs it: the installer asks nothing
        return subprocess.run(["bash"], stdin=source, env=env).returncode


def installed(home):
    return os.path.isfile(os.path.join(home, "bin", "heimdall")) and os.path.isfile(os.path.join(home, ".claude-plugin", "plugin.json"))


def put_back(home, old):
    """The previous install at `home` again, whatever the installer left there."""
    if old is None or not os.path.lexists(old):
        return
    if os.path.islink(home) or os.path.isfile(home):
        os.remove(home)
    elif os.path.isdir(home):
        shutil.rmtree(home)
    os.rename(old, home)


def reinstall(home):
    parent = os.path.dirname(home)
    os.chdir(parent)  # the caller may stand inside the install
    box = tempfile.mkdtemp(prefix=".heimdall.reinstall.", dir=parent)
    old = None
    for signum in SIGNALS:
        signal.signal(signum, interrupted)
    try:
        script = os.path.join(box, "install.sh")
        if not download(script):
            raise OSError("could not download the installer")
        if os.path.lexists(home):
            old = os.path.join(box, "previous")
            os.rename(home, old)
        status = install(script, profile_seed(box, old, home))
        if status != 0 or not installed(home):
            raise OSError("the installer did not finish (exit %d)" % status)
        if old:
            program = tracked(old) | tracked(home)
            mask = os.umask(0o077)  # a key is never readable by others, not even between its copy and its mode
            try:
                carry(old, home, program, directories_of(program))
            finally:
                os.umask(mask)
    except BaseException as error:  # anything at all, an interruption included, must end with the previous install in place
        for signum in SIGNALS:
            signal.signal(signum, signal.SIG_IGN)
        try:
            put_back(home, old)
        except OSError as again:
            print("hmd --reinstall: %s, and the previous install could not be put back (%s).\n  It is complete at %s: move it to %s." % (error, again, old, home),
                  file=sys.stderr)
            return 1
        shutil.rmtree(box, ignore_errors=True)
        print("hmd --reinstall: %s. Your previous install is as it was; nothing was lost." % error, file=sys.stderr)
        return 1
    shutil.rmtree(box, ignore_errors=True)
    print("hmd --reinstall: done. Your records, settings and keys were carried into the new install.")
    return 0


def main():
    home = os.path.join(os.path.expanduser("~"), ".heimdall")
    if not os.path.isabs(home):
        print("hmd --reinstall: HOME is not an absolute path; nothing was changed.", file=sys.stderr)
        return 1
    return reinstall(home)


if __name__ == "__main__":
    sys.exit(main())
