#!/usr/bin/env python3
"""`hmd --reinstall`: bring the program in ~/.heimdall to the pinned release, in place.

~/.heimdall is the plugin clone AND the person's state: consent records (app/, where a recorded `hmd app disconnect` lives), continue/ and handoff/ records, keys,
settings, ledgers. So the home is never moved, renamed or removed, and nothing in it that git does not track is touched:
  1. the installer is downloaded, and the release it pins is fetched into the clone (into a fresh clone beside the home when there is none that can be read);
  2. files of the release that the person changed, in a commit or not, and files of theirs where the release has one, are copied with a patch to ~/.heimdall.edits-<time>/, and
     their commits keep a name in the clone. When git cannot tell what is theirs, every file that differs from the release is copied, and none is removed;
  3. each program file that differs is replaced in one step, files the release dropped are removed, and only then do HEAD and the index move;
  4. the installer runs over the refreshed clone for its setup steps. It is only ever run over a home that has a clone (or over no home at all): over one without,
     it clones into it, and removes it when that fails.
Stopping it anywhere, kill -9 included, leaves the home with its state, and running it again finishes the job."""
import contextlib
import fcntl
import filecmp
import hashlib
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

INSTALLER_URL = "https://raw.githubusercontent.com/randomittin/heimdall/main/install.sh"
REPO_URL = "https://github.com/randomittin/heimdall.git"
# Rebuilt on the next run, and a stale one is a reason to reinstall.
CACHES = (".python3-path", ".last-update-check", "update-check.json", ".gate-in-flight", ".sigil-cache", "vis-cache", "read-dedup")
LAST = ("bin/lib/hmd_reinstall.py", "bin/heimdall")  # replaced last, so a run stopped halfway is started again by the same entry point
STAGE = ".heimdall.staging."
SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
LOCKS = ("index.lock", "HEAD.lock", "shallow.lock")
# Each of these would send git somewhere other than the directory named on its command line.
REDIRECTS = ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE")


class Stop(Exception):
    """Why the run ends here."""


class Interrupted(BaseException):
    """A signal asked this run to stop: not an Exception, so nothing on the way out mistakes it for an ordinary failure."""


def interrupted(signum, _frame):
    raise Interrupted("interrupted by signal %d" % signum)


def git(args, index=None, cwd=None, feed=b""):
    """What `git ARGS` printed, as bytes, with `feed` on its stdin. Stop, with git's own last line, when it fails."""
    env = {name: value for name, value in os.environ.items() if name not in REDIRECTS}
    if index:
        env["GIT_INDEX_FILE"] = index
    done = subprocess.run(["git"] + args, env=env, cwd=cwd, input=feed, capture_output=True)
    if done.returncode != 0:
        said = done.stderr.decode("utf-8", "replace").strip().splitlines()
        raise Stop("git %s failed: %s" % (next(word for word in args if not word.startswith("-")), said[-1] if said else "exit %d" % done.returncode))
    return done.stdout


def commit_at(git_dir, name):
    return git(["--git-dir=" + git_dir, "rev-parse", "--verify", "--quiet", name + "^{commit}"]).decode("ascii").strip()


def files_of(git_dir, commit):
    """{path: blob id} of the files `commit` holds."""
    found = {}
    for entry in git(["--git-dir=" + git_dir, "ls-tree", "-r", "-z", commit]).split(b"\0"):
        if entry:
            meta, path = entry.split(b"\t", 1)
            _mode, kind, blob = meta.split()
            if kind == b"blob":
                found[os.fsdecode(path)] = blob.decode("ascii")
    return found


def checked_out(git_dir):
    """The files of the commit the clone `git_dir` has checked out, or None when it is no clone that can be read."""
    if not os.path.isdir(git_dir):
        return None
    try:
        return files_of(git_dir, commit_at(git_dir, "HEAD"))
    except Stop:
        return None


def blob_of(path):
    if os.path.islink(path):
        data = os.fsencode(os.readlink(path))
    else:
        with open(path, "rb") as source:
            data = source.read()
    return hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()


def same(one, other):
    """The two paths hold the same thing: the same link, or the same bytes and the same executable bit."""
    if os.path.islink(one) or os.path.islink(other):
        return os.path.islink(one) and os.path.islink(other) and os.readlink(one) == os.readlink(other)
    return (os.path.isfile(one) and filecmp.cmp(one, other, shallow=False)
            and bool(os.stat(one).st_mode & 0o111) == bool(os.stat(other).st_mode & 0o111))


