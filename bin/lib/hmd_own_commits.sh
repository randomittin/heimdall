#!/usr/bin/env bash
# bin/lib/hmd_own_commits.sh DIR [REPO] -- which of the commits checked out in the clone DIR are the person's own, and in no release.
#
# An update puts a release in the place of the last one and removes the files it dropped. A commit of the person's that is taken for a release is lost that way, with the keys and
# records it tracks. So a commit is a release's only when REPO, the repository releases come from (a URL or a path; DIR's origin when it is not given), says so: it is in the history
# of REPO's main, or of a release tag there (v1.2.3). Nothing else is proof, because each of these can be the person's own: another branch or tag of REPO's, a pull request, a tag, a
# branch or a remote in DIR, what DIR fetched last, and the commit where a shallow history is cut off.
#
# Prints `none`, or one line for each commit of the person's, the newest first: its id, then the ids of its parents (no parent: a first commit, or one where the history is cut off).
# Exit 1, with nothing on stdout, when REPO or git cannot say, or not within HMD_OWN_COMMITS_TIMEOUT_S seconds (300: a week of main is some 20 MB, minutes on a slow line): the caller then
# takes what is checked out for the person's. Nothing in DIR is changed.
#
# This is the only copy of the rule. bin/heimdall-autoupdate (hmd update and the background update) and bin/lib/hmd_reinstall.py run this file; install.sh runs the one in the release
# it has just fetched, on stdin.
set -uo pipefail

LIMIT="${HMD_OWN_COMMITS_TIMEOUT_S:-300}"; case "$LIMIT" in ''|0*|*[!0-9]*|??????*) LIMIT=300 ;; esac
SECONDS=0
WORK=""
trap '[ -z "$WORK" ] || rm -rf "$WORK"' EXIT

# git ARGS...: every git call in this file. Git can start git without end: a clone made without some of its objects (a partial one, `git clone --filter`) fetches what is missing from
# inside any command, and when it comes from a repository whose history is cut off, each such fetch starts the next, until the account can start no process. That cannot happen here:
#   * The only clone made here is not partial: it has main's history from a date on, and all of that. DIR may be a partial one, so it is told not to fetch (GIT_NO_LAZY_FETCH, for git
#     2.44 and later), and what reads its commits is run `offline`, where no git can. ls-remote reads none.
#   * Git gets what is left of LIMIT, all calls taken together. Then it is ended with all that it started, as when this run is told to stop: status 124, which git itself never gives.
#     It has a session of its own for that, and so no terminal to ask anything on. Without perl there is no limit, as in bin/heimdall-checkpoint.
git() {
  local left=$(( LIMIT - SECONDS ))
  [ "$left" -gt 0 ] || return 124
  if ! command -v perl >/dev/null 2>&1; then command git "$@"; return; fi
  perl -e '
    use POSIX ();
    my ($left, @run) = @ARGV;
    my $leader;
    my $end = sub {
      my $why = shift;
      kill KILL => $leader if $leader;              # it may not have its session yet
      for (1 .. 300) {                              # one that is being started right now misses a signal, so: again, until nobody is left to get it
        $leader && kill(KILL => -$leader) or last;
        waitpid $leader, POSIX::WNOHANG();
        select undef, undef, undef, 0.01;
      }
      if ($why eq "ALRM") { print STDERR "git gave no answer in time\n"; exit 124 }
      $SIG{$why} = "DEFAULT";
      kill $why => $$;                              # whoever started this sees what stopped it, and stops as well
    };
    $SIG{ALRM} = $end;
    ($SIG{$_} || "") eq "IGNORE" or $SIG{$_} = $end for qw(HUP INT TERM);
    defined($leader = fork) or exit 124;
    if (!$leader) { POSIX::setsid(); exec { $run[0] } @run; POSIX::_exit(127) }
    alarm $left;
    waitpid $leader, 0;
    exit($? & 127 ? 124 : $? >> 8);
  ' "$left" git "$@"
}
offline() { GIT_ALLOW_PROTOCOL=none "$@"; }   # offline git ARGS...: git with every way to another repository closed

# beyond DIR OPTION...: rev-list OPTION... of the commits checked out in DIR that are not in the history of the ones on stdin (one on a line, its id first). One that DIR does not have
# says nothing.
beyond() { local dir="$1"; shift; awk 'NF { print "^" $1 }' | offline git -C "$dir" rev-list "$@" --ignore-missing --stdin HEAD; }

main() {
  local dir="${1:?the clone to look at}" repo="${2:-}" releases since clone history own
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE   # each sends git somewhere other than DIR
  export GIT_TERMINAL_PROMPT=0 GIT_NO_LAZY_FETCH=1
  if offline git -C "$dir" symbolic-ref -q HEAD >/dev/null; then
    offline git -C "$dir" rev-parse -q --verify HEAD >/dev/null
    if [ "$?" -eq 1 ]; then echo none; return 0; fi   # git's own "no such commit", and no other failure: nothing was ever checked out
  fi
  offline git -C "$dir" rev-parse -q --verify 'HEAD^{commit}' >/dev/null || return 1
  if [ -z "$repo" ]; then repo="$(offline git -C "$dir" remote get-url origin)" || return 1; fi

  releases="$(git -C "$dir" ls-remote -- "$repo" refs/heads/main 'refs/tags/v*')" || return 1
  releases="$(printf '%s\n' "$releases" | awk '$2 == "refs/heads/main" || $2 ~ /^refs\/tags\/v[0-9]+[.][0-9]+[.][0-9]+(\^[{][}])?$/')" || return 1
  own="$(printf '%s\n' "$releases" | beyond "$dir" --parents)" || return 1
  # What is left can still be main's: an install of main stands on a commit that main has moved on from, and only main's history names it. It is fetched, and not into DIR, from the date
  # of the oldest of these commits and the ones they are made on, less a day for clocks that disagree. (Git reads a number of 9 digits as seconds, a smaller one as a date.) A repository
  # whose own history is cut off cannot give a part of it: then all it has.
  case "${own:+$releases}" in *refs/heads/main*)
    since="$(printf '%s\n' "$releases" | beyond "$dir" --timestamp --boundary |
      awk 'NR == 1 || $1 < first { first = $1 } END { print (first > 100086400 ? first - 86400 : 100000000) }')" || return 1
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/hmd-main.XXXXXX")" || return 1
    clone=(clone --quiet --bare --no-filter --single-branch --branch main)
    git "${clone[@]}" --shallow-since="$since" -- "$repo" "$WORK/main" || git "${clone[@]}" -- "$repo" "$WORK/main" || return 1
    history="$(offline git -C "$WORK/main" rev-list refs/heads/main)" || return 1
    own="$(printf '%s\n' "$releases" "$history" | beyond "$dir" --parents)" || return 1 ;;
  esac
  printf '%s\n' "${own:-none}"
}

main "$@" </dev/null
