#!/usr/bin/env python3
"""hmd_pair_optin.py -- the per-repo record of the choice to pair by code here (stdlib only).

WHY. Pairing by code sends the laptop's `gh auth token` to the relay (one GET /user there). It is ON for every repo: a session start opens the
repo's pair window and registers its code with no `hmd app connect` first (bin/heimdall-app, _pw_start). This record is how one repo says no, and
how it says yes again: `hmd app disconnect` and `hmd app connect --no-code` write it as off, `hmd app connect` writes it as on, and a session's
start or end never writes it. No record is the default, which is on -- in the operator's own home (below). (Until 2026-10-20 this was an opt-in:
no record meant no window, and the file is still called pair-optin.)

WHERE. $HEIMDALL_HOME/app/pair-optin/<sha256(canonical_dir(repo))[:16]>.json (HEIMDALL_HOME, else ~/.heimdall -- hmd_relay_approval.home(), the one
definition the relay-approval store uses too: an absolute path either way, since a relative one means whatever directory the process runs in, which for
a session start is the repository): {"v":1,"repo":"<that path>","state":"on"|"off","connected_at":N | "off_at":N}, 0600, written and read through
bin/lib/hmd_private_state.py (no link followed; a file of this user's with no group or other permission bits, or it is not believed). A record from
before "state" existed has none and means on. Never inside the repo: a repository controls everything under it, and could plant a record there to
switch its user's choice, which is exactly what this refuses.

A CHOICE IS ABOUT A DIRECTORY, NOT A SPELLING OF ITS PATH. A case-insensitive volume (APFS, macOS's default) opens one checkout under any letter case and
realpath keeps the case that was typed, so a record looked up by hashing the path alone is missed under another spelling, and the off switch with it. A
record is therefore named by the path as it is on disk (canonical_dir), and since released versions named it by the spelling they were run with, every
record of a store is asked which directory it names, by device and inode: any off among a directory's records wins, `set` removes the others and `clear`
removes them all. A record that cannot be believed is off under the directory's own two names (as asked and as on disk); under any other spelling it
cannot be attributed to a directory and says nothing.

A CHOICE IS FOR A REPOSITORY, SUBFOLDERS INCLUDED. A session is started wherever the person opens it, often a folder of the checkout, so the choice asked about a
directory is read from it and from each directory above it up to the root of its git work tree (chain): any off among them wins. A disconnect or a connect run from a
subfolder is the repository's too: it is recorded at that root, and a connect also removes what was recorded on the way up, which would veto it. A nested repository
is its own, and outside every work tree a choice is about the one directory.

AND FOR ALL OF ITS WORK TREES, WHATEVER THE LAYOUT (repository). A disconnect in one is recorded for it and for the place that stands for the repository: the main checkout, or
the git directory itself where that is in none (a bare repository with worktrees, `git clone --separate-git-dir`, a submodule). That off is read in every work tree. A connect
removes it only from a work tree that is the repository's beyond doubt, one that git lists there or that holds the git directory: what is under a directory can claim any
repository. Where git lists nothing (the work tree that `--separate-git-dir` or a submodule made), a connect counts for that work tree alone, until a later disconnect. A work
tree with nothing recorded for it or for that place goes by the latest choice recorded for another one (_latest), since released versions recorded a disconnect for one worktree
alone: an off there is off here, an on is the default.

WHICH HOME IS BELIEVED. A no is only as good as the place it is read from, and a repository names that place: it sets the environment of the session it
is opened in (`.claude/settings.json` "env", `.envrc`), HEIMDALL_HOME and HOME included, and hmd's own interpreter cache (bin/lib/hmd-python.sh) makes an
empty directory of any path it can. A repo that named a directory with no record in it would find no record, no record is the default, and the default is
on -- the operator's `hmd app disconnect` forgotten, the token sent, nothing said. So:
  * the operator's OWN home is <pw_dir>/.heimdall, with pw_dir from the account database (pwd.getpwuid(os.getuid())) and never from $HOME. It is ALWAYS
    read, whatever HEIMDALL_HOME says, and an `off` in either store wins. SEAM (below) adds a store to read; it never replaces this one.
  * the default, on, belongs to the own home alone: HEIMDALL_HOME unset or naming that directory, judged by device and inode (not by how a path is
    spelled). Any other home holds a choice only if it holds a record: with none, the repo is OFF, never the default. So a repository can point
    HEIMDALL_HOME (or HOME) away to switch pairing off for its own sessions, never to switch it on and never to lose the operator's off. An operator who
    keeps HEIMDALL_HOME elsewhere on purpose is on for a repo once `hmd app connect` recorded it there.
  * a home is read at all only if it can be believed: an absolute path to a directory that exists and can be searched, reached through no link and no
    directory of another account's, that is not inside the repo asked about and not inside ANY git work tree (hmd_relay_approval.in_a_repo, the judge of
    the relay-approval store: by file identity, on the directory that was opened, never by how a path is spelled). The one exception is its too: the own home
    that is the install's own git clone, as install.sh leaves it (see that module). Anything else is OFF. The store itself
    (app/pair-optin) may be missing -- nothing was ever recorded -- and the home that would hold it is judged all the same.
  * `set` and `off` record in HEIMDALL_HOME AND in the own home: an off that only reached a home an environment named is lost the day that environment
    changes, and an on has to replace the off the own home keeps or `hmd app connect` could never turn pairing back on. Each write is judged as above (a home
    that cannot be believed is refused and nothing is created in it). A write that fails makes the command exit 1 with one line on stderr naming the place;
    for an off the other write is still tried, for an on it is not (an on is not mirrored where the one it mirrors was refused).
  * a test must not read or write the real home, so SEAM (HMD_TEST_CANONICAL_HOME) names a directory that is read in addition to it, and that `set` and `off`
    write instead of it: honoured only for a directory that carries SEAM_MARKER -- a regular file of this user's with no group or other permission bits,
    which a repository cannot make outside its own tree -- and that is in no git work tree. An environment can name any directory, but not one that has such
    a file in it, and an off in the real home wins even then.

A CHOICE THAT CANNOT BE READ IS NOT GUESSED AT. A record that is there but cannot be believed (loose permissions, not ours, malformed, naming another
path, a state nobody knows) is off, and so is a machine with no place to keep the choice (no HEIMDALL_HOME and no HOME, or a relative one): no token goes
out against a "no" that could not be read. Only a repo with no record at all, in the operator's own home, gets the default.

CLI (exit 0 done / yes, 1 no or refused -- the reason on stderr for a refusal, 2 usage):
    python3 hmd_pair_optin.py set   --repo DIR   # on: what `hmd app connect` records
    python3 hmd_pair_optin.py off   --repo DIR   # off: what `hmd app disconnect` and `connect --no-code` record
    python3 hmd_pair_optin.py clear --repo DIR   # forget the choice: back to the default (on, in the operator's own home)
    python3 hmd_pair_optin.py state --repo DIR   # prints on, off or default (nothing recorded, in the operator's own home)
    python3 hmd_pair_optin.py check --repo DIR   # exit 0 unless the repo is off: the pair window may offer a code here
"""
import argparse
import contextlib
import hashlib
import json
import os
import stat
import sys
import time
from collections import namedtuple
from importlib.util import module_from_spec, spec_from_file_location

