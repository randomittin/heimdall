#!/usr/bin/env python3
"""hmd_repo_git.py: the environment for the git commands hmd runs by itself, so that none of them starts a program a repository names in its own settings.

git starts programs that its settings name, for as little as `git status`: a file monitor, hooks, the filters contents pass through, an external diff, the ones
that check a signature, the ones that connect to a remote (in a partial clone, already to read an object that is missing). A repository can come with such
settings. Whoever types a git command there has decided to run it; a command hmd runs because a session has started or a file has been changed has not been asked for.

  reading(ENV)           for commands that read history and names only (log, for-each-ref, rev-parse, ls-files). The same in every repository, trusted or not,
                         and nothing is asked first, so a status line can afford it. Nothing is written and nothing is fetched.
  environment(DIR, ENV)  for every other command, in the repository that holds DIR. Trusted (hmd_repo_trust.py): as the person set it up; only a missing object is
                         not fetched along the way. Not trusted: what that repository's own settings name is off, or the person's own setting is back in its place.
                         ASKED is for a command the person has asked for (`hmd land`), which may commit: a missing object may be fetched, and what the
                         submodules name in their settings is off as well, because `git add` looks into their files whatever it is told.
  hmd_repo_trust.sh, hmd_repo_git DIR [asked]   the same for a shell script and all it starts

Both return a whole environment (ENV, this process's by default, with the changes made). Being the environment and not options, it reaches every git command further
down, those of other programs (gitleaks) and those git itself starts in a submodule included. GIT_CONFIG_PARAMETERS is where git keeps its own -c options; a -c of the
command itself is added behind it and still counts. A command that prints a patch also needs --no-ext-diff: nothing can stand in for an external diff, so git fails there.

WHAT IS SWITCHED OFF. Some settings have one name and are always overridden (ALWAYS). The others are called whatever the repository likes, so git is asked what is set,
and by whom: system, global and command line are the person's, all the rest is the repository's, files it includes too (NAMED says what takes the place of each). A
submodule has settings of its own, so git does not look into its files here, only at the commit it is on. When git cannot say what is set, or a name cannot be written as
an override, there is no safe way to run git in that repository, and with the environment returned then every git command fails (REFUSE).

Command line: hmd_repo_git.py DIR [asked] prints that environment's difference to its own as lines for a shell to evaluate; the last one sets HMD_REPO_GIT to trusted or held.
Python 3.7+, standard library only.
"""
import glob
import os
import re
import shlex
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hmd_repo_trust as trust  # noqa: E402
import hmd_worktree_trust as gate  # noqa: E402  (what a partial clone is, and which git can be told not to fetch)

VARIABLES = ("GIT_CONFIG_PARAMETERS", "GIT_NO_LAZY_FETCH", "GIT_ALLOW_PROTOCOL", "GIT_OPTIONAL_LOCKS", "GIT_PAGER")
OURS = "hmd.repository"          # in front of the overrides: the repository they were made for. Not a setting of git's.
REFUSE = "'"                     # not a list of options, so git stops with an error, whatever the command
GIT_WAIT_S = 5
ALWAYS = (("core.fsmonitor", ""), ("log.showSignature", "false"), ("gc.auto", "0"), ("maintenance.auto", "false"), ("protocol.ext.allow", "never"),
          ("diff.ignoreSubmodules", "dirty"), ("diff.submodule", "short"), ("status.submoduleSummary", "false"), ("submodule.recurse", "false"))
NO_HOOKS = ("core.hooksPath", "/dev/null")
THE_PERSON = ("system", "global", "command")
# What a repository's settings may name, and what git gets instead when the person has set nothing there. Section and variable are in lower case, as git lists them.
NAMED = tuple((re.compile(r"^(%s)$" % names), value) for names, value in (
    (r"lfs\.extension\..+\.(clean|smudge)|core\.askpass|gpg\.ssh\.defaultkeycommand|remote\..+\.vcs", ""),
    (r"diff\..+\.textconv", "cat"),                                       # the contents as they are
    (r"diff\.external|diff\..+\.command|merge\..+\.driver", "false"),     # git then says that it failed
    (r"core\.alternaterefscommand", "true"),
    (r"core\.sshcommand", "ssh"),
    (r"gpg\.(openpgp\.)?program", "gpg"), (r"gpg\.x509\.program", "gpgsm"), (r"gpg\.ssh\.program", "ssh-keygen")))
