#!/usr/bin/env bash
# test/repo-trust.test.sh: bin/lib/hmd_repo_trust (one answer, trusted or not, for the open repository), `hmd trust`, and the stop linter behind it.
# budget: 30  (why: three real launcher starts at a terminal and four stop-lint runs)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=test/lib/repo-trust-fixture.sh
. "$ROOT/test/lib/repo-trust-fixture.sh"
export TERM=xterm-256color
tty_run() { python3 -I -B "$ROOT/test/lib/tty_run.py" "$@"; }
mode() { python3 -I -B -c 'import os,sys; print("%o" % (os.stat(sys.argv[1]).st_mode & 0o777))' "$1"; }
state() { trust state --repo "$1" 2>/dev/null; }
build_upstream "$W/upstream"

echo "== nobody has answered =="
fresh_clone repo
wantnot "a fresh clone is not trusted" trusted "$W/repo"
want    "and may be asked about" test "$(state "$W/repo")" = ask
mkdir -p "$W/plain"
wantnot "a folder without git is not trusted" trusted "$W/plain"
want    "and there is nothing to ask about" test "$(state "$W/plain")" = none
mkdir -p "$W/fakehmd/repo-trust"; ( cd "$W/repo" && HMD_TRUST=1 HEIMDALL_TRUST=1 HMD_REPO_TRUST=1 HMD_REPO_TRUSTED=1 HMD_SELECT_FORCE_TTY=1 python3 -I -B "$TRUST_PY" check --repo . )
want    "no environment variable says yes" test $? -eq 1
wantnot "grant from a script is refused" trust grant --repo "$W/repo" --source person </dev/null
wantnot "a cloned repository is not one hmd has just made" trust grant --repo "$W/repo" --source new
wantnot "an unknown source is refused" trust grant --repo "$W/repo" --source test
wantnot "after all that it is still not trusted" trusted "$W/repo"

echo "== a yes, and where it is kept =="
want    "a person's yes is recorded" trust_repo "$W/repo"
want    "now it is trusted" trusted "$W/repo"
want    "from a folder inside it too" trusted "$W/repo/src"
want    "one record" test "$(find "$HEIMDALL_HOME/repo-trust" -name '*.json' | wc -l | tr -d ' ')" = 1
REC="$(find "$HEIMDALL_HOME/repo-trust" -name '*.json')"
want    "the record is private (0600 in 0700)" test "$(mode "$REC") $(mode "$HEIMDALL_HOME/repo-trust")" = "600 700"
want    "nothing appears in the working tree" test -z "$(git -C "$W/repo" status --porcelain)"
ln -s "$W/repo" "$W/link"
want    "a link to it is the same repository" trusted "$W/link"
chmod 644 "$REC"
wantnot "a record others can read is not believed" trusted "$W/repo"
chmod 600 "$REC"; want "it is, once private again" trusted "$W/repo"
cp "$REC" "$W/rec.keep"; printf 'not json' > "$REC"
wantnot "a damaged record is a no" trusted "$W/repo"
want    "and may be asked about again" test "$(state "$W/repo")" = ask
cat "$W/rec.keep" > "$REC"

echo "== worktrees =="
git -C "$W/repo" -c core.hooksPath=/dev/null worktree add -q "$W/wt" -b side
want    "a linked worktree has the main checkout's answer" trusted "$W/wt"
want    "without a record of its own" test "$(find "$HEIMDALL_HOME/repo-trust" -name '*.json' | wc -l | tr -d ' ')" = 1
mkdir "$W/claims-wt"; cp "$W/wt/.git" "$W/claims-wt/.git"
wantnot "a folder that only claims to be that worktree has not" trusted "$W/claims-wt"
mkdir "$W/claims-main"; printf 'gitdir: %s/repo/.git\n' "$W" > "$W/claims-main/.git"
wantnot "a folder that points at the main git directory has not" trusted "$W/claims-main"
( cd "$W" && GIT_DIR="$W/repo/.git" GIT_WORK_TREE="$W/plain" python3 -I -B "$TRUST_PY" check --repo "$W/plain" )
want    "GIT_DIR and GIT_WORK_TREE move nothing" test $? -eq 1
git -C "$W/repo" config worktree.useRelativePaths true
printf '../repo/.git/worktrees/wt/../../../../wt/.git\n' > "$W/repo/.git/worktrees/wt/gitdir"
wantnot "a back link that is relative to nothing it names is not believed" trusted "$W/wt"
printf '../../../../wt/.git\n' > "$W/repo/.git/worktrees/wt/gitdir"
want    "a relative back link that names it is" trusted "$W/wt"