REL = "app/pair-optin"
VERSION = 1
ON, OFF, DEFAULT = "on", "off", "default"
NOTHING, UNBELIEVED = "nothing", "unbelieved"  # what ONE store says besides on and off: a home that can be believed holds no record for the repo / it cannot be believed
SEAM = "HMD_TEST_CANONICAL_HOME"
SEAM_MARKER = ".hmd-test-canonical-home"
# One record of a store: its file name, the directory it is about (_identity; None when there is none, or it cannot be believed), ON or OFF, and when that was chosen
Record = namedtuple("Record", "name about choice when")
LAST = (float("inf"), 0)  # when an off was chosen that cannot be believed: no connect is known to be later
# The repository a work tree belongs to: its git directory, the place a choice for all of it is recorded for, whether this is one of its linked worktrees, and whether that is sure
Repository = namedtuple("Repository", "git place linked sure")


def _sibling(name):
    spec = spec_from_file_location(name, os.path.join(os.path.dirname(os.path.realpath(__file__)), name + ".py"))
    mod = module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


# Where HEIMDALL_HOME is, and whether a store is inside a repo or a git work tree, are questions of the relay-approval store too: asked of the same code, so the
# two cannot drift apart.
APPROVAL = _sibling("hmd_relay_approval")
PRIVATE = APPROVAL.PRIVATE
home = APPROVAL.home
in_a_repo = APPROVAL.in_a_repo
# The operator's own heimdall home, <pw_dir>/.heimdall from the account database and never from $HOME: the same definition the judge excepts the install's `.git` by.
real_home = APPROVAL.account_home


def _name(real):
    return "%s.json" % hashlib.sha256(real.encode("utf-8")).hexdigest()[:16]


