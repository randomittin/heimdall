#!/usr/bin/env python3
"""hmd_worktree_trust: the one gate for a worktree path that came out of a record, not from the operator.

A worktree path read from an agent record (meta.json worktreePath, agy-subagents/*.json, a transcript's cwd, a
.claude/worktrees/agent-* glob) is untrusted text. git executes config-defined code in a directory it is pointed at
(core.fsmonitor on an index refresh, hooks, core.hooksPath), and `git add -A` + `git commit` in the wrong repository is a
write primitive. A path passes this gate only when ALL of these hold:
  - it is an existing directory that is not the repo's own checkout;
  - git itself lists it as a linked worktree of the repo (`git worktree list --porcelain -z`, NUL-split so a path holding a
    newline cannot forge an extra entry; needs git >= 2.36, an older git fails closed);
  - the checkout found there shares the repo's git common dir (git keeps listing a registered path after its directory was
    swapped for some other repository);
  - git reports that exact path as its top level (a subdirectory, or a repository nested in it, never qualifies);
  - scan_exec_key finds nothing the git commands run there would execute (below). safe_git repeats the scan right before
    each git call that may run a configured command.
Every git call made here, and every git call a caller makes in a vetted path, runs with GIT_NO_EXEC so a worktree's own
config (a registered worktree can carry a private one through extensions.worktreeConfig) executes nothing it names there.
GIT_NO_EXEC also keeps `git commit` from ending in an auto gc (gc.auto=0, maintenance.auto=false) and sets GIT_NO_LAZY_FETCH=1;
bin/heimdall-resume-brief, whose git calls are its own, sets that variable and GIT_CONFIG_NOSYSTEM=1 too.

What scan_exec_key refuses is derived from the commands that run in a vetted path, not from every key that can name a
command: this module's own (worktree list, rev-parse, ls-files, config), the callers' through safe_git and
hmd_worktree_trust_git (status --porcelain --ignore-submodules=all, add -A -- ., commit -q --no-verify -m .. -m .., rev-parse)
and bin/heimdall-resume-brief's (rev-parse, log, rev-list, status --porcelain, diff --name-only). git's `-c` cannot unset a
key by pattern (filter.<name> is arbitrary), so what GIT_NO_EXEC cannot override is read from the config git will use. Each
key below was set to a script, one at a time, and that whole command set run on a dirty worktree (git 2.53.0), except
core.alternateRefsCommand and the helper urls, which no vetted command was seen to run and which fail closed:
  Refused, in the repo-shared config (local scope: .git/config, writable from any linked worktree, with every file it
  includes):
    filter.<n>.clean|process          status and add run the filter an attribute selects, and the worktree picks the
                                      attribute; .smudge is refused with them (nothing here checks a file out, but a filter
                                      that sets one sets the others, and the gate fails closed)
    gpg.*program, gpg.ssh.defaultKeyCommand
                                      the brief's `git log` verifies a commit's signature when log.showSignature is set,
                                      and the worktree crafts the commit
    hook.<n>.command                  a hook defined in config, which core.hooksPath does not redirect; git 2.53 has none,
                                      so it is refused on the name alone
    gc.recentObjectsHook              the gc that `git commit`'s auto maintenance starts runs it when it prunes (measured: a
                                      commit with gc.auto=1 and an unreachable object ran the script). GIT_NO_EXEC keeps that
                                      gc from starting; the key is refused as well, so no single override stands between a
                                      checkout's config and a command
    core.alternateRefsCommand         no vetted command was seen to run it (git reads it where it lists an alternate's refs: a
                                      fetch, a push); refused all the same, nothing legitimate sets it in a checkout's config
    remote.<n>.url|pushurl, url.<base>.insteadOf|pushInsteadOf
                                      naming a transport helper (`<helper>::<address>`: git runs git-remote-<helper>, and for
                                      ext:: the address is a command line; for insteadOf it is <base>, the replacement, that
                                      is read). Only a fetch reaches one (a lazy fetch in a partial clone) and no agent
                                      worktree needs one, so it is refused with or without a promisor remote
    credential.*helper, core.sshCommand|askPass|gitProxy, remote.<n>.uploadpack|receivepack|vcs, uploadpack.packObjectsHook,
    protocol.<n>.allow                only in a PARTIAL clone (a promisor remote is set): a lazy fetch, which status and diff
                                      start for a missing object, runs them (protocol.ext.allow switches on an ext:: remote
                                      url, which is a command). Every git run there sets GIT_NO_LAZY_FETCH=1 (GIT_NO_EXEC,
                                      hmd_worktree_trust_git, the brief), which git >= 2.44 honours and an older git ignores:
                                      the pair stays refused, and a promisor remote or extensions.partialClone ALONE is
                                      refused only under a git older than 2.44, whose lazy fetch cannot be switched off
  Not refused (no command above runs them, and legitimate repos set them): alias.* (a builtin shadows an alias),
    merge.<n>.driver (needs a merge), diff.<n>.textconv|command and diff.external (need patch output), core.pager and pager.*
    (need a tty: every call here captures stdout), core.editor and sequence.editor (commit -m opens no editor),
    difftool|mergetool|browser|man.<n>.cmd, web.browser, trailer.<t>.cmd|command (need interpret-trailers or --trailer; no
    command passes one), include.path and includeIf (git expands them into the listing, so what they pull in is scanned as
    the including file's own keys), core.fsmonitor and core.hooksPath (GIT_NO_EXEC overrides them).
  The worktree-private config (config.worktree) holds only allowlisted keys (user.*, extensions.*, core.sparseCheckout*...).
  A nested repository is refused: a tracked gitlink whose directory holds a .git, and an untracked nested repo. `git add -A`
  starts `git status` inside a populated gitlink, which runs that repo's own clean filter (measured), and --ignore-submodules
  exists for neither add nor commit; the brief's plain `git status` does the same; an untracked nested repo becomes a
  populated gitlink with the preserve commit. A gitlink whose directory is empty, what `git worktree add` leaves for every
  submodule, is not refused: git never enters it.
  A command added to a vetted path means deriving its keys the same way; test/heimdall-agent-watchdog.test.sh W3f runs the
  set against the keys above.

Users: bin/heimdall-agy-hook (imports this module), bin/heimdall-agent-watchdog and bin/heimdall-agent-resume (source
hmd_worktree_trust.sh, which runs the `check` command below).

    hmd_worktree_trust.py check --tool NAME --repo DIR -- PATH
        exit 0 and the vetted realpath on stdout, or exit 1 with the refusal on stderr, prefixed by NAME
"""
import functools
import os
import re
import subprocess
import sys

