#!/usr/bin/env bash
# bin/lib/hmd_own_commits.sh DIR [REPO] -- which of the commits checked out in the clone DIR are the person's own, and in no release.
#
# An update puts a release in the place of the last one and removes the files it dropped. A commit of the person's that is taken for a release is lost that way, with the keys and
# records it tracks. So a commit is a release's only when REPO, the repository releases come from (a URL or a path; DIR's origin when it is not given), says so: it is in the history
# of REPO's main, or of a release tag there (v1.2.3). Nothing else is proof, because each of these can be the person's own: another branch or tag of REPO's, a pull request, a tag, a
# branch or a remote in DIR, what DIR fetched last, and the commit where a shallow history is cut off.
#
# Prints `none`, or one line for each commit of the person's, the newest first: its id, then the ids of its parents (no parent: a first commit, or one where the history is cut off).
# Exit 1, with nothing on stdout, when REPO or git cannot say: the caller then takes what is checked out for the person's. Nothing in DIR is changed.
#
# This is the only copy of the rule. bin/heimdall-autoupdate (hmd update and the background update) and bin/lib/hmd_reinstall.py run this file; install.sh runs the one in the release
# it has just fetched, on stdin.
set -uo pipefail

WORK=""
trap '[ -z "$WORK" ] || rm -rf "$WORK"' EXIT

# beyond DIR: the commits checked out in DIR that are not in the history of the ones on stdin (one on a line, its id first). One that DIR does not have says nothing.
beyond() { awk 'NF { print "^" $1 }' | git -C "$1" rev-list --parents --ignore-missing --stdin HEAD; }

main() {
  local dir="${1:?the clone to look at}" repo="${2:-}" releases history own
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE   # each sends git somewhere other than DIR
  export GIT_TERMINAL_PROMPT=0
  if git -C "$dir" symbolic-ref -q HEAD >/dev/null && ! git -C "$dir" rev-parse -q --verify HEAD >/dev/null; then echo none; return 0; fi   # nothing was ever checked out
  git -C "$dir" rev-parse -q --verify 'HEAD^{commit}' >/dev/null || return 1
  if [ -z "$repo" ]; then repo="$(git -C "$dir" remote get-url origin)" || return 1; fi

  releases="$(git -C "$dir" ls-remote -- "$repo" refs/heads/main 'refs/tags/v*')" || return 1
  releases="$(printf '%s\n' "$releases" | awk '$2 == "refs/heads/main" || $2 ~ /^refs\/tags\/v[0-9]+[.][0-9]+[.][0-9]+(\^[{][}])?$/')" || return 1
  own="$(printf '%s\n' "$releases" | beyond "$dir")" || return 1
  # What is left can still be main's: an install of main stands on a commit that main has moved on from, and only main's history names it. The commits alone are fetched, and not into DIR.
  case "${own:+$releases}" in *refs/heads/main*)
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/hmd-main.XXXXXX")" || return 1
    git clone --quiet --bare --single-branch --branch main --filter=tree:0 -- "$repo" "$WORK/main" || return 1
    history="$(git -C "$WORK/main" rev-list refs/heads/main)" || return 1
    own="$(printf '%s\n' "$releases" "$history" | beyond "$dir")" || return 1 ;;
  esac
  printf '%s\n' "${own:-none}"
}

main "$@" </dev/null