def download(script):
    try:
        done = subprocess.run(["curl", "-fsSL", "-o", script, INSTALLER_URL], stdin=subprocess.DEVNULL)
    except OSError:
        return False
    return done.returncode == 0 and os.path.isfile(script) and os.path.getsize(script) > 0


def pinned(script):
    """(repository, ref) the downloaded installer installs from: its environment overrides, else its own."""
    ref = os.environ.get("HEIMDALL_REF")
    if not ref:
        with open(script, encoding="utf-8", errors="replace") as source:
            found = re.search(r'^\s*(?:local\s+)?DEFAULT_REF="([^"]+)"', source.read(), re.M)
        if not found:
            raise Stop("the downloaded installer names no release to install")
        ref = found.group(1)
    repo = os.environ.get("HEIMDALL_REPO") or REPO_URL
    if ref.startswith("-") or repo.startswith("-"):
        raise Stop("the release to install is not a name git can take")
    return repo, ref


def fetch(home, stage, repo, ref):
    """The release `ref`, laid out beside the home: (the directory holding its files, its commit, the git directory that has it, the files checked out now or None)."""
    own = os.path.join(home, ".git")
    if os.path.lexists(own) and not os.path.isdir(own):
        raise Stop("%s is a file: this home is a linked git worktree, which hmd did not make" % own)
    old = checked_out(own)
    if old is not None:
        try:
            for name in LOCKS:  # a run that was killed leaves one, and git then refuses for good
                with contextlib.suppress(FileNotFoundError):
                    os.unlink(os.path.join(own, name))
            git(["--git-dir=" + own, "fetch", "--quiet", repo, ref])
            commit = commit_at(own, "FETCH_HEAD")
            tree, index = os.path.join(stage, "tree"), os.path.join(stage, "index")
            os.mkdir(tree)
            git(["--git-dir=" + own, "read-tree", commit], index=index)
            git(["--git-dir=" + own, "--work-tree=" + tree, "checkout-index", "--all", "--force", "--prefix=" + tree + os.sep], index=index)
            return tree, commit, own, old
        except Stop as error:  # an object is missing, say: a fresh clone does the job, and this one is kept beside it
            print("hmd --reinstall: the clone could not be refreshed in place (%s). Fetching a fresh one." % error, flush=True)
    tree = os.path.join(stage, "release")
    try:
        git(["clone", "--quiet", "--depth", "1", "--branch", ref, repo, tree])
    except Stop:  # --branch takes no commit id
        shutil.rmtree(tree, ignore_errors=True)
        git(["clone", "--quiet", "--no-checkout", repo, tree])
        git(["checkout", "--quiet", "--force", ref], cwd=tree)
    return tree, commit_at(os.path.join(tree, ".git"), "HEAD"), os.path.join(tree, ".git"), old


def release_below(own, repo, release):
    """The commit of a release that the commits of the person's own are made on, or HEAD when none is checked out in the clone `own`. What a release is, is
    for `repo` to say, by its branches and tags: a tag in the clone, a remote branch or a pull request can be the person's own, and a file that a release dropped is removed. Stop when
    git cannot tell."""
    known = [release]
    with contextlib.suppress(FileNotFoundError):
        with open(os.path.join(own, "shallow"), encoding="ascii") as cut:  # where a shallow history was cut off, which looks like a first commit, is a release
            known += cut.read().split()

    def others():
        """[commit, its parents...] for each commit checked out that is not in `known`, the newest first"""
        said = git(["--git-dir=" + own, "rev-list", "--parents", "--ignore-missing", "--stdin", "HEAD"],
                   feed="".join("^%s\n" % commit for commit in known).encode("ascii"))
        return [line.split() for line in said.decode("ascii").splitlines()]

    found = others()
    if found:
        known += re.findall(r"^[0-9a-f]+", git(["ls-remote", "--heads", "--tags", repo]).decode("utf-8", "replace"), re.M)
        found = others()
    if not found:
        return commit_at(own, "HEAD")
    if any(len(line) != 2 for line in found):
        raise Stop("a merge of yours, or a first commit, is checked out")
    return found[-1][1]


def blocked(home, path):
    """The first thing on the way to `path` in the home that is a link or no directory, or None. What is behind a link is not the home's."""
    parts = path.split("/")
    for depth in range(1, len(parts)):
        above = os.path.join(home, *parts[:depth])
        if os.path.lexists(above) and (os.path.islink(above) or not os.path.isdir(above)):
            return above
    return None