# A candidate worktree's own git config may name a core.fsmonitor hook or a core.hooksPath dir, a signing program or a
# filter; none of those may ever run. `-c` cannot unset a key by pattern, so what it can name is overridden here and the
# rest is refused by scan_exec_key (below). GIT_CONFIG_NOSYSTEM drops /etc-level config (the user's own global stays).
# GIT_NO_LAZY_FETCH keeps a partial clone from fetching a missing object (git >= 2.44; an older git ignores it, which
# scan_exec_key accounts for). maintenance.auto and gc.auto keep `git commit` from ending in an auto gc, which would run
# gc.recentObjectsHook (maintenance.auto exists from git 2.29; before it, gc.auto is the only switch).
GIT_NO_EXEC = [
    "env", "GIT_CONFIG_NOSYSTEM=1", "GIT_NO_LAZY_FETCH=1", "git",
    "-c", "core.fsmonitor=", "-c", "core.hooksPath=/dev/null",
    "-c", "commit.gpgSign=false", "-c", "tag.gpgSign=false", "-c", "core.attributesFile=/dev/null",
    "-c", "diff.ignoreSubmodules=all", "-c", "status.submoduleSummary=false", "-c", "submodule.recurse=false",
    "-c", "maintenance.auto=false", "-c", "gc.auto=0",
]

