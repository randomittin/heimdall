#!/usr/bin/env bash
# test/repo-trust-links.test.sh: hmd init and hmd wrap edit AGENTS.md and .gitignore of a repository, trusted or not. When the repository ships one of them as a link
# that leads out of it (or into its git directory), what the link points to is left alone. A .gitignore is not written through any link: git does not read one either.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=test/lib/repo-trust-fixture.sh
. "$ROOT/test/lib/repo-trust-fixture.sh"
build_upstream "$W/upstream"; R="$W/repo"; FAR="$W/elsewhere"
BLOCK='HEIMDALL:AGENTS:BEGIN'; RULE='.heimdall/verdict.json'
put() { rm -rf "${R:?}/$1"; ln -s "$2" "$R/$1"; }
init() { ( cd "$R" && "$ROOT/bin/heimdall-init" "$@" ) </dev/null >"$W/out" 2>&1; }
wrap() { ( cd "$R" && "$ROOT/bin/heimdall-wrap" "$@" ) </dev/null >"$W/out" 2>&1; }
begin() { fresh_clone repo; rm -rf "$FAR"; mkdir "$FAR"; printf 'mine\n' > "$FAR/there"; }
untouched() { [ "$(ls "$FAR")" = there ] && [ "$(cat "$FAR/there")" = "${1:-mine}" ]; }
hooked() { [ -x "$(git -C "$R" config --get core.hooksPath)/pre-commit" ]; }

for answer in "not trusted" trusted; do
  echo "== $answer =="
  begin; [ "$answer" = "not trusted" ] || trust_repo "$R"
  put AGENTS.md ../elsewhere/there; put .gitignore "$FAR/there"; init
  want    "init succeeds" test $? -eq 0
  want    "files outside the repository stay as they are" untouched
  want    "it says that AGENTS.md was not written, and why" grep -q 'AGENTS.md not written.*leads out of this repository' "$W/out"
  want    "and the same of .gitignore" grep -q '\.gitignore not written.*is a symbolic link' "$W/out"
  put AGENTS.md ../elsewhere/new; put .gitignore "$FAR/new-too"; init
  want    "none is created there" untouched
done
want    "the gates are installed all the same" test -x "$R/.heimdall/hooks/pre-commit"

echo "== other ways out =="
begin; ln -s ../elsewhere "$R/docs"; put AGENTS.md docs/there; init
want    "a link through a linked folder" untouched
want    "with the gates on" hooked
put AGENTS.md .git/config; put .gitignore .git/info/exclude; init
wantnot "the git directory is not part of the working tree" grep -qF "$BLOCK" "$R/.git/config"
wantnot "for either file" grep -qF "$RULE" "$R/.git/info/exclude"
want    "and git still reads its settings" hooked
begin; put AGENTS.md ../elsewhere/there; init --agents-only
want    "init --agents-only fails there" test $? -eq 1
want    "with the reason" grep -q 'leads out of this repository' "$W/out"
want    "and writes nothing" untouched

echo "== hmd wrap and unwrap =="
begin; put AGENTS.md ../elsewhere/there; put .gitignore ../elsewhere/there; wrap wrap claude --no-launch
want    "wrap succeeds" test $? -eq 0
want    "and leaves the file alone" untouched
wantnot "it does not claim to have written AGENTS.md" grep -q '✓.*AGENTS.md' "$W/out"
printf 'changed since\n' > "$FAR/there"; wrap unwrap claude
want    "unwrap does not bring an older version of it back" untouched "changed since"
want    "the repository's own links are still there" test -L "$R/AGENTS.md" -a -L "$R/.gitignore"

echo "== a link inside the repository =="
begin; printf '# Notes\n' > "$R/CLAUDE.md"; put AGENTS.md CLAUDE.md; init
want    "is followed, as before" grep -qF "$BLOCK" "$R/CLAUDE.md"
want    "and stays a link" test -L "$R/AGENTS.md"
want    "what was there is kept" test "$(head -n 1 "$R/CLAUDE.md")" = "# Notes"
printf 'mine\n' > "$R/rules"; put .gitignore rules; init
want    "a .gitignore that is one is left alone" test "$(cat "$R/rules")" = mine
want    "and init says so" grep -q '\.gitignore not written.*is a symbolic link' "$W/out"
finish