def check_room(home, wanted):
    """Before anything changes: every file of the release has a way to its place, and none of those places is a directory the person filled."""
    for path in sorted(wanted):
        above, at = blocked(home, path), os.path.join(home, path)
        if above:
            raise Stop("%s is not a directory, and the release keeps files in it: move it first" % above)
        if os.path.isdir(at) and not os.path.islink(at):
            raise Stop("%s is a directory, and the release has a file there: move it first" % at)


def dropped(home, wanted, old):
    """The files of the old release to remove, which the new one has no more. Where the person put a directory in the place of one, or a link or a file in the place of the directory
    it was in, nothing of the release's is left, and what is there stays."""
    found = []
    for path in sorted(set(old) - set(wanted)):
        at = os.path.join(home, path)
        if not blocked(home, path) and (os.path.islink(at) or os.path.isfile(at)):
            found.append(path)
    return found


def changed(home, wanted, old, gone):
    """The files about to be overwritten or removed (`gone`) that hold something of the person's: neither what the old release had there nor what the new one has."""
    folded = [{name.casefold(): blob for name, blob in tree.items()} for tree in (wanted, old)]  # a disk that ignores case shows one file under both spellings
    found = []
    for path in sorted(set(wanted).union(gone)):
        at = os.path.join(home, path)
        if os.path.lexists(at) and (os.path.islink(at) or os.path.isfile(at)):
            if blob_of(at) not in [wanted.get(path), old.get(path)] + [tree.get(path.casefold()) for tree in folded]:
                found.append(path)
    return found


def attempt(args, cwd=None):
    """What `git ARGS` printed, or b"" when it fails, which is said: the copies are the backup, and a damaged clone must not stop the run for want of a patch."""
    try:
        return git(args, cwd=cwd)
    except Stop as error:
        print("hmd --reinstall: no patch could be made (%s)." % error, flush=True)
        return b""


def save(home, paths, old, below, doubt, moves):
    """Keep what is the person's, before anything changes, and say where: `paths` as copies in a new directory beside the home, with a patch of those of the `old` release, and the
    commits made on the commit `below` (None: there are none) as a patch and, when the clone's HEAD is about to move (`moves`), under a ref. `doubt`: why git cannot tell what is
    theirs, or None when it can."""
    stamp, own = time.strftime("%Y%m%d-%H%M%S"), "--git-dir=" + os.path.join(home, ".git")
    ref, tracked, kept = "refs/hmd/before-reinstall/" + stamp, [path for path in paths if path in old], []
    changes = attempt([own, "--work-tree=" + home, "diff", "--binary", "--no-ext-diff", "--no-textconv", "HEAD", "--"] + tracked, cwd=home) if tracked else b""
    commits = attempt([own, "format-patch", "--stdout", "--no-ext-diff", "--no-textconv", below + "..HEAD"]) if below else b""
    if moves and (below or doubt):
        try:
            git([own, "update-ref", ref, "HEAD"])
            kept.append("stay in the clone as " + ref)
        except Stop as error:
            if not commits:
                raise Stop("the commits checked out in %s could not be kept (%s)" % (home, error))
    if paths or commits:
        box = tempfile.mkdtemp(prefix=".heimdall.edits-%s." % stamp, dir=os.path.dirname(home))
        for path in paths:
            copy = os.path.join(box, "files", path)
            os.makedirs(os.path.dirname(copy), exist_ok=True)
            shutil.copy2(os.path.join(home, path), copy, follow_symlinks=False)
        for name, patch in (("changes.patch", changes), ("commits.patch", commits)):
            if patch:
                with open(os.path.join(box, name), "wb") as out:
                    out.write(patch)
    if doubt:
        print("hmd --reinstall: git cannot tell what is yours in the clone (%s), so every file that differs from the release counts as yours." % doubt, flush=True)
    if paths:
        print("hmd --reinstall: %d file(s) of yours differ from the release. They are saved in %s" % (len(paths), box), flush=True)
    if commits:
        kept.insert(0, "are saved as a patch in " + box)
    if kept:
        print("hmd --reinstall: %s %s" % ("the commits you made" if below else "the commits that were checked out", ", and ".join(kept)), flush=True)


def replace(home, tree, path):
    """Put the release's `path` in place in one step, so it is never half written."""
    at, new = os.path.join(home, path), os.path.join(tree, path)
    if os.path.lexists(at) and same(at, new):
        return
    os.makedirs(os.path.dirname(at), exist_ok=True)
    partial = at + ".hmd-new"
    with contextlib.suppress(FileNotFoundError):
        os.unlink(partial)
    shutil.copy2(new, partial, follow_symlinks=False)
    os.replace(partial, at)


