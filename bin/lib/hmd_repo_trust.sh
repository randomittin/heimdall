#!/usr/bin/env bash
# hmd_repo_trust.sh: the shell door to hmd_repo_trust.py, which says what counts as a yes, where it is kept and why. Sourced; bash 3.2, safe under `set -eu`.
#   hmd_repo_trusted DIR         0 only when the repository that holds DIR is trusted. No python3 or any failure: not trusted.
#   hmd_repo_is_own DIR          0 when hmd itself runs from that repository
#   hmd_repo_trust_where DIR     the main checkout of the repository that holds DIR (DIR itself without one)
#   hmd_repo_trust_note DIR      the one line about what is left out, on stderr, at most once per session. Never fails.
#   hmd_repo_trust_fence         stdin (text from the repository's files) as labelled project notes for a prompt; nothing when that fails.
#   hmd_repo_trust_ask DIR       the launcher's question, at a terminal, while there is no answer. Never fails; ask hmd_repo_trusted for the outcome.
#                                HMD_REPO_TRUST_SHOWN=1 once the question has been on the screen.
#   hmd_repo_trust_hooks DIR     hooks hmd installed in that repository move to where the answer puts them. Nothing else is touched. Never fails.
#   hmd_repo_trust_settle DIR    the start of a session, with the launcher or without it. 0: trusted, nothing is touched. Not trusted: git no longer takes its hooks from
#                                the folder hmd uses in a trusted repository, which this one's configuration or an earlier version may have switched on: 1, or 2 when that failed.
#   hmd_repo_trust_new DIR       a yes for a repository hmd has just made, while it is still empty. Never fails.
#   hmd_repo_trust_moved DIR OLD the answer for OLD (as hmd_repo_trust_where gave it) follows a repository hmd has just renamed to DIR. Never fails.
#   hmd_repo_trust_cmd [ARG]     `hmd trust`
#   hmd_repo_hmd_hooks DIR PATH  0 when PATH, as core.hooksPath has it, is a folder hmd keeps its git hooks in, in that repository or outside it
#   hmd_repo_git DIR [asked]     from here on the git commands of this script, and of everything it starts, take no program from the settings of the repository that holds
#                                DIR, unless it is trusted (hmd_repo_git.py). HMD_REPO_GIT says which: trusted, or held. Never fails: without an answer git does not run.
#                                asked: the person has asked for what follows, so git may fetch an object that is missing.
#   hmd_repo_holds DIR FILE      0 when FILE, at the top of that repository, is no link that leads out of it or into its git directory
_HMD_REPO_TRUST_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_hmd_repo_trust() { python3 -I -B "$_HMD_REPO_TRUST_LIB/hmd_repo_trust.py" "$@"; }

hmd_repo_trusted() { _hmd_repo_trust check --repo "${1:-.}" >/dev/null 2>&1 || return 1; }

hmd_repo_is_own() { _hmd_repo_trust own --repo "${1:-.}" >/dev/null 2>&1 || return 1; }

hmd_repo_holds() { [ ! -L "$2" ] || _hmd_repo_trust holds --repo "$1" --file "$2" >/dev/null 2>&1 || return 1; }

hmd_repo_hmd_hooks() { _hmd_repo_trust hooks --repo "$1" --value "$2" >/dev/null 2>&1 || return 1; }

hmd_repo_git() {
  local lines
  if lines="$(python3 -I -B -S "$_HMD_REPO_TRUST_LIB/hmd_repo_git.py" "${1:-.}" ${2:+"$2"} 2>/dev/null)"; then
    eval "$lines"
  else
    HMD_REPO_GIT=held; export GIT_CONFIG_PARAMETERS="'"
  fi
}

hmd_repo_trust_where() { _hmd_repo_trust where --repo "${1:-.}" 2>/dev/null || printf '%s\n' "${1:-.}"; }

hmd_repo_trust_note() { _hmd_repo_trust note --repo "${1:-.}" || return 0; }

hmd_repo_trust_fence() { _hmd_repo_trust fence 2>/dev/null || return 0; }

