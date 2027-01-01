#!/usr/bin/env python3
r"""hmd_repo_hooks_guard -- would this Bash command have git run hooks out of a repository nobody has said yes to?

.heimdall/hooks inside a repository is the folder git takes its hooks from once the person trusts that repository (hmd_repo_trust.py). For one that is not
trusted, the start of a session moves git away from it (hmd_repo_trust_settle). Two things are left to this file: a repository whose own configuration has the
last word, so that git cannot be moved away, and a repository the session goes on to later, in which none has started.

bin/heimdall-precheck-bash asks for every Bash command that has git in it, with the command on stdin and the payload's cwd as argv[1]:
  exit 0   nothing to hold back
  exit 3   refuse; stdout: the command in two words ("git commit"), a tab, the repository
  else     it could not finish; the hook then asks git about the folder the session is in, and nothing else

WHICH REPOSITORY. Every git command is read the way hmd_push_target.py reads a push, and for the same reason: `git -C`, --git-dir, GIT_DIR, a `cd` before it, a
subshell and `sh -c` decide which one it is, not the folder the session is in. git itself is asked for core.hooksPath with the command's own options, so
`-c core.hooksPath=...` counts too. When that is the folder above and the repository is not trusted, the repository is settled, and only when that fails is the
command refused. A command whose repository cannot be read off it (a variable, a loop, a script fed to a shell) is refused when one of the folders it names,
or the one the session is in, is such a repository.

WHICH COMMANDS. All that can start a hook. QUIET and LISTS name the ones that start none; any other word, an alias included, is taken for one that does. INDEX
is in between: those only write the index, which one hook hears of, so they are held back only where the repository has that hook. A checkout or a merge can
bring a hook along and start it in the same go, so for the rest it does not matter which hooks are there.

NOT SEEN: git run by a script file, by make or by another program; hooks of a repository that takes them from anywhere else (.git/hooks, a folder of the
person's own choice), which are git's business and the person's, as before.

Python 3.7+, standard library only. HMD_REPO_HOOKS_TIMEOUT_S (default 8) bounds the run.
"""
import os
import re
import signal
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import hmd_push_target as reader  # noqa: E402  (the shell model, and which repository a git command is about)
import hmd_repo_receipt as rr  # noqa: E402  (git without the variables a surrounding git may have set)
import hmd_repo_trust as trust  # noqa: E402

try:
    TIMEOUT_S = float(os.environ.get("HMD_REPO_HOOKS_TIMEOUT_S", "8"))
except ValueError:
    TIMEOUT_S = 8.0

QUIET = frozenset((
    "annotate", "archive", "blame", "bundle", "cat-file", "check-attr", "check-ignore", "check-mailmap", "check-ref-format", "cherry", "clone", "column",
    "commit-tree", "config", "count-objects", "diff-files", "diff-index", "diff-tree", "fast-export", "for-each-ref", "format-patch", "fsck", "grep",
    "hash-object", "help", "init", "interpret-trailers", "log", "ls-files", "ls-remote", "ls-tree", "merge-base", "merge-file", "merge-tree", "mktag", "mktree",
    "name-rev", "patch-id", "range-diff", "request-pull", "rev-list", "rev-parse", "shortlog", "show", "show-branch", "show-index", "show-ref", "stripspace",
    "unpack-file", "var", "verify-commit", "verify-pack", "verify-tag", "version", "whatchanged"))
INDEX = frozenset(("add", "describe", "diff", "difftool", "mv", "rm", "stage", "status", "update-index", "write-tree"))
INDEX_HOOK = "post-index-change"
# commands that change something in one form and only show it in another: the first word after them that is no option, "" for none
LISTS = {"bisect": ("log",), "notes": ("", "list", "show"), "reflog": ("", "show", "exists"), "remote": ("", "show", "get-url"), "sparse-checkout": ("list",),
         "stash": ("list", "show"), "submodule": ("", "status", "summary"), "worktree": ("list",)}
# branch and tag show with no name at all, or with one of these; the others change
SHOWS = re.compile(r"^(-l|--list|--show-current|--(no-)?(contains|merged)(=.*)?|--points-at(=.*)?)$")
CHANGES = {
    "branch": re.compile(r"^(-[a-zA-Z]*[dDmMcCfut][a-zA-Z]*|--(delete|move|copy|force|edit-description|(un)?set-upstream(-to)?|(no-)?track|create-reflog)(=.*)?)$"),
    "tag": re.compile(r"^(-[a-zA-Z]*[dfasumFe][a-zA-Z]*|--(delete|force|annotate|sign|local-user|message|file|edit|create-reflog)(=.*)?)$")}
GIT_WORD = re.compile(r"(?<![\w.-])git(?![\w-])")
FIRES_WORD = re.compile(r"\b(am|bisect|branch|checkout|cherry-pick|commit|fetch|merge|pull|push|rebase|reset|restore|revert|stash|switch|tag|update-ref|worktree)\b")
PIECE = re.compile(r"\"([^\"\n]+)\"|'([^'\n]+)'|([^\s\"'`;&|()<>=,]+)")
MAX_PLACES = 60      # folders looked at for a command that does not say which repository it is about


def only_reads(verb, words):
    """Is `git verb words` one of the forms that start no hook? `words` are the shell words after the subcommand."""
    if verb in QUIET:
        return True
    if any(word.dyn for word in words):
        return False
    texts = [word.text for word in words]
    names = [text for text in texts if not text.startswith("-")]
    if verb in LISTS:
        return (names[0] if names else "") in LISTS[verb]
    if verb in CHANGES:
        return not any(CHANGES[verb].match(text) for text in texts) and (not names or any(SHOWS.match(text) for text in texts))
    if verb == "symbolic-ref":
        return len(names) == 1 and not any(text in ("-d", "--delete", "-m") for text in texts)
    return False