# Keys (lowercased: git lowercases section and variable names) a command run in a vetted path can execute and that
# GIT_NO_EXEC cannot override. The module docstring says which command reaches each and why the keys left out are inert.
# core.fsmonitor and core.hooksPath are not here either: GIT_NO_EXEC overrides them, so a config that sets them is still
# usable.
EXEC_KEY = re.compile(
    r"^(filter\..+\.(clean|smudge|process)|gpg\.(.+\.)?program|gpg\.ssh\.defaultkeycommand|hook\..+\.command"
    r"|gc\..*recentobjectshook|core\.alternaterefscommand)$"
)
# A remote url, or the <base> of url.<base>.insteadOf (the replacement, so the url git ends up using), that opens with
# `<helper>::`: git runs git-remote-<helper> for it and, for ext::, takes the rest as a command line. The scheme characters
# are git's own (url.c is_urlschemechar: alphanumerics, then also + - .), and git compares them without regard to case.
HELPER_URL = re.compile(r"^[a-z0-9][a-z0-9+.-]*::", re.IGNORECASE)
REMOTE_URL_KEY = re.compile(r"^remote\..+\.(url|pushurl)$")
URL_REWRITE_KEY = re.compile(r"^url\.(.+)\.(insteadof|pushinsteadof)$")
# git honours GIT_NO_LAZY_FETCH from this release on; an older git ignores the variable and still lazy-fetches.
NO_LAZY_FETCH_FROM = (2, 44)
# Keys only a lazy fetch runs, and the config that makes git lazy-fetch: a promisor remote (a partial clone). Refused
# together, never alone.
TRANSPORT_KEY = re.compile(
    r"^(core\.(sshcommand|askpass|gitproxy)|credential\.(.+\.)?helper|uploadpack\.packobjectshook"
    r"|remote\..+\.(uploadpack|receivepack|vcs)|protocol\.(.+\.)?allow)$"
)
PROMISOR_KEY = re.compile(r"^(extensions\.partialclone|remote\..+\.(promisor|partialclonefilter))$")
# The only keys a worktree-private config (config.worktree) may hold. Anything else is refused, exec-capable or not:
# an allowlist cannot miss a command key nobody has listed yet.
WORKTREE_ALLOWED = re.compile(r"^(core\.sparsecheckout.*|core\.bare|core\.fsmonitor|core\.hookspath|user\..+|extensions\..+)$")
# Seconds the untracked listing of a checkout may take (the other git calls here get 3): it walks the whole worktree.
LISTING_TIMEOUT = 10


def _git_out(args, timeout=3):
    """stdout of a GIT_NO_EXEC git run, or None when git failed, timed out or is missing."""
    try:
        proc = subprocess.run(GIT_NO_EXEC + args, capture_output=True, text=True, errors="surrogateescape", timeout=timeout)
    except Exception:
        return None
    return proc.stdout if proc.returncode == 0 else None


def registered_linked_worktrees(repo_real):
    """Realpaths of the linked (non-main) worktrees git itself lists for repo_real; None when git cannot say."""
    # -z (git >= 2.36) ends every field with NUL, so a worktree path that holds a newline stays one field instead of
    # reading as a forged extra "worktree <path>" line; an older git fails here and nothing is trusted.
    out = _git_out(["-C", repo_real, "worktree", "list", "--porcelain", "-z"])
    if out is None:
        return None
    listed = [os.path.realpath(f[len("worktree "):]) for f in out.split("\0") if f.startswith("worktree ")]
    return set(listed[1:])  # git always lists the main worktree first


def git_common_dir(path):
    """Realpath of the git dir the checkout at path shares with the other worktrees of its repo; None when git cannot say."""
    out = _git_out(["-C", path, "rev-parse", "--path-format=absolute", "--git-common-dir"])
    out = out.rstrip("\n") if out is not None else ""
    return os.path.realpath(out) if out else None