def _seam_believed(path):
    """True when `path` may stand in for the account's own home in a test: an absolute path to a directory that carries SEAM_MARKER (a file of this user's, 0600) and is in no
    git work tree."""
    if not os.path.isabs(path):
        return False
    try:
        dirfd = PRIVATE.open_dir(path, "", False)
    except OSError:
        return False
    try:
        return PRIVATE.read(path, "", SEAM_MARKER) is not None and not in_a_repo(dirfd)
    finally:
        os.close(dirfd)


def _seam():
    """The directory SEAM names when it may stand in for the account's own home in a test (_seam_believed), else None."""
    path = os.environ.get(SEAM)
    return path if path and _seam_believed(path) else None


def canonical_homes():
    """The stores an off is looked for in besides HEIMDALL_HOME's, and the only homes the default belongs to: the real home, always, and the directory SEAM names when it is
    believed. The seam ADDS a store; it never replaces the real one, so an environment that names one cannot hide an off recorded in the real home."""
    return [place for place in (real_home(), _seam()) if place is not None]


def _identity(path):
    """What makes `path` one place however it is spelled (APFS reads two letter cases as one): its device and inode. None when nothing can be reached there."""
    try:
        seen = os.stat(path)
    except OSError:
        return None
    return seen.st_dev, seen.st_ino


def _same_place(a, b):
    """True when `a` and `b` are one directory, by device and inode -- never by how either path is spelled."""
    place = _identity(a)
    return place is not None and place == _identity(b)


def _listed(parent, name):
    """`name` as `parent` itself lists it -- a case-insensitive volume answers to other spellings too -- or as given where nothing says otherwise."""
    try:
        wanted = os.lstat(os.path.join(parent, name))
        entries = os.listdir(parent)
    except OSError:
        return name
    if name not in entries:
        for entry in entries:
            with contextlib.suppress(OSError):
                seen = os.lstat(os.path.join(parent, entry))
                if (seen.st_dev, seen.st_ino) == (wanted.st_dev, wanted.st_ino):
                    return entry
    return name


def canonical_dir(repo):
    """The one path of the directory `repo`, whatever spelling named it: links resolved, every name as it is on disk."""
    done = os.sep
    for name in os.path.realpath(repo).split(os.sep):
        if name:
            done = os.path.join(done, _listed(done, name))
    return done


def _records(found):
    """Every record in the open store `found`; one that cannot be believed is an off, about no directory that can be told."""
    records = []
    for name in os.listdir(found):
        rec = APPROVAL._record(found, name) or {}  # read through the descriptor that in_a_repo judged: the check and the read cannot disagree
        path, chosen = rec.get("repo"), rec.get("state", ON)  # a record from before "state" existed is the `hmd app connect` one: on
        if rec.get("v") == VERSION and isinstance(path, str) and name == _name(path) and chosen in (ON, OFF):
            said, written = rec.get("off_at" if chosen == OFF else "connected_at"), 0
            with contextlib.suppress(OSError):
                written = os.stat(name, dir_fd=found, follow_symlinks=False).st_mtime_ns  # tells two choices of one second apart
            records.append(Record(name, _identity(path), chosen, (said if isinstance(said, (int, float)) else 0, written)))
        else:
            records.append(Record(name, None, OFF, LAST))
    return records


def _about(records, repo):
    """The `records` that are about the directory `repo`, under whatever spelling they were written (see the module docstring). One under the directory's own name, as asked or as on
    disk, that cannot be believed is OFF."""
    here, own = _identity(repo), {_name(os.path.realpath(repo)), _name(canonical_dir(repo))}
    about = []
    for rec in records:
        if rec.about is not None and rec.about == here:
            about.append(rec)
        elif rec.name in own:
            about.append(rec._replace(choice=OFF, when=LAST))
    return about


def chain(repo):
    """The directories whose choice is about a session opened in `repo`: `repo` itself, then each directory above it up to the root of the git work tree it is in (the one
    holding `.git`, a directory or a file), the root last. `repo` alone when it is in no work tree."""
    here = canonical_dir(repo)
    found = [repo]
    while not os.path.lexists(os.path.join(here, ".git")):
        parent = os.path.dirname(here)
        if parent == here:
            return [repo]
        here = parent
        found.append(here)
    return found


def _path_in(name, prefix=b""):
    """The path that the file `name` of git's holds after `prefix`, taken from the directory the file is in; None when there is no such file or it holds none."""
    try:
        if not stat.S_ISREG(os.stat(name).st_mode):
            return None
        with open(name, "rb") as source:
            said = source.read(4096)
    except (FileNotFoundError, NotADirectoryError):
        return None
    if not said.startswith(prefix) or b"\0" in said:
        return None
    return os.path.realpath(os.path.join(os.path.dirname(name), os.fsdecode(said[len(prefix):].strip())))


