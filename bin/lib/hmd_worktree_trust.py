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
  - its git config names no command git would run (scan_exec_key): the repo-shared config (writable from any linked
    worktree) sets no filter.*.clean/smudge/process, diff.external/textconv, core.pager/editor/sshCommand, gpg program or
    defaultKeyCommand, credential helper, include and the like; the worktree-private config (config.worktree) holds only
    allowlisted keys (user.*, extensions.*, core.sparseCheckout*...). git's `-c` cannot unset a key by pattern
    (filter.<name> is arbitrary), so a list of overrides can never be complete: the gate reads the config git will use
    and refuses (fail closed). safe_git repeats the scan right before each git call that may run a configured command.
Every git call made here, and every git call a caller makes in a vetted path, runs with GIT_NO_EXEC so a worktree's own
config (a registered worktree can carry a private one through extensions.worktreeConfig) executes nothing.

Users: bin/heimdall-agy-hook (imports this module), bin/heimdall-agent-watchdog and bin/heimdall-agent-resume (source
hmd_worktree_trust.sh, which runs the `check` command below).

    hmd_worktree_trust.py check --tool NAME --repo DIR -- PATH
        exit 0 and the vetted realpath on stdout, or exit 1 with the refusal on stderr, prefixed by NAME
"""
import os
import re
import subprocess
import sys

# A candidate worktree's own git config may name a core.fsmonitor hook or a core.hooksPath dir, a signing program or a
# filter; none of those may ever run. `-c` cannot unset a key by pattern, so what it can name is overridden here and the
# rest is refused by scan_exec_key (below). GIT_CONFIG_NOSYSTEM drops /etc-level config (the user's own global stays).
GIT_NO_EXEC = [
    "env", "GIT_CONFIG_NOSYSTEM=1", "git",
    "-c", "core.fsmonitor=", "-c", "core.hooksPath=/dev/null",
    "-c", "commit.gpgSign=false", "-c", "tag.gpgSign=false", "-c", "core.attributesFile=/dev/null",
    "-c", "diff.ignoreSubmodules=all", "-c", "status.submoduleSummary=false", "-c", "submodule.recurse=false",
]

# Keys whose value git runs as a command (lowercased: git lowercases section and variable names). core.fsmonitor and
# core.hooksPath are not here: GIT_NO_EXEC overrides them, so a config that sets them is still usable.
EXEC_KEY = re.compile(
    r"^(filter\..+\.(clean|smudge|process)|diff\.external|diff\..+\.(textconv|command)|merge\..+\.driver"
    r"|(difftool|mergetool)\..+\.cmd|core\.(pager|editor|sshcommand|askpass|gitproxy)|pager\..+|sequence\.editor"
    r"|gpg\.(.+\.)?program|gpg\.ssh\.defaultkeycommand|credential\.(.+\.)?helper|uploadpack\.packobjectshook"
    r"|remote\..+\.(uploadpack|receivepack|vcs)|(browser|man)\..+\.cmd|web\.browser|trailer\..+\.cmd"
    r"|include\.path|includeif\..+\.path|alias\..+)$"
)
# The only keys a worktree-private config (config.worktree) may hold. Anything else is refused, exec-capable or not:
# an allowlist cannot miss a command key nobody has listed yet.
WORKTREE_ALLOWED = re.compile(r"^(core\.sparsecheckout.*|core\.bare|core\.fsmonitor|core\.hookspath|user\..+|extensions\..+)$")


def _git_out(args):
    """stdout of a GIT_NO_EXEC git run, or None when git failed, timed out or is missing."""
    try:
        proc = subprocess.run(GIT_NO_EXEC + args, capture_output=True, text=True, timeout=3)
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
    exec_key = scan_exec_key(wt_real)
    if exec_key:
        return refuse("its git config sets %s, which makes git run a command" % exec_key)
    return wt_real


def scan_exec_key(path):
    """First key that lets the config git reads for the checkout at path run code; "" when none.

    Scopes scanned: the repo-shared config (local: .git/config, writable from any linked worktree, and every file it
    includes) against EXEC_KEY, and the worktree-private config (config.worktree) against the WORKTREE_ALLOWED
    allowlist. The user's own system and global config and -c overrides are not scanned. The real repo's local config
    holds no EXEC_KEY, so this refuses nothing legitimate. An unreadable config is refused too ("<unreadable config>").
    """
    # A gitlink (mode 160000) is a nested repository whose own config git could be pointed into; it is never scanned,
    # so a worktree holding one is refused outright (the real repo has none).
    tree = _git_out(["-C", path, "ls-files", "-s"])
    if tree is None:
        return "<unreadable index>"
    if any(line.startswith("160000 ") for line in tree.split("\n")):
        return "<submodule gitlink in the index>"
    out = _git_out(["-C", path, "config", "--list", "--show-scope", "--show-origin", "-z"])
    if out is None:
        return "<unreadable config>"
    fields = out.split("\0")
    if fields and fields[-1] == "":
        fields.pop()
    if len(fields) % 3:
        return "<unreadable config>"
    for scope, origin, entry in zip(fields[0::3], fields[1::3], fields[2::3]):
        key = entry.split("\n", 1)[0].lower()
        if scope == "worktree" and not WORKTREE_ALLOWED.match(key):
            return key
        if scope == "local" and EXEC_KEY.match(key):
            return key
    return ""


def safe_git(path, tool, args, **kw):
    """Re-scan path's config, then run GIT_NO_EXEC git there; None (logged) when the scan refuses or git cannot run.

    Closes the window between the gate in trusted_worktree and each git call that can run a configured command
    (add, commit, status): an agent that is still alive could rewrite its config in between.
    """
    key = scan_exec_key(path)
    if key:
        sys.stderr.write("%s: refusing %r: its git config sets %s, which makes git run a command\n" % (tool, path, key))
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
    rs = sub.add_parser("rescan", help="exit 0 when the config of the checkout at PATH names no command git would run, else exit 1")
    rs.add_argument("--tool", required=True)
    rs.add_argument("path")
    args = ap.parse_args(argv)

    if args.cmd == "rescan":
        key = scan_exec_key(args.path)
        if key:
            sys.stderr.write("%s: refusing %r: its git config sets %s, which makes git run a command\n" % (args.tool, args.path, key))
        return 1 if key else 0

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