class Reader(reader.Resolver):
    """Collects every git command that can start a hook, as (command, call), and the first one that starts a hook in a repository this cannot tell."""

    def __init__(self):
        super().__init__()
        self.calls = []
        self.loose = ""

    def git(self, args, state, env, xargs, elsewhere):
        super().git(args, state, env, xargs, elsewhere)
        if any(word.dyn for word in args) and all(word.dyn or word.text.startswith("-") for word in args):
            self.loose = self.loose or "a git command"           # the subcommand is in a variable

    def subcommand(self, sub, call, known, placed, words):
        verb = "" if sub.dyn else sub.text
        if only_reads(verb, call.args):
            return
        name = "git " + verb if verb else "a git command"
        if placed:
            self.calls.append((name, call))
        else:
            self.loose = self.loose or name

    def scan_other(self, name, head, rest, cmd):
        """Another program that is handed a git command (find -exec, python -c), or that runs git in the open repository by itself (gh)."""
        words = [word.text for word in rest]
        if name == "gh" and words[:2] in (["pr", "checkout"], ["pr", "merge"], ["repo", "sync"]):
            self.loose = self.loose or "gh %s %s" % (words[0], words[1])
        elif name not in reader.DATA_ONLY:
            for text in [" ".join(words)] + [body for body in cmd.bodies if body]:
                self.loose = self.loose or fires(text)


def fires(text):
    """The first git command in `text` that starts hooks, going by the words alone; "" without one."""
    git = GIT_WORD.search(text)
    verb = FIRES_WORD.search(text, git.end()) if git else None
    return "git " + verb.group(1) if verb else ""


def places(text, cwd):
    """The folders a command names or is run in, for one that does not say which repository it is about: each only once per repository."""
    found, tops = [], set()
    named = (next(part for part in piece.groups() if part) for piece in PIECE.finditer(text))
    for name in [cwd] + reader.SEEN + [os.path.join(cwd, os.path.expanduser(os.path.expandvars(name))) for name in named]:
        if len(found) >= MAX_PLACES:
            break
        if os.path.isdir(name):
            repo = trust.locate(name)
            if repo is not None and repo.top not in tops:
                tops.add(repo.top)
                found.append(repo.top)
    return found


def ask(call, *args):
    """What git says in the repository `call` is about, with that command's own options; "" when it says nothing or fails there."""
    got = reader.git(call.opts + list(args), call.cwd, rr.git_env(call.env))
    if got is None:
        raise OSError("git gave no answer")
    return got[1].split("\n")[0] if got[0] == 0 else ""


def takes_its_hooks(call):
    """The repository `call` is about when git would take its hooks from the folder in there that needs the person's yes, and it has none; else None."""
    value = ask(call, "config", "--type=path", "--get", "core.hooksPath")
    if not value:
        return None
    top = ask(call, "rev-parse", "--show-toplevel") or ask(call, "rev-parse", "--absolute-git-dir")
    repo = trust.locate(top) if top else None
    if repo is None or trust.hooks_of_hmd(value, repo) != "repository":
        return None
    gitdir = ask(call, "rev-parse", "--absolute-git-dir")       # --git-dir and GIT_DIR give a working tree the settings of another repository
    whose = [repo.top] + ([gitdir] if gitdir else [])
    return None if all(trust.answer(place)[0] for place in whose) else repo.top


def settle(top):
    """hmd_repo_trust_settle for the repository at `top`. Its outcome shows in what git says afterwards, so none is returned."""
    subprocess.run(["bash", "-c", '. "$1" && hmd_repo_trust_settle "$2"', "_", os.path.join(HERE, "hmd_repo_trust.sh"), top],
                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=TIMEOUT_S)


def verdict(text, cwd):
    """(command, repository) of the first git command to hold back, or None."""
    found = Reader()
    found.read(text, ((cwd, (), ()),), 0)
    calls = list(found.calls)
    loose = found.loose or ("" if found.complete else fires(text))
    if loose:
        calls += [(loose, reader.Push(place, [], {}, [])) for place in places(text, cwd)]
    settled = set()
    for name, call in calls:
        if not call.cwd or not os.path.isdir(call.cwd):
            continue
        top = takes_its_hooks(call)
        if top is None or (name[len("git "):] in INDEX and not os.path.lexists(os.path.join(top, trust.HOOKS, INDEX_HOOK))):
            continue
        if top not in settled:
            settled.add(top)
            settle(top)
        if takes_its_hooks(call) is not None:
            return name, top
    return None


def out_of_time(_signum, _frame):
    raise TimeoutError("no answer in time")


def main(argv):
    cwd = argv[0] if argv and argv[0] else os.getcwd()
    signal.signal(signal.SIGALRM, out_of_time)
    signal.setitimer(signal.ITIMER_REAL, TIMEOUT_S)
    try:
        held = verdict(sys.stdin.buffer.read().decode("utf-8", "replace"), os.path.abspath(cwd))
    except Exception as exc:  # the hook has an answer of its own for a check that did not finish
        sys.stderr.write("hmd_repo_hooks_guard: %s\n" % exc)
        return 4
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
    if held is None:
        return 0
    print("%s\t%s" % (reader.one_line(held[0], 40), reader.one_line(held[1])))
    return 3


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