# Of these git takes the first value, so no override counts. The way to connect that would run the program here goes instead: a repository on this computer, git://.
FIRST_COUNTS = ((re.compile(r"^remote\..+\.(uploadpack|receivepack)$"), "protocol.file.allow"), (re.compile(r"^core\.gitproxy$"), "protocol.git.allow"))
FILTER = re.compile(r"^(filter\..+\.)(clean|smudge|process)$")
HOOK = re.compile(r"^(hook\..+\.)[^.]+$")
HELPER = re.compile(r"^credential\.(.+\.)?helper$")
SUBMODULE = re.compile(r"^(submodule\..+\.)[^.]+$")


class Unsure(Exception):
    """What git would run in this repository cannot be told, or cannot be switched off."""


def reading(env=None):
    env = dict(os.environ if env is None else env)
    env.update(GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="", GIT_OPTIONAL_LOCKS="0", GIT_PAGER="cat")     # git before 2.44 knows only the second
    env["GIT_CONFIG_PARAMETERS"] = _with(_theirs_alone(env), [(OURS, "")] + list(ALWAYS) + [NO_HOOKS])
    return env


def environment(path, env=None, asked=False):
    env = dict(os.environ if env is None else env)
    given = _theirs_alone(env)          # without what was made for another repository, or for this one before it was trusted
    if env.pop("GIT_CONFIG_PARAMETERS", "") != given and not env.get("GIT_ALLOW_PROTOCOL"):
        env.pop("GIT_ALLOW_PROTOCOL", None)
    if given:
        env["GIT_CONFIG_PARAMETERS"] = given
    if not asked:
        env["GIT_NO_LAZY_FETCH"] = "1"
    repo = trust.locate(path)
    if repo is None or trust.answer(path)[0]:
        return env
    env.update(GIT_OPTIONAL_LOCKS="0", GIT_PAGER="cat")
    try:
        overrides, partial = _overrides(repo, os.path.realpath(path), env, asked)
        env["GIT_CONFIG_PARAMETERS"] = _with(given, [(OURS, repo.top)] + overrides)
    except (OSError, ValueError, subprocess.SubprocessError, Unsure):
        env["GIT_CONFIG_PARAMETERS"] = REFUSE
        return env
    if partial and not asked and not gate.git_stops_lazy_fetch():
        env.setdefault("GIT_ALLOW_PROTOCOL", "")      # an older git fetches a missing object whatever it is told, unless there is no way to
    return env


def _theirs_alone(env):
    """The -c options in `env` that are not from here."""
    given = env.get("GIT_CONFIG_PARAMETERS", "")
    return "" if given == REFUSE else given.split("'%s=" % OURS, 1)[0].strip()


def _with(given, overrides):
    """`given` and behind it `overrides`, as git writes its -c options. The form is the one every git reads; a name with = in it cannot be written in it."""
    if any("=" in key for key, _ in overrides):
        raise Unsure("a name git takes no override for")
    return " ".join(([given] if given else []) + ["'%s'" % ("%s=%s" % entry).replace("'", "'\\''") for entry in overrides])


def _git(args, cwd, env):
    """(exit status, output) of a git command that only lists settings. That starts nothing, as long as no object is fetched for it."""
    done = subprocess.run(["git"] + args, cwd=cwd, env=dict(env, GIT_ALLOW_PROTOCOL=""), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=GIT_WAIT_S)
    return done.returncode, os.fsdecode(done.stdout)


def _entries(text):
    return [(key, value) for key, _, value in (entry.partition("\n") for entry in text.split("\0") if entry)]


def _listed(cwd, env):
    """(what the person has set, what the repository has set), each [(name, value)] in the order git reads them."""
    status, text = _git(["config", "--list", "--show-scope", "-z"], cwd, env)
    if status == 0:
        fields = text.split("\0")
        both = [(scope, _entries(entry)[0]) for scope, entry in zip(fields[0::2], fields[1::2]) if entry]
        return [entry for scope, entry in both if scope in THE_PERSON], [entry for scope, entry in both if scope not in THE_PERSON]
    if status != 129:
        raise Unsure("git does not list what is set")
    # git before 2.26 cannot tell who has set what: all of it is taken for the repository's, and the person's own is put back
    mine = []
    for scope in ("--system", "--global"):
        status, text = _git(["config", scope, "--includes", "--list", "-z"], cwd, env)
        mine += _entries(text) if status == 0 else []
    status, text = _git(["config", "--list", "-z"], cwd, env)
    if status:
        raise Unsure("git does not list what is set")
    return mine, _entries(text)