hmd_repo_trust_new() { _hmd_repo_trust grant --repo "$1" --source new 2>/dev/null || return 0; }

hmd_repo_trust_moved() { _hmd_repo_trust moved --repo "$1" --from "$2" 2>/dev/null || return 0; }

_hmd_repo_trust_refresh() {   # heimdall-init knows where the hooks go
  local init="$_HMD_REPO_TRUST_LIB/../heimdall-init"
  [ -x "$init" ] || return 0
  ( cd "$1" && "$init" --refresh-hooks >/dev/null ) && return 0
  printf '  hmd: the git hooks could not be refreshed; run: hmd init\n' >&2
  return 1
}

hmd_repo_trust_hooks() { _hmd_repo_trust_refresh "$1" || return 0; }

hmd_repo_trust_settle() {
  if hmd_repo_trusted "$1"; then return 0; fi
  _hmd_repo_trust_refresh "$1" || return 2
  return 1
}

hmd_repo_trust_ask() {
  local repo="${1:-.}" yes=0
  [ "${HMD_TRUST_ASKED:-0}" != 1 ] && [ "${HMD_RELAUNCH_QUIET:-0}" != 1 ] && [ "${HEIMDALL_NO_INTRO:-0}" != 1 ] || return 0
  { [ -t 0 ] && [ -t 1 ] && [ "${TERM:-dumb}" != dumb ] && type hmd_select >/dev/null 2>&1; } || return 0
  [ "$(_hmd_repo_trust state --repo "$repo" 2>/dev/null)" = ask ] || return 0
  HMD_REPO_TRUST_SHOWN=1
  printf '\n  Do you trust this repository?  %s\n\n' "$(hmd_repo_trust_where "$repo")"
  printf '  hmd can use the files it brings: its linters, git hooks and checks, which run on your computer as you, its planning notes,\n'
  printf '  and its settings for where your code and prompts go (fallback routing, choice of AI).\n'
  printf '  Say yes only if you know where the repository comes from.\n'
  printf '  With a no, hmd works without them. Change the answer any time: hmd trust, hmd trust --revoke\n\n'
  hmd_select 0 "" "No, leave them out" "Yes, I trust this repository" || return 0
  [ "${HMD_SELECT_ABORTED:-1}" = 0 ] || return 0      # Esc is no answer: ask again at the next launch
  if [ "${HMD_SELECT_INDEX:-0}" = 1 ]; then
    _hmd_repo_trust grant --repo "$repo" --source person && yes=1
  else
    _hmd_repo_trust revoke --repo "$repo" || return 0
  fi
  hmd_repo_trust_hooks "$repo"
  [ "$yes" = 0 ] || printf '  Trusted. To take it back: hmd trust --revoke\n\n'
  return 0
}

hmd_repo_trust_cmd() {
  local rc=0
  if [ $# -gt 1 ]; then set -- "$*"; fi
  case "${1:-}" in
    --status) _hmd_repo_trust status || rc=$?; return "$rc" ;;
    '')       _hmd_repo_trust grant --source person || rc=$? ;;
    --revoke) _hmd_repo_trust revoke || rc=$? ;;
    -h|--help|help)
      printf '%s\n' \
        "Usage: hmd trust             Trust this repository: hmd may use its own linters, git hooks, checks, planning notes, fallback routing and choice of AI" \
        "       hmd trust --revoke    Take that back" \
        "       hmd trust --status    Say whether it is trusted, and why (exit 0 trusted, 1 not)" \
        "" \
        "The answer covers this repository and its worktrees, on this computer. A yes needs a terminal. Without one hmd works and leaves those files out;" \
        "its own stub, secret and push guards run either way."
      return 0 ;;
    *) printf '  Error: hmd trust: unknown argument: %s (expected: --revoke | --status)\n' "$1" >&2; return 2 ;;
  esac
  [ "$rc" -eq 0 ] || return "$rc"
  hmd_repo_trust_hooks .
  _hmd_repo_trust status || true
}
