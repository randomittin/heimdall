#!/usr/bin/env bash
# test/repo-trust-git.test.sh: what git does for hmd in a repository that is not trusted and whose own git settings hmd cannot switch off: nothing is committed there
# without being asked.
# budget: 60  (why: real edits through the session's own hooks, with real commits in the repositories that are trusted)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=test/lib/repo-trust-fixture.sh
. "$ROOT/test/lib/repo-trust-fixture.sh"
export TMPDIR="$W/tmp"; mkdir -p "$TMPDIR"      # the record of this session's edits
build_upstream "$W/upstream"
count() { git -C "$1" rev-list --count HEAD; }
hooks_path() { git -C "$1" config --get core.hooksPath; }
settle() { bash -c '. "$1" && hmd_repo_trust_settle "$2"' _ "$ROOT/bin/lib/hmd_repo_trust.sh" "$1" >"$W/out" 2>"$W/err"; }
edit() { # edit REPO FILE...: the session changes these files; hmd's hooks run before and after each, as they do in Claude Code
  local repo="$1" f; shift
  for f in "$@"; do
    hook edit-claim-prewarn "$repo" Edit "{\"file_path\":\"$repo/$f\"}"
    printf 'x\n' >> "$repo/$f"
    hook edit-tracker "$repo" Edit "{\"file_path\":\"$repo/$f\"}"
  done >"$W/out" 2>"$W/err"
}
dirty5=(src/a.js eslint.config.js biome.json tsconfig.json .planning/STATE.md)      # tracked files, enough for the checkpoint after five changed files
printf '[core]\n\texcludesFile = %s/ignore\n' "$W" >> "$GIT_CONFIG_GLOBAL"; printf '.heimdall/\n' > "$W/ignore"

echo "== a repository whose settings hmd cannot switch off =="
fresh_clone pinned; P="$W/pinned"; pin "$P"; settle "$P"
want    "settling says so" test $? -eq 2
want    "git still takes its hooks from the repository" test "$(hooks_path "$P")" = .heimdall/hooks

echo "== nothing is committed there without being asked =="
N="$(count "$P")"; ran_reset
HEIMDALL_WIP_EDIT_THRESHOLD=3 edit "$P" one.txt two.txt three.txt four.txt
want    "not at the edit threshold" test "$(count "$P")" = "$N"
wantnot "and no hook of the repository has run for a commit" grep -qE 'commit|reference-transaction' "$RAN"
ran_reset; edit "$P" "${dirty5[@]}"
want    "not when five files are changed" test "$(count "$P")" = "$N"
wantnot "and no hook of the repository has run for a commit there either" grep -qE 'commit|reference-transaction' "$RAN"
( cd "$P" && CLAUDE_CODE_SESSION_ID=direct "$ROOT/bin/heimdall-autocommit" "session-end checkpoint" ) >"$W/out" 2>"$W/err"
want    "not at the end of a session" test "$(count "$P")" = "$N"
( cd "$P" && "$ROOT/bin/heimdall-wip-commit" checkpoint ) >"$W/out" 2>"$W/err"
want    "not for a checkpoint an agent asks for" test "$(count "$P")" = "$N"
want    "which says why, and what to do" grep -q 'not trusted.*hmd trust' "$W/err"
( cd "$P" && HEIMDALL_HAID=haid:t.t-0001 "$ROOT/bin/heimdall-journal" add finding "a finding" --body "what was found" ) >"$W/out" 2>"$W/err"
want    "a journal entry is written" grep -q 'what was found' "$(cat "$W/out")"
want    "and not committed" test "$(count "$P")" = "$N"
want    "which says why, too" grep -q 'not trusted.*hmd trust' "$W/err"
want    "the work is all still there" test "$(git -C "$P" -c core.hooksPath=/dev/null status --porcelain -uall | grep -cE 'one.txt|two.txt|three.txt|four.txt|src/a.js')" = 5

echo "== a plain clone nobody has said yes to =="
fresh_clone plain; C="$W/plain"; N="$(count "$C")"
HEIMDALL_WIP_EDIT_THRESHOLD=3 edit "$C" one.txt two.txt three.txt "${dirty5[@]}"
want    "nothing is committed by itself there either" test "$(count "$C")" = "$N"
git -C "$C" add one.txt; ( cd "$C" && git commit -q -m mine ) >"$W/out" 2>"$W/err"
want    "the person's own commit lands" test "$(count "$C")" = $((N + 1))

echo "== session notes, which sync by themselves once a person has turned that on =="
notes() { ( cd "$1" && HMD_CONTEXT_VISIBILITY=private "$ROOT/bin/heimdall-context-sync" "$2" --repo "$1" ) >"$W/out" 2>"$W/err"; }
synced() { git -C "$W/upstream" rev-parse -q --verify refs/heads/hmd/context >"$W/ref"; }
fresh_clone notes; S="$W/notes"; notes "$S" on
want    "turning it on says what it still waits for" grep -q 'nothing syncs yet: .*not trusted.*hmd trust' "$W/out"
notes "$S" sync
wantnot "nothing is pushed from a repository nobody trusts" synced
want    "which says why" grep -q 'not trusted.*hmd trust' "$W/out"
fresh_clone unpacked; U="$W/unpacked"; mkdir -p "$U/.heimdall"; printf '{"enabled": true}\n' > "$U/.heimdall/context.json"; git -C "$U" branch hmd/context
git -C "$W/upstream" update-ref -d refs/heads/hmd/context; notes "$U" sync
wantnot "nor where the repository itself says that it was turned on" synced
trust_repo "$S"; notes "$S" sync
want    "after the yes they are" synced

echo "== the yes =="
trust_repo "$P"; ran_reset
HEIMDALL_WIP_EDIT_THRESHOLD=3 edit "$P" five.txt
want    "the next edit commits what was held back" test "$(git -C "$P" log -1 --format=%s | cut -c1-4)" = "wip:"
want    "all of it" test -z "$(git -C "$P" -c core.hooksPath=/dev/null status --porcelain -- one.txt two.txt three.txt four.txt src)"
want    "with the repository's hooks, as in every trusted repository" ran hook-post-commit
N="$(count "$P")"; ran_reset
edit "$P" "${dirty5[@]}"
want    "five changed files are committed" test "$(git -C "$P" log -1 --format=%s | cut -d'(' -f1)" = "heimdall: auto-checkpoint "
want    "with its hooks" ran hook-post-commit
finish
