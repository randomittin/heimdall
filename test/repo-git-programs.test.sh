#!/usr/bin/env bash
# test/repo-git-programs.test.sh: a git command hmd runs by itself starts no program that a repository names in its own settings, unless the person trusts it.
# budget: 60  (why: the roster and the helper in repositories that name a program everywhere git takes one)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=test/lib/repo-trust-fixture.sh
. "$ROOT/test/lib/repo-trust-fixture.sh"
export TMPDIR="$W/tmp"; mkdir -p "$TMPDIR"
build_upstream "$W/upstream"
nothing_ran() { [ ! -s "$RAN" ] || { sort "$RAN" | uniq -c; return 1; }; }
own() { # own REPO COMMAND...: a shell script of hmd's that runs COMMAND in REPO after asking for the environment there
  local repo="$1"; shift
  touch "$repo/bin/foo"       # git compares the contents again, through a filter if there is one
  ( cd "$repo" && . "$ROOT/bin/lib/hmd_repo_trust.sh" && hmd_repo_git "$repo" && "$@" ) >"$W/out" 2>"$W/err"
}

echo "== the repositories here do name programs =="
fresh_clone armed; A="$W/armed"; arm "$A"; ran_reset
git -C "$A" status >"$W/out" 2>&1; git -C "$A" log -1 >"$W/out" 2>&1; git -C "$A" diff >"$W/out" 2>&1
git -C "$A" -c diff.external= log -1 -p >"$W/out" 2>&1; git -C "$A" fetch >"$W/out" 2>&1; git -C "$A" checkout -q -b side >"$W/out" 2>&1
for n in git-fsmonitor git-hook git-clean git-process git-external git-textconv git-gpg git-uploadpack git-nested hook-post-index-change hook-post-checkout; do
  want "git runs $n when a person asks" ran "$n"
done
fresh_clone partly; partial "$W/partly"; ran_reset
git -C "$W/partly" log --all >"$W/out" 2>&1
want    "a missing object is fetched with the program named there" ran git-fetch

echo "== a script that asked for the environment first =="
ran_reset
for c in "status --porcelain" "diff --name-only HEAD" "diff --no-ext-diff" "diff --stat" "log -1 -p" "log --all --format=%G?" "ls-files --others --exclude-standard" "show --stat HEAD" "stash list" \
         "fetch -q" "worktree list" "branch --no-merged HEAD" "check-ignore src" "describe --all --dirty"; do
  # shellcheck disable=SC2086  # the words of a git command
  own "$A" git $c
  want "git $c" nothing_ran
  ran_reset
done
own "$A" git status --porcelain
want    "and git still tells what has changed" grep -q '^ M src/a.js' "$W/out"
own "$A" git diff --no-ext-diff -- src/a.js
want    "and how" grep -q '^+const b = 2;' "$W/out"
own "$A" git diff
want    "a patch through the repository's own program fails instead of saying nothing" grep -q 'external diff died' "$W/err"
own "$W/partly" git log --all
want    "nothing is fetched there" nothing_ran
fresh_clone odd; printf '[filter "a=b"]\n\tclean = %s\n' "$W/programs/clean" >> "$W/odd/.git/config"; printf '* filter=a=b\n' > "$W/odd/.git/info/attributes"; printf 'x\n' >> "$W/odd/src/a.js"
own "$W/odd" git status
want    "where a program cannot be switched off, git does not run" nothing_ran
wantnot "and says so" own "$W/odd" git status

echo "== the person's own settings =="
marker "$W/programs/mine" mine; printf '[filter "f"]\n\tclean = %s\n[filter "own"]\n\tclean = %s\n' "$W/programs/mine" "$W/programs/mine" >> "$GIT_CONFIG_GLOBAL"
ran_reset; own "$A" git status --porcelain
want    "a filter of the person's is used, also where the repository put another in its place" ran mine
wantnot "and that other one is not" ran git-clean
trust_repo "$A"; ran_reset
own "$A" git status --porcelain
want    "in a trusted repository everything is as it was set up" eval 'ran git-fsmonitor && ran git-clean && ran git-nested'
trust revoke --repo "$A" >/dev/null 2>&1
( cd "$A" && . "$ROOT/bin/lib/hmd_repo_trust.sh" && hmd_repo_git "$A" && fresh="$GIT_CONFIG_PARAMETERS" && hmd_repo_git "$W/upstream" && hmd_repo_git "$A" && test "$GIT_CONFIG_PARAMETERS" = "$fresh" )
want    "asking for another repository in between changes nothing for this one" test $? -eq 0
trust_repo "$W/upstream"
( . "$ROOT/bin/lib/hmd_repo_trust.sh"; export GIT_CONFIG_PARAMETERS="'user.name=somebody'"; hmd_repo_git "$A"; hmd_repo_git "$W/upstream"; test "$GIT_CONFIG_PARAMETERS" = "'user.name=somebody'" && test "$HMD_REPO_GIT" = trusted )
want    "and what was there before is there again for a trusted one" test $? -eq 0

echo "== who has worked here lately: the roster, which a status line starts =="
roster() { ( cd "$1" && python3 -I -B "$ROOT/bin/lib/repo_roster.py" --repo "$1" --refresh ) >"$W/out" 2>"$W/err"; }
rm -rf "$HEIMDALL_HOME/repo-trust"; ran_reset
roster "$W/partly"
want    "nothing is fetched for it" nothing_ran
older_git "$W/older"; ran_reset
PATH="$W/older:$PATH" roster "$W/partly"
want    "nor with an older git" nothing_ran
ran_reset; roster "$A"
want    "and it starts nothing a repository names" nothing_ran
want    "the roster still knows who has worked here" grep -q 't@example.invalid' "$W/out"
finish