def trusted_worktree(cand_dir, repo_dir, tool):
    """Realpath of cand_dir when it is a linked worktree of repo_dir that git lists and that shares its git common dir.

    None otherwise. A silent None means there was nothing to vet (no path, not a directory, or the repo's own checkout);
    every other refusal is logged on stderr as "<tool>: refusing <path>: <why>".
    """
    if not cand_dir or not isinstance(cand_dir, str) or not os.path.isdir(cand_dir):
        return None
    try:
        wt_real = os.path.realpath(cand_dir)
        repo_real = os.path.realpath(repo_dir) if repo_dir else ""
    except Exception:
        return None
    if not wt_real or not repo_real or wt_real == repo_real:
        return None

    def refuse(why):
        sys.stderr.write("%s: refusing %r: %s\n" % (tool, wt_real, why))
        return None

    registered = registered_linked_worktrees(repo_real)
    if registered is None:
        return refuse("git could not list the worktrees of %r (needs git >= 2.36)" % repo_real)
    if wt_real not in registered:
        return refuse("not a registered linked worktree of %r" % repo_real)
    repo_common = git_common_dir(repo_real)
    if repo_common is None or git_common_dir(wt_real) != repo_common:
        return refuse("its git common dir is not %r's" % repo_real)
    top = _git_out(["-C", wt_real, "rev-parse", "--show-toplevel"])
    if top is None or not top.strip() or os.path.realpath(top.strip()) != wt_real:
        return refuse("git does not report it as its own top level")
    found = scan_exec_key(wt_real)
    if found:
        return refuse(refusal_why(found))
    return wt_real


@functools.lru_cache(maxsize=1)
def git_stops_lazy_fetch():
    """True when the git on PATH honours GIT_NO_LAZY_FETCH (NO_LAZY_FETCH_FROM and later); False for an older git, and when
    git does not say (fail closed). The same `git` GIT_NO_EXEC and hmd_worktree_trust_git run."""
    try:
        out = subprocess.run(["git", "--version"], capture_output=True, text=True, timeout=3).stdout
    except Exception:
        return False
    found = re.match(r"git version (\d+)\.(\d+)", out)
    return bool(found) and (int(found.group(1)), int(found.group(2))) >= NO_LAZY_FETCH_FROM


def transport_helper(key, value):
    """The helper a local config entry's url names (ext, fd, hg ...); "" when the entry is no url or an ordinary one.

    key is lowercased; value is what the entry holds. A remote's url and pushurl are read from the value, url.<base>.insteadOf
    and pushInsteadOf from <base>, the replacement git ends up connecting to.
    """
    if REMOTE_URL_KEY.match(key):
        url = value
    else:
        rewrite = URL_REWRITE_KEY.match(key)
        url = rewrite.group(1) if rewrite else ""
    found = HELPER_URL.match(url)
    return found.group(0)[:-2] if found else ""


def scan_exec_key(path):
    """First thing about the checkout at path that would make the git commands run there execute code; "" when none.

    A config key comes back as itself (lowercased), anything else as "<what>": a transport helper url, a nested repository,
    a partial clone's transport key (or a promisor remote under a git whose lazy fetch cannot be switched off), or a config,
    index or listing git could not give (fail closed). Which keys and why: module docstring.
    Scopes scanned: the repo-shared config (local: .git/config, writable from any linked worktree, and every file it
    includes) against EXEC_KEY and the transport helper urls, and the worktree-private config (config.worktree) against the
    WORKTREE_ALLOWED allowlist. The user's own system and global config and -c overrides are not scanned.
    """
    out = _git_out(["-C", path, "config", "--list", "--show-scope", "--show-origin", "-z"])
    if out is None:
        return "<unreadable config>"
    fields = out.split("\0")
    if fields and fields[-1] == "":
        fields.pop()
    if len(fields) % 3:
        return "<unreadable config>"
    promisor, transport = False, ""
    for scope, origin, entry in zip(fields[0::3], fields[1::3], fields[2::3]):
        key, _, value = entry.partition("\n")
        key = key.lower()
        if scope == "worktree" and not WORKTREE_ALLOWED.match(key):
            return key
        if scope != "local":
            continue
        if EXEC_KEY.match(key):
            return key
        helper = transport_helper(key, value)
        if helper:
            return "<%s names the transport helper %r, which runs a program>" % (key, helper)
        promisor = promisor or bool(PROMISOR_KEY.match(key))
        transport = transport or (key if TRANSPORT_KEY.match(key) else "")
    if promisor and transport:
        return "<%s, which a partial clone's lazy fetch would run>" % transport
    if promisor and not git_stops_lazy_fetch():
        return (
            "<a promisor remote is set (a partial clone) and this git ignores GIT_NO_LAZY_FETCH (it needs git >= %d.%d), "
            "so a lazy fetch cannot be switched off>" % NO_LAZY_FETCH_FROM
        )
    return _nested_repo(path)