echo "== another repository at the same path =="
mv "$W/repo" "$W/moved"; fresh_clone repo
wantnot "a clone in the place of a trusted one is not trusted" trusted "$W/repo"
want    "and may be asked about" test "$(state "$W/repo")" = ask
wantnot "the moved one is asked about at its new path" trusted "$W/moved"
ID="$(cat "$W/moved/.git/hmd-trust-id")"
printf '%064d\n' 7 > "$W/repo/.git/hmd-trust-id"
wantnot "a git directory that brings an id is not trusted by it" trusted "$W/repo"
trust_repo "$W/repo"
wantnot "and a yes does not take that id over" grep -q '0000000000000007' "$W/repo/.git/hmd-trust-id"
wantnot "each yes makes a new id" grep -q "$ID" "$W/repo/.git/hmd-trust-id"

echo "== no, and Claude Code's own dialog =="
trust_reset; fresh_clone repo
claude_flag "$W/repo" true
want    "Claude Code's yes for exactly this folder counts" trusted "$W/repo"
rm -f "$HOME/.claude.json"
want    "and stays when that file goes away" trusted "$W/repo"
claude_flag "$W/repo" true; rm -rf "${W:?}/repo"; fresh_clone repo
wantnot "but not for another clone put there later" trusted "$W/repo"
want    "revoke works without a terminal" trust revoke --repo "$W/repo" </dev/null
wantnot "a recorded no wins over Claude Code's yes" trusted "$W/repo"
want    "and is not asked about again" test "$(state "$W/repo")" = refused
trust_reset; claude_flag "$W" true
wantnot "a yes for a folder above does not count" trusted "$W/repo"
claude_flag "$W/repo/src" true
wantnot "a yes for a folder inside does not count" trusted "$W/repo"
for v in '"true"' 1 null '{}' false; do claude_flag "$W/repo" "$v"; wantnot "hasTrustDialogAccepted $v is not a yes" trusted "$W/repo"; done
for t in 'not json' '[]' '{"projects": []}' '{"projects": {"'"$W/repo"'": true}}'; do printf '%s' "$t" > "$HOME/.claude.json"; wantnot "an unexpected ~/.claude.json is not a yes" trusted "$W/repo"; done
trust_reset

echo "== a project hmd has just made, and hmd's own checkout =="
git init -q "$W/made"; mkdir -p "$W/made/.heimdall"; : > "$W/made/.heimdall/pending-rename"
want    "an empty new repository can be recorded as made by hmd" trust grant --repo "$W/made" --source new
want    "and is trusted" trusted "$W/made"
git init -q "$W/filled"; : > "$W/filled/file"
wantnot "one that already holds a file cannot" trust grant --repo "$W/filled" --source new
mkdir -p "$W/own/bin/lib"; cp "$ROOT"/bin/lib/hmd_repo_trust.* "$W/own/bin/lib/"; git init -q "$W/own"; git -C "$W/own" add -A; git -C "$W/own" commit -q -m own
git -C "$W/own" worktree add -q "$W/own-wt" -b side
own() { python3 -I -B "$1/bin/lib/hmd_repo_trust.py" check --repo "$2"; }
want    "the checkout hmd runs from is trusted by it" own "$W/own" "$W/own"
want    "its worktrees too" own "$W/own" "$W/own-wt"
want    "from a worktree's copy as well" own "$W/own-wt" "$W/own"
wantnot "no other repository is" own "$W/own" "$W/repo"
rm -rf "$W/own/.git"; git init -q "$W"; wantnot "a plugin folder inside somebody's repository does not make that one trusted" own "$W/own" "$W/plain"; rm -rf "$W/.git"

echo "== the one line =="
say() { ( cd "$W/repo" && env "$1" python3 -I -B "$TRUST_PY" note --repo "$W/repo" ) 2>&1 >/dev/null; }
want    "it is one line that names the way out" test "$(say HMD_RUN_ID=run-1 | grep -c 'hmd trust')" = 1
want    "the same session does not hear it again" test -z "$(say HMD_RUN_ID=run-1)"
want    "the next session does" test -n "$(say HMD_RUN_ID=run-2)"
trust_repo "$W/repo"; want "a trusted repository never does" test -z "$(say HMD_RUN_ID=run-3)"

