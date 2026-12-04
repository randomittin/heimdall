#!/usr/bin/env bash
# hmd_worktree_trust.sh — sourced by the shell tools that act on a worktree path taken from a record (agent meta.json,
# agy-subagents/*.json, a transcript's cwd, a .claude/worktrees/agent-* glob). The gate itself is bin/lib/hmd_worktree_trust.py,
# the same one bin/heimdall-agy-hook imports; its docstring lists what a path must prove.
#
#   hmd_worktree_trust_check <tool> <repo> <path>   vetted realpath on stdout and exit 0, or exit 1 with the refusal on stderr
#   hmd_worktree_trust_git <git args...>            git with core.fsmonitor and core.hooksPath neutralised: run EVERY git call
#                                                   that touches such a path through it, so the path's own config runs nothing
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

hmd_worktree_trust_git() { git -c core.fsmonitor= -c core.hooksPath=/dev/null "$@"; }