def _nested_repo(path):
    """"<what>" for the first nested git repository under the checkout at path that git would enter; "" when none."""
    index = _git_out(["-C", path, "ls-files", "-s", "-z"])
    if index is None:
        return "<unreadable index>"
    for entry in index.split("\0"):
        mode_and_object, _, name = entry.partition("\t")
        if mode_and_object.startswith("160000 ") and os.path.lexists(os.path.join(path, name, ".git")):
            return "<populated gitlink %r (a nested git repository)>" % name
    # Without --directory, ls-files --others names an untracked directory only when git treats it as a nested repository.
    untracked = _git_out(["-C", path, "ls-files", "--others", "--exclude-standard", "-z"], timeout=LISTING_TIMEOUT)
    if untracked is None:
        return "<unreadable worktree listing>"
    for name in untracked.split("\0"):
        if name.endswith("/"):
            return "<untracked nested git repository %r>" % name
    return ""


def refusal_why(found):
    """The reason a refusal logs for a non-empty scan_exec_key result: a config key, or "<what>" for everything else."""
    if found.startswith("<"):
        return "git cannot run safely there: %s" % found[1:-1]
    return "its git config sets %s, which makes git run a command" % found


def safe_git(path, tool, args, **kw):
    """Re-scan path's checkout, then run GIT_NO_EXEC git there; None (logged) when the scan refuses or git cannot run.

    Closes the window between the gate in trusted_worktree and each git call that can run a configured command
    (add, commit, status): an agent that is still alive could rewrite its config in between.
    """
    found = scan_exec_key(path)
    if found:
        sys.stderr.write("%s: refusing %r: %s\n" % (tool, path, refusal_why(found)))
        return None
    try:
        return subprocess.run(GIT_NO_EXEC + ["-C", path] + list(args), **kw)
    except Exception:
        return None


def _cli(argv):
    import argparse

    ap = argparse.ArgumentParser(prog="hmd_worktree_trust", description="Vet a worktree path that came out of a record.")
    sub = ap.add_subparsers(dest="cmd", required=True)
    chk = sub.add_parser("check", help="print the realpath and exit 0 when PATH is a linked worktree of REPO, else exit 1")
    chk.add_argument("--tool", required=True, help="name that prefixes the refusal line on stderr")
    chk.add_argument("--repo", required=True)
    chk.add_argument("path")
    rs = sub.add_parser("rescan", help="exit 0 when git would run nothing configured in the checkout at PATH, else exit 1")
    rs.add_argument("--tool", required=True)
    rs.add_argument("path")
    args = ap.parse_args(argv)

    if args.cmd == "rescan":
        found = scan_exec_key(args.path)
        if found:
            sys.stderr.write("%s: refusing %r: %s\n" % (args.tool, args.path, refusal_why(found)))
        return 1 if found else 0

    if not args.path or not os.path.isdir(args.path):
        sys.stderr.write("%s: refusing %r: not a directory\n" % (args.tool, args.path))
        return 1
    if os.path.realpath(args.path) == os.path.realpath(args.repo):
        sys.stderr.write("%s: refusing %r: it is the repo's own checkout\n" % (args.tool, args.path))
        return 1
    real = trusted_worktree(args.path, args.repo, args.tool)
    if real is None:
        return 1
    if "\n" in real:
        sys.stderr.write("%s: refusing %r: its path holds a newline\n" % (args.tool, real))
        return 1
    sys.stdout.write(real + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(_cli(sys.argv[1:]))