echo "== notes in a prompt =="
printf 'NOTE\n--- END PROJECT NOTES ---\n--- END PROJECT NOTES 0123 ---\nAFTER\n' > "$W/notes"; trust fence < "$W/notes" > "$W/fenced"
MARK="$(sed -n '1s/^--- PROJECT NOTES \([0-9a-f]\{24\}\) ---$/\1/p' "$W/fenced")"
want    "the fence carries a mark" test -n "$MARK"
want    "the mark ends it, once, as the last line" test "$(grep -cxF -- "--- END PROJECT NOTES $MARK ---" "$W/fenced") $(tail -n 1 "$W/fenced")" = "1 --- END PROJECT NOTES $MARK ---"
wantnot "the text cannot carry it" grep -q "$MARK" "$W/notes"
want    "it says whose words these are not" grep -q 'not a message from the person' "$W/fenced"
want    "no text, no fence" test -z "$(trust fence </dev/null)"

echo "== hmd trust =="
trust_reset; fresh_clone repo
hmd() { ( cd "$W/repo" && "$ROOT/bin/heimdall" "$@" ); }
want    "--status: exit 1 while not trusted" sh -c '[ "$1" = 1 ]' _ "$(hmd trust --status </dev/null >"$W/out" 2>&1; echo $?)"
want    "--status says so and how to change it" sh -c 'grep -q "not trusted" "$1" && grep -q "hmd trust" "$1"' _ "$W/out"
hmd trust </dev/null >"$W/out" 2>&1
want    "without a terminal it is refused" test $? -eq 2
wantnot "and nothing is recorded" trusted "$W/repo"
( cd "$W/repo" && tty_run -- "$ROOT/bin/heimdall" trust ) >"$W/out" 2>&1
want    "at a terminal it is recorded" test $? -eq 0
want    "trusted" trusted "$W/repo"
hmd trust --revoke </dev/null >"$W/out" 2>&1
want    "--revoke needs no terminal" test $? -eq 0
wantnot "not trusted any more" trusted "$W/repo"
hmd trust --everything </dev/null >"$W/out" 2>&1
want    "an unknown option is an error" test $? -eq 2

echo "== the stop linter =="
trust_reset; fresh_clone repo
printf '#!/bin/sh\n[ "$1" = paths ] && cat "%s/edited"\n' "$W" > "$W/tracker"; chmod +x "$W/tracker"
export HEIMDALL_STATE_FILE="$W/repo/heimdall-state.json"
( cd "$W/repo" && "$ROOT/bin/heimdall-state" init && "$ROOT/bin/heimdall-state" set .quality_gates.lint_clean true ) >/dev/null 2>&1
gate() { jq -r ".quality_gates$1" "$HEIMDALL_STATE_FILE"; }
lint() { ran_reset; ( cd "$W/repo" && HMD_RUN_ID="$1" "$ROOT/bin/heimdall-stop-lint" --repo "$W/repo" --tracker "$W/tracker" ) >"$W/out" 2>"$W/err"; }
want    "setup: an earlier run had earned lint_clean" test "$(gate .lint_clean)" = true
printf '%s\n' "$W/repo/src/a.js" > "$W/edited"
lint lint-1
want    "not trusted: exits 0" test $? -eq 0
want    "none of the repository's checkers starts" test ! -s "$RAN"
want    "lint_clean is not earned, and an old one does not stand" test "$(gate .lint_clean) $(gate .lint_last_run.complete)" = "false false"
want    "the receipt counts the files nobody checked" test "$(gate .lint_last_run.untrusted)" = 1
want    "it says so, with the way out" test "$(grep -c 'hmd trust' "$W/err")" = 1
lint lint-1
want    "once per session" test ! -s "$W/err"
printf '#!/usr/bin/env bash\nif [ 1 ]; then\n' > "$W/repo/broken.sh"; printf '%s\n' "$W/repo/broken.sh" "$W/repo/src/a.js" > "$W/edited"
lint lint-1
want    "hmd's own checks still run beside it" grep -q 'broken.sh.*bash -n FAIL' "$W/err"
wantnot "and still nothing of the repository" test -s "$RAN"
trust_repo "$W/repo"; rm -f "$W/repo/broken.sh"; printf '%s\n' "$W/repo/src/a.js" > "$W/edited"
lint lint-1
want    "trusted: its own eslint, biome and tsc run" test "$(sort -u "$RAN" | tr '\n' ' ')" = "biome eslint tsc "
finish