def _git_dir(dot):
    """The directory that `dot`, the `.git` of a work tree, is or names; None when that is not there."""
    found = os.path.realpath(dot) if os.path.isdir(dot) else _path_in(dot, b"gitdir:")
    return found if found is not None and os.path.isdir(found) else None


def repository(root):
    """The Repository that the work tree `root` says it is one of, None when it says none. What is under `root` can claim any, which is enough to switch pairing off; whatever could
    switch it on asks for `sure`: git lists the worktree there, or the git directory is inside `root`."""
    dot = os.path.join(root, ".git")
    named = _git_dir(dot)
    if named is None:
        return None
    linked = os.path.basename(os.path.dirname(named)) == "worktrees" and os.path.isfile(os.path.join(named, "commondir"))
    git = os.path.dirname(os.path.dirname(named)) if linked else named
    sure = _same_place(_path_in(os.path.join(named, "gitdir")) or "", dot) if linked else canonical_dir(git).startswith(canonical_dir(root) + os.sep)
    return Repository(git, os.path.dirname(git) if os.path.basename(git) == ".git" else git, linked, sure)


def _beside(root):
    """The Repository `root` is a work tree of when a choice for all of it is recorded for another place than `root`, else None."""
    whole = repository(root)
    return None if whole is None or _same_place(whole.place, root) else whole


def _latest(records, whole):
    """The latest of the `records` about the repository `whole`: about its place, the folder its git directory is in, or a linked worktree git lists there. A work tree counts when its
    own `.git` names the repository back. None when there is none."""
    trees = [(os.path.join(os.path.dirname(whole.git), ".git"), whole.git)]
    with contextlib.suppress(FileNotFoundError, NotADirectoryError):
        for name in os.listdir(os.path.join(whole.git, "worktrees")):
            admin = os.path.join(whole.git, "worktrees", name)
            trees.append((_path_in(os.path.join(admin, "gitdir")), admin))
    found = _about(records, whole.place)
    for dot, admin in trees:
        if dot is not None:
            about = _about(records, os.path.dirname(dot))
            if about and _same_place(_git_dir(dot) or "", admin):
                found += about
    return max(found, key=lambda rec: (rec.when, rec.choice == OFF), default=None)


def _deepest(base):
    """(descriptor, whole) of <base>/app/pair-optin when it exists, else of the deepest directory of the way to it that does -- `whole` says which. Every step is opened
    without following a link and must be a directory of ours. FileNotFoundError when `base` itself is missing, any other OSError for a link, a file, another account's
    directory or one that cannot be searched on the way. The caller closes the descriptor."""
    rel = REL
    while True:
        try:
            return PRIVATE.open_dir(base, rel, False), rel == REL
        except FileNotFoundError:
            if not rel:
                raise
            rel = rel.rpartition("/")[0]


def _chosen(records, repo):
    """The `records` that decide about `repo`: those about it and the directories above it up to its root, and what its repository adds to them (see the module docstring)."""
    places = chain(repo)
    chosen = [rec for place in places for rec in _about(records, place)]
    whole = _beside(places[-1])
    if whole is not None:  # nothing but an off is taken from there
        chosen += [rec for rec in _about(records, whole.place) if rec.choice == OFF and (whole.linked or all(rec.when >= other.when for other in chosen))]
    if not chosen and any(rec.choice == OFF for rec in records):
        whole = repository(places[-1])
        last = _latest(records, whole) if whole is not None else None
        chosen = [last] if last is not None and last.choice == OFF else []
    return chosen


def _look(base, repo):
    """What the store under the home `base` says about `repo`: OFF when any record about it says so or cannot be believed (_about), else ON when one says that, NOTHING when the
    home can be believed and holds no record for it, UNBELIEVED when the home cannot be (see the module docstring). Creates nothing."""
    try:
        found, whole = _deepest(base)
    except OSError:
        return UNBELIEVED
    try:
        if in_a_repo(found, repo, base):
            return UNBELIEVED
        chosen = _chosen(_records(found), repo) if whole else []
    except OSError:
        return OFF
    finally:
        os.close(found)
    if not chosen:
        return NOTHING
    return OFF if any(rec.choice == OFF for rec in chosen) else ON