def _of_other_worktrees(repo, cwd, env):
    """What the repository has set for one of its other working trees only: a command for one of those is run with this same environment."""
    found = []
    for path in glob.glob(os.path.join(glob.escape(repo.git_dir or ""), "worktrees", "*", "config.worktree")) if repo.git_dir else []:
        status, text = _git(["config", "--file", path, "--includes", "--list", "-z"], cwd, env)
        if status:
            raise Unsure("git cannot read %s" % path)
        found += _entries(text)
    return found


def _submodules(repo, cwd, env):
    """The submodules' names in .gitmodules, which git reads from the working tree, else from the index, else from the last commit. Reading the index starts a
    file monitor, so this is asked with the monitor off."""
    for source in ("--file=" + os.path.join(repo.top, ".gitmodules"), "--blob=:.gitmodules", "--blob=HEAD:.gitmodules"):
        if source.startswith("--file=") and not os.path.lexists(source[len("--file="):]):
            continue
        status, text = _git(["config", source, "--list", "-z"], cwd, reading(env))
        if status == 0 or source.startswith("--file="):
            return _entries(text)
    return []


def _inside_submodules(top, env):
    """What the submodules that are checked out have set for themselves, and those inside them."""
    status, text = _git(["ls-files", "--stage", "-z"], top, reading(env))
    if status:
        raise Unsure("git does not list the submodules")
    found = []
    for path in [os.path.join(top, entry.partition("\t")[2]) for entry in text.split("\0") if entry.startswith("160000 ")]:
        if os.path.lexists(os.path.join(path, ".git")):
            found += _listed(path, env)[1] + _inside_submodules(path, env)
    return found


def _overrides(repo, cwd, env, asked=False):
    """([(name, value)] that switch off what the repository's own settings name, whether it is a partial clone)."""
    mine, theirs = _listed(cwd, env)
    theirs += _of_other_worktrees(repo, cwd, env) + (_inside_submodules(repo.top, env) if asked else [])
    person = dict(mine)
    out = list(ALWAYS)
    hooks = [value for key, value in mine + theirs if key == "core.hookspath"][-1:]
    own_choice = hooks and hooks[0] == person.get("core.hookspath") and os.path.isabs(os.path.expanduser(hooks[0]))
    if not (hooks and trust.hooks_of_hmd(hooks[0], repo) == "own") and not own_choice:
        out.append(NO_HOOKS)
    for key in dict.fromkeys(key for key, _ in theirs):
        for names, value in NAMED:
            if names.match(key):
                out.append((key, person.get(key, value)))
        out += [(protocol, "never") for names, protocol in FIRST_COUNTS if names.match(key)]
        if FILTER.match(key):       # an empty one passes contents on as they are, unless git is told that the filter is required
            out += [(key, person.get(key, "")), (FILTER.match(key).group(1) + "required", person.get(FILTER.match(key).group(1) + "required", "false"))]
        elif HOOK.match(key):
            out.append((HOOK.match(key).group(1) + "enabled", "false"))
    if any(HELPER.match(key) for key, _ in theirs):     # a list: an empty entry clears it, then come the person's again
        out += [(key, "") for key in dict.fromkeys(key for key, _ in theirs if HELPER.match(key))] + [entry for entry in mine if HELPER.match(entry[0])]
    names = [SUBMODULE.match(key).group(1) for key, _ in theirs + _submodules(repo, cwd, env) if SUBMODULE.match(key)]
    out += [(name + "ignore", "dirty") for name in dict.fromkeys(names)]
    return list(dict.fromkeys(out)), any(gate.PROMISOR_KEY.match(key) for key, _ in theirs)


def main(argv):
    now = environment(argv[0] if argv else ".", asked=argv[1:] == ["asked"])
    for name in VARIABLES:
        if now.get(name) != os.environ.get(name):
            print("export %s=%s" % (name, shlex.quote(now[name])) if name in now else "unset %s" % name)
    given = now.get("GIT_CONFIG_PARAMETERS", "")
    print("HMD_REPO_GIT=%s" % ("held" if given == REFUSE or OURS in given else "trusted"))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
