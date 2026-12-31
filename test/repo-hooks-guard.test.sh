#!/usr/bin/env bash
# test/repo-hooks-guard.test.sh: a session's git commands do not run the hooks a repository brings along while nobody has said yes to that repository. Where hmd cannot
# switch those hooks off, the command is refused, with the way to trust the repository in the refusal; whichever folder the session is in.
# budget: 45  (why: some seventy commands, each read by the real check, some of them on the whole way every Bash command takes)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=test/lib/repo-trust-fixture.sh
. "$ROOT/test/lib/repo-trust-fixture.sh"
export TMPDIR="$W/tmp"; mkdir -p "$TMPDIR"
build_upstream "$W/upstream"
GUARD="$ROOT/bin/lib/hmd_repo_hooks_guard.py"
hooks_path() { git -C "$1" config --get core.hooksPath; }
said() { # said FOLDER COMMAND: hmd's answer to a command of a session that is in FOLDER, on the way every Bash command takes. 0: it runs; 2: refused, the reason in $W/err
  hook bash-gate-chain "$1" Bash "$(python3 -I -c 'import json, sys; print(json.dumps({"command": sys.argv[1]}))' "$2")" >"$W/out" 2>"$W/err"
}
refused() { said "$@"; [ $? -eq 2 ]; }
ask() { printf '%s' "$2" | python3 -I -B "$GUARD" "$1" >"$W/out" 2>"$W/err"; }      # the same question without the rest of the way. 0: it runs; 3: refused
held() { ask "$@"; [ $? -eq 3 ]; }

echo "== a repository whose own settings have the last word =="
fresh_clone pinned; P="$W/pinned"; pin "$P"; ran_reset
want    "a commit is refused" refused "$P" "git commit -m x"
want    "in words that say how to trust the repository" grep -q "BLOCKED: $P is not trusted.*in a terminal, in that folder: hmd trust " "$W/err"
want    "a push too" refused "$P" "git push origin main"
want    "nothing of the repository ran for that" test ! -s "$RAN"
while IFS= read -r c; do
  want "refused: $c" held "$P" "$c"
done <<'COMMANDS'
git merge topic
git checkout -b new
git switch main
git rebase main
git am < x.patch
git pull
git worktree add ../w
git stash
git cherry-pick main
git revert HEAD
git reset --hard
git restore src
git fetch
git tag v1
git branch new
git branch -D old
git commit --no-verify -m x
git -c user.name=x commit -m x
FOO=1 git commit -m x
/usr/bin/git commit -m x
cd src && git commit -m x
git log && git commit -m x
sh -c 'git commit -m x'
git an-alias
git $SUBCOMMAND
for i in 1 2; do git commit -m x; done
find . -name x -exec git checkout {} +
gh pr checkout 3
git status
COMMANDS
while IFS= read -r c; do
  want "runs: $c" ask "$P" "$c"
done <<'COMMANDS'
git log --oneline
git show HEAD
git branch
git branch -a --contains HEAD
git tag -l
git remote -v
git worktree list
git stash list
git rev-parse HEAD
git config --get core.hooksPath
git log --grep 'git merge'
echo git commit
grep -rn 'git push' src
git -c core.hooksPath=/dev/null commit -m x
COMMANDS
rm "$P/.heimdall/hooks/post-index-change"
want    "git status runs where no hook hears of it" ask "$P" "git status && git diff && git add src"
want    "a commit is refused there as before" held "$P" "git status && git commit -m x"

echo "== a session that goes on to another clone =="
fresh_clone here; H="$W/here"; mkdir -p "$W/in between"
want    "refused with git -C" refused "$H" "git -C $P commit -m x"
while IFS= read -r c; do
  want "refused: $c" held "$H" "${c//@/$P}"
done <<'COMMANDS'
cd @ && git commit -m x
(cd ../pinned; git commit -m x)
pushd @/src >/dev/null && git merge topic
R=@; git -C "$R" commit -m x
for d in @; do (cd $d && git push); done
cd "$HOME/../pinned" && git commit -m x
git --git-dir=@/.git --work-tree=@ commit -m x
GIT_DIR=@/.git git commit -m x
cd "../in between" && cd ../pinned && git pull
COMMANDS
want    "the clone the session is in is not held for it" ask "$H" "cd $P && ls; cd $H && git commit -m x"
fresh_clone wired; O="$W/wired"; git -C "$O" config core.hooksPath .heimdall/hooks; ran_reset
want    "in a clone hmd can settle, the command runs" ask "$H" "cd $O && git commit -m x"
want    "git takes the hooks from hmd's own folder there" expr "$(hooks_path "$O")" : "$HEIMDALL_HOME/repo-trust/hooks/"
printf 'x\n' > "$O/new.txt"; git -C "$O" add new.txt; git -C "$O" commit -q -m mine >"$W/out" 2>&1
want    "so the commit lands" test "$(git -C "$O" log -1 --format=%s)" = mine
want    "and runs nothing of the repository" test ! -s "$RAN"

echo "== who is not held =="
git -C "$H" config core.hooksPath .husky
want    "a repository with a hooks folder of the person's own" said "$H" "git commit -m x"
want    "and that setting stays as it is" test "$(hooks_path "$H")" = .husky
fresh_clone yes; pin "$W/yes"; trust_repo "$W/yes"
want    "a trusted repository" said "$W/yes" "git commit -m x"
want    "whose setting stays too" test "$(hooks_path "$W/yes")" = .heimdall/hooks
fresh_clone clone
want    "a plain clone" said "$W/clone" "git commit -m x"

echo "== a check that does not finish =="
export HMD_REPO_HOOKS_TIMEOUT_S=0.001
ask "$P" "git commit -m x"
want    "gives no answer" test $? -eq 4
want    "so the repository in question is held" refused "$P" "git commit -m x"
want    "and a trusted one or a plain clone is not" eval 'said "$W/yes" "git commit -m x" && said "$W/clone" "git commit -m x"'
finish