def adopt(home, git_dir, commit):
    """Make the home's clone say what its files now are. This is the last step, so a run stopped before it starts again from the old release."""
    own = os.path.join(home, ".git")
    if git_dir == own:
        git(["--git-dir=" + own, "update-ref", "--no-deref", "HEAD", commit])
        git(["--git-dir=" + own, "read-tree", commit])
        for name in os.listdir(own):
            if name.startswith("hmd-install"):  # install.sh's mark of a run that was stopped halfway: there is no half any more
                os.unlink(os.path.join(own, name))
        return
    if os.path.lexists(own):
        aside = "%s.broken-%s" % (own, time.strftime("%Y%m%d-%H%M%S"))
        os.rename(own, aside)
        print("hmd --reinstall: the old clone could not be read. It is kept at %s" % aside, flush=True)
    os.rename(git_dir, own)


def drop_caches(home):
    for name in CACHES:
        at = os.path.join(home, name)
        if os.path.isdir(at) and not os.path.islink(at):
            shutil.rmtree(at, ignore_errors=True)
        else:
            with contextlib.suppress(FileNotFoundError):
                os.unlink(at)


def refresh(home, stage):
    script = os.path.join(stage, "install.sh")
    if not download(script):
        raise Stop("could not download the installer")
    env = dict(os.environ)
    if os.path.lexists(home):  # with no home at all there is nothing to lose, and the installer installs as it always does
        repo, ref = pinned(script)
        tree, commit, git_dir, old = fetch(home, stage, repo, ref)
        wanted = files_of(git_dir, commit)
        if "bin/heimdall" not in wanted or ".claude-plugin/plugin.json" not in wanted:
            raise Stop("%s at %s is not a heimdall release" % (repo, ref))
        check_room(home, wanted)
        own, below, doubt = os.path.join(home, ".git"), None, None
        if old is not None:
            try:
                base = release_below(own, repo, commit)
                if base != commit_at(own, "HEAD"):  # what their commits changed is theirs, and what they added is not for a release to remove
                    old, below = files_of(own, base), base
            except Stop as error:
                old, doubt = None, error
        gone = dropped(home, wanted, old or {})
        mine = changed(home, wanted, old or {}, gone)
        if mine or below or doubt:
            save(home, mine, old or {}, below, doubt, git_dir == own)
        for path in sorted(wanted, key=lambda name: (name in LAST, name)):
            replace(home, tree, path)
        spelled = {name.casefold(): name for name in wanted}
        for path in gone:
            at, twin = os.path.join(home, path), spelled.get(path.casefold())
            with contextlib.suppress(FileNotFoundError):
                if twin and os.path.samefile(at, os.path.join(home, twin)):  # a disk that ignores case: the two names are one file, the release's new one
                    os.rename(at, os.path.join(home, twin))
                else:
                    os.unlink(at)
        adopt(home, git_dir, commit)
        drop_caches(home)
        env["HEIMDALL_REF"] = ref
    with open(script, "rb") as source:  # on stdin, as `curl | bash` runs it: the installer asks nothing
        status = subprocess.run(["bash"], stdin=source, env=env).returncode
    if status != 0:
        raise Stop("the installer's setup steps did not finish (exit %d). If it suggests removing %s, do not: your records are in there" % (status, home))


def main():
    home = os.path.join(os.path.expanduser("~"), ".heimdall")
    if not os.path.isabs(home):
        print("hmd --reinstall: HOME is not an absolute path; nothing was changed.", file=sys.stderr)
        return 1
    parent = os.path.dirname(home)
    os.chdir(parent)  # the caller may stand inside the install
    for signum in SIGNALS:
        signal.signal(signum, interrupted)
    lock = os.open(home + ".reinstall.lock", os.O_WRONLY | os.O_CREAT, 0o600)  # held until this process ends, however it ends
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        print("hmd --reinstall: another one is running; nothing was changed.", file=sys.stderr)
        return 1
    for name in os.listdir(parent):
        if name.startswith(STAGE):  # left by a run that was killed
            shutil.rmtree(os.path.join(parent, name), ignore_errors=True)
    stage = tempfile.mkdtemp(prefix=STAGE, dir=parent)
    try:
        refresh(home, stage)
    except (Stop, OSError, Interrupted) as error:
        print("hmd --reinstall: %s.\n  Your records, settings and keys are where they were. Run `hmd --reinstall` again to finish." % error, file=sys.stderr)
        return 1
    finally:
        shutil.rmtree(stage, ignore_errors=True)
    print("hmd --reinstall: done. Your records, settings and keys were not touched.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