def state(repo):
    """"on" when `hmd app connect` recorded this repo, "off" when it was switched off (`hmd app disconnect`, `hmd app connect --no-code`), "default" when nothing was ever recorded
    and the home read is the operator's own -- and the default is on. Everything else that cannot be read, and any other home with no record, is "off" (see the module docstring)."""
    base = home()
    if base is None:
        return OFF
    mine = _look(base, repo)
    anchors = canonical_homes()
    if any(_look(anchor, repo) == OFF for anchor in anchors):
        return OFF  # an off in the operator's own home wins, whatever HEIMDALL_HOME names
    if any(_same_place(base, anchor) for anchor in anchors):
        return OFF if mine == UNBELIEVED else DEFAULT if mine == NOTHING else mine
    return mine if mine in (ON, OFF) else OFF  # not the operator's own home: a home with no record is no place to take the default from


def _write(repo, choice, base):
    if base is None:
        raise OSError("no absolute HEIMDALL_HOME or HOME to keep the choice under")
    probe = APPROVAL._deepest_dir(os.path.join(base, REL))  # the directory the store is in, or will be made in, judged before anything is created
    try:
        refused = in_a_repo(probe, repo, base)
    finally:
        os.close(probe)
    if refused:
        raise OSError("%r is inside a git work tree or the repository it was asked for -- a repository could plant what is read there, so no choice is kept in it" % base)
    real = canonical_dir(repo)
    os.makedirs(base, mode=0o700, exist_ok=True)
    when = {"connected_at": int(time.time())} if choice == ON else {"off_at": int(time.time())}
    body = json.dumps(dict(when, v=VERSION, repo=real, state=choice), sort_keys=True, separators=(",", ":"))
    PRIVATE.write(base, REL, _name(real), body.encode("utf-8"))
    if choice == ON:
        _forget(base, repo, keep=_name(real))  # an off under another spelling of this directory would veto the on for ever


def _forget(base, repo, keep=None):
    """Remove every record the store under `base` holds about the directory `repo` (_about), under whatever spelling, but the one named `keep`."""
    try:
        found = PRIVATE.open_dir(base, REL, False)
    except FileNotFoundError:
        return  # nothing was ever recorded there
    try:
        for rec in _about(_records(found), repo):
            if rec.name != keep:
                with contextlib.suppress(FileNotFoundError):  # another session removed it first
                    os.unlink(rec.name, dir_fd=found)
    finally:
        os.close(found)


def _own_home():
    """The home `set`, `off` and `clear` also reach: the directory SEAM names in a test (which must not write the real one), else the real home. None when there is none."""
    return _seam() or real_home()


def _record(repo, choice):
    """Record `choice` for `repo` in HEIMDALL_HOME and in the operator's own home (see the module docstring for why both). Every write is judged as _write judges it. OSError, one
    line, naming each place that refused or failed; an off is tried in both whatever the first said, an on is not mirrored where the HEIMDALL_HOME write it mirrors was refused."""
    base, own = home(), _own_home()
    places = [("HEIMDALL_HOME", base)]
    if own is not None and (base is None or not _same_place(base, own)):
        places.append(("the account's own home", own))
    failed = []
    for what, where in places:
        try:
            _write(repo, choice, where)
        except OSError as exc:
            failed.append("%s (%s)" % (what, exc))
            if choice == ON:
                break
    if failed:
        raise OSError("the %s could not be recorded in %s" % (choice, "; ".join(failed)))


def set_(repo):
    places = chain(repo)
    _record(places[-1], ON)
    whole = _beside(places[-1])
    vetoes = places[:-1] + ([whole.place] if whole is not None and whole.sure else [])  # an off recorded for a folder on the way, or for the repository, would veto the on for ever
    for base in (home(), _own_home()):
        if base is not None:
            for other in vetoes:
                _forget(base, other)


def off(repo):
    root = chain(repo)[-1]
    try:
        _record(root, OFF)
    finally:  # the choice is the repository's too: it is recorded for the place that stands for that as well, whatever the first write said
        whole = _beside(root)
        if whole is not None:
            _record(whole.place, OFF)


def clear(repo):
    places = chain(repo)
    whole = _beside(places[-1])
    for base in (home(), _own_home()):
        if base is not None:
            for place in places + ([whole.place] if whole is not None and whole.sure else []):
                _forget(base, place)


def main(argv=None):
    ap = argparse.ArgumentParser(prog="hmd_pair_optin.py", description=__doc__.split("\n")[0])
    ap.add_argument("action", choices=("set", "off", "clear", "state", "check"))
    ap.add_argument("--repo", required=True)
    args = ap.parse_args(argv)
    if args.action == "state":
        print(state(args.repo))
        return 0
    if args.action == "check":
        return 1 if state(args.repo) == OFF else 0
    try:
        {"set": set_, "off": off, "clear": clear}[args.action](args.repo)
    except OSError as exc:
        print("hmd_pair_optin: %s" % exc, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
