#!/usr/bin/env bash
# hmd_worktree_trust.sh — sourced by the shell tools that act on a worktree path taken from a record (agent meta.json,
# agy-subagents/*.json, a transcript's cwd, a .claude/worktrees/agent-* glob). The gate itself is bin/lib/hmd_worktree_trust.py,
# the same one bin/heimdall-agy-hook imports; its docstring lists what a path must prove.
#
#   hmd_worktree_trust_check <tool> <repo> <path>   vetted realpath on stdout and exit 0, or exit 1 with the refusal on stderr
#   hmd_worktree_trust_git <git args...>            git with core.fsmonitor and core.hooksPath neutralised and the checkout re-scanned (its config,
#                                                   nested repos): run EVERY git call that touches such a path through it, so
#                                                   nothing the path's own config or a repo inside it names runs
#
# Fails closed: no python, or any error, is a refusal. Names are namespaced hmd_worktree_trust_* (cf. bin/lib/hmd_disk_floor.sh).
_HMD_WT_TRUST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"

hmd_worktree_trust_check() {
  local tool="${1:-}" repo="${2:-}" path="${3:-}" py
  py="$(command -v python3 2>/dev/null || command -v python 2>/dev/null || true)"
  if [ -z "$py" ]; then
    echo "$tool: refusing '$path': python3 is required to vet a worktree path" >&2
    return 1
  fi
  "$py" "$_HMD_WT_TRUST_DIR/hmd_worktree_trust.py" check --tool "$tool" --repo "$repo" -- "$path"
}

# Re-scans the checkout named by `-C <dir>` (its config, the repos nested in it) right before git runs there (an agent still
# alive could rewrite either after the gate), except for rev-parse, which runs no configured command; a refusal is one stderr
# line and exit 1. GIT_NO_LAZY_FETCH keeps a partial clone from running a transport command to fetch a missing object (git >= 2.44;
# the scan refuses a promisor remote under an older git). maintenance.auto and gc.auto keep `git commit` from ending in an auto
# gc, which would run gc.recentObjectsHook. The flags are GIT_NO_EXEC's in hmd_worktree_trust.py: keep the two lists the same.
hmd_worktree_trust_git() {
  if [ "${1:-}" = "-C" ] && [ "${3:-}" != "rev-parse" ]; then
    local py
    py="$(command -v python3 2>/dev/null || command -v python 2>/dev/null || true)"
    [ -n "$py" ] && "$py" "$_HMD_WT_TRUST_DIR/hmd_worktree_trust.py" rescan --tool "${HMD_WT_TRUST_TOOL:-hmd_worktree_trust}" -- "$2" || return 1
  fi
  GIT_CONFIG_NOSYSTEM=1 GIT_NO_LAZY_FETCH=1 git -c core.fsmonitor= -c core.hooksPath=/dev/null -c commit.gpgSign=false -c tag.gpgSign=false \
    -c core.attributesFile=/dev/null \
    -c diff.ignoreSubmodules=all -c status.submoduleSummary=false -c submodule.recurse=false \
    -c maintenance.auto=false -c gc.auto=0 "$@"
}
