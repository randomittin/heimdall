#!/usr/bin/env bash
# heimdall-wip-commit.test.sh — acceptance for MECHANICAL mid-task WIP checkpointing.
#
# THE GAP this closes: the existing PostToolUse auto-commit hook (hooks/hooks.json)
# only fires when `git diff --name-only | wc -l` >= 5 — a DISTINCT-FILE-COUNT gate.
# A long-running agent that edits only 1-4 files across dozens of tool calls never
# crosses that threshold, so truncation loses everything (measured: 7 truncation
# events in one session, 2 with ZERO commits on the branch — see conventions R7).
# This tool adds an EDIT-OPERATION-COUNT gate (independent of distinct file count),
# wired through bin/heimdall-precheck-edit, which already fires on every real
# Edit/MultiEdit/Write PreToolUse call — no hooks.json change required.
#
# Guarantees proved (hermetic — own temp git project per section, own HOME untouched):
#   A. NOTE BELOW THRESHOLD    — fewer than N `note` calls: no commit, counter grows.
#   B. NOTE AT THRESHOLD       — the Nth `note` call with dirty changes commits them,
#      message is `wip:`-prefixed and marked, counter resets to 0.
#   C. NOTHING DIRTY           — counter hits threshold with nothing dirty: no empty
#      commit is created, counter still resets (no perpetual re-trigger next call).
#   D. NO-AUTOCOMMIT RESPECTED — .heimdall-no-autocommit present: `note` never commits.
#   E. CHECKPOINT FORCES NOW   — `checkpoint` commits immediately, ignoring the counter.
#   F. SQUASH COLLAPSES WIP    — 3 consecutive wip commits squash into 1; tree (file
#      contents) is byte-identical before/after; commits before the run are untouched.
#   G. WIRED                   — the REAL heimdall-precheck-edit, invoked exactly as
#      the PreToolUse(Edit) hook invokes it (JSON piped on stdin), triggers a
#      checkpoint at the threshold AND preserves its own original exit-code contract.
#   H. STATUS                  — reports counter/threshold/dirty count correctly.
#   I. ATTRIBUTION             — every commit the tool emits (checkpoint, note-at-threshold,
#      squash) carries exactly one CURRENT `runhmd` trailer and never the retired
#      `hmd@runheimdall.dev` address (CLAUDE.md "Commit attribution"). Graded in a repo with
#      git hooks switched off, so the tool's OWN output is what is tested — not the
#      prepare-commit-msg normalization `hmd init` installs, which would mask a stale emitter.
#
# Falsifiability (quoted in the implementing commit, not re-asserted here): the
# threshold comparison in cmd_note was mutated from `-ge` to `-gt` during development,
# which turned section B red (commit created one call late) with the exact expected
# reason, then reverted back to green. Section I was run against the pre-fix tool first
# and went red on all three assertions for each of the three commit kinds.
#
# Usage: bash test/heimdall-wip-commit.test.sh   (exit 0 = all hold)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed
# shellcheck source=test/lib/trust-repo.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/trust-repo.sh"   # hmd commits by itself only in a repository with the person's yes

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
WIP="$REPO/bin/heimdall-wip-commit"
PRECHECK="$REPO/bin/heimdall-precheck-edit"

PASS=0; FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

make_project() {
  local d
  d="$(mktemp -d)"
  git -C "$d" init -q
  git -C "$d" config user.email t@t.t
  git -C "$d" config user.name t
  printf 'hello\n' > "$d/README.md"
  git -C "$d" add README.md
  git -C "$d" commit -qm "initial commit" --no-verify
  trust_repo "$d"
  printf '%s' "$d"
}

dirty_one_file() { # <repo> <name>
  printf 'change-%s\n' "$RANDOM" > "$1/$2"
}

ncommits() { git -C "$1" log --oneline 2>/dev/null | wc -l | tr -d ' '; }

# ─────────────────────────────────────────────────────────────────────────────
echo "A. NOTE BELOW THRESHOLD — counter grows, no commit:"
P="$(make_project)"
dirty_one_file "$P" "a.txt"
( cd "$P" && HEIMDALL_WIP_EDIT_THRESHOLD=3 "$WIP" note ) >/dev/null 2>&1
( cd "$P" && HEIMDALL_WIP_EDIT_THRESHOLD=3 "$WIP" note ) >/dev/null 2>&1
if [ "$(ncommits "$P")" -eq 1 ]; then ok "no commit yet after 2 of 3 note calls (still 1 commit)"; else bad "unexpected commit count=$(ncommits "$P")"; fi
ST="$(cd "$P" && HEIMDALL_WIP_EDIT_THRESHOLD=3 "$WIP" status 2>/dev/null)"
if printf '%s' "$ST" | grep -q "count=2"; then ok "status reports count=2 ($ST)"; else bad "status did not report count=2: $ST"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "B. NOTE AT THRESHOLD — Nth call commits dirty changes, marked + resets:"
P="$(make_project)"
dirty_one_file "$P" "b.txt"
( cd "$P" && HEIMDALL_WIP_EDIT_THRESHOLD=3 "$WIP" note ) >/dev/null 2>&1
( cd "$P" && HEIMDALL_WIP_EDIT_THRESHOLD=3 "$WIP" note ) >/dev/null 2>&1
( cd "$P" && HEIMDALL_WIP_EDIT_THRESHOLD=3 "$WIP" note ) >/dev/null 2>&1
if [ "$(ncommits "$P")" -eq 2 ]; then ok "3rd note call created exactly one commit (total=2)"; else bad "commit count=$(ncommits "$P") (want 2)"; fi
SUBJ="$(git -C "$P" log -1 --format=%s)"
case "$SUBJ" in wip:*) ok "commit subject is wip:-marked ($SUBJ)" ;; *) bad "commit subject not wip:-marked: $SUBJ" ;; esac
if git -C "$P" log -1 --format=%b | grep -qi "heimdall-wip"; then ok "commit body carries the heimdall-wip marker"; else bad "no heimdall-wip marker in body"; fi
ST="$(cd "$P" && HEIMDALL_WIP_EDIT_THRESHOLD=3 "$WIP" status 2>/dev/null)"
if printf '%s' "$ST" | grep -q "count=0"; then ok "counter reset to 0 after commit"; else bad "counter not reset: $ST"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "C. NOTHING DIRTY — threshold hit but clean tree: no empty commit, counter resets:"
P="$(make_project)"
( cd "$P" && HEIMDALL_WIP_EDIT_THRESHOLD=2 "$WIP" note ) >/dev/null 2>&1
( cd "$P" && HEIMDALL_WIP_EDIT_THRESHOLD=2 "$WIP" note ) >/dev/null 2>&1
if [ "$(ncommits "$P")" -eq 1 ]; then ok "no empty commit created on a clean tree (still 1 commit)"; else bad "unexpected commit on clean tree, count=$(ncommits "$P")"; fi
ST="$(cd "$P" && HEIMDALL_WIP_EDIT_THRESHOLD=2 "$WIP" status 2>/dev/null)"
if printf '%s' "$ST" | grep -q "count=0"; then ok "counter still resets at threshold even with nothing dirty"; else bad "counter did not reset: $ST"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "D. NO-AUTOCOMMIT RESPECTED — .heimdall-no-autocommit suppresses note commits:"
P="$(make_project)"
touch "$P/.heimdall-no-autocommit"
dirty_one_file "$P" "d.txt"
( cd "$P" && HEIMDALL_WIP_EDIT_THRESHOLD=1 "$WIP" note ) >/dev/null 2>&1
if [ "$(ncommits "$P")" -eq 1 ]; then ok "no-autocommit flag suppressed the wip commit"; else bad "wip commit fired despite .heimdall-no-autocommit"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "E. CHECKPOINT FORCES IMMEDIATE COMMIT — ignores the counter:"
P="$(make_project)"
dirty_one_file "$P" "e.txt"
( cd "$P" && "$WIP" checkpoint ) >/dev/null 2>&1
if [ "$(ncommits "$P")" -eq 2 ]; then ok "checkpoint committed immediately with counter untouched"; else bad "checkpoint did not commit, count=$(ncommits "$P")"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "F. SQUASH COLLAPSES CONSECUTIVE WIP COMMITS, TREE UNCHANGED:"
P="$(make_project)"
BASE_SHA="$(git -C "$P" rev-parse HEAD)"
dirty_one_file "$P" "f1.txt"; ( cd "$P" && "$WIP" checkpoint ) >/dev/null 2>&1
dirty_one_file "$P" "f2.txt"; ( cd "$P" && "$WIP" checkpoint ) >/dev/null 2>&1
dirty_one_file "$P" "f3.txt"; ( cd "$P" && "$WIP" checkpoint ) >/dev/null 2>&1
BEFORE_TREE="$(git -C "$P" rev-parse 'HEAD^{tree}')"
if [ "$(ncommits "$P")" -eq 4 ]; then ok "setup: 3 wip commits atop initial (total=4)"; else bad "setup wrong, count=$(ncommits "$P")"; fi
( cd "$P" && "$WIP" squash --base "$BASE_SHA" ) >/dev/null 2>&1
if [ "$(ncommits "$P")" -eq 2 ]; then ok "3 wip commits squashed into 1 (total=2)"; else bad "squash count wrong, count=$(ncommits "$P")"; fi
AFTER_TREE="$(git -C "$P" rev-parse 'HEAD^{tree}')"
if [ "$BEFORE_TREE" = "$AFTER_TREE" ]; then ok "tree contents byte-identical before/after squash"; else bad "squash altered tree contents"; fi
if [ -f "$P/f1.txt" ] && [ -f "$P/f2.txt" ] && [ -f "$P/f3.txt" ]; then ok "all 3 files still present after squash"; else bad "squash lost a file"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "G. WIRED — the REAL heimdall-precheck-edit triggers a checkpoint at threshold, preserves its own contract:"
P="$(make_project)"
payload() { printf '{"tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$1"; }
dirty_one_file "$P" "g.txt"
RC1=0; RC2=0
( cd "$P" && payload "g.txt" | HEIMDALL_WIP_EDIT_THRESHOLD=2 CLAUDE_PLUGIN_ROOT="$REPO" "$PRECHECK" ) >/dev/null 2>&1 || RC1=$?
( cd "$P" && payload "g.txt" | HEIMDALL_WIP_EDIT_THRESHOLD=2 CLAUDE_PLUGIN_ROOT="$REPO" "$PRECHECK" ) >/dev/null 2>&1 || RC2=$?
if [ "$(ncommits "$P")" -eq 2 ]; then ok "precheck-edit's 2nd invocation auto-committed via the wired wip-commit call"; else bad "no auto-commit via precheck-edit wiring, count=$(ncommits "$P")"; fi
if [ "$RC1" -eq 0 ] && [ "$RC2" -eq 0 ]; then ok "precheck-edit's own exit-code contract unchanged (0 on a clear file)"; else bad "precheck-edit exit codes changed: rc1=$RC1 rc2=$RC2"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "H. STATUS — reports counter/threshold/dirty correctly:"
P="$(make_project)"
dirty_one_file "$P" "h1.txt"
dirty_one_file "$P" "h2.txt"
( cd "$P" && HEIMDALL_WIP_EDIT_THRESHOLD=9 "$WIP" note ) >/dev/null 2>&1
ST="$(cd "$P" && HEIMDALL_WIP_EDIT_THRESHOLD=9 "$WIP" status 2>/dev/null)"
if printf '%s' "$ST" | grep -q "count=1" && printf '%s' "$ST" | grep -q "threshold=9" && printf '%s' "$ST" | grep -q "dirty=2"; then
  ok "status line correct: $ST"
else
  bad "status line wrong: $ST"
fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "I. ATTRIBUTION — every commit the tool emits carries exactly one CURRENT runhmd trailer, never the retired address:"
# Both literals are pinned HERE, not read back out of bin/heimdall-wip-commit: a stale copy of the
# old string in the tool (or a drift in either place) must fail, not quietly agree with itself.
# CLAUDE.md "Commit attribution": `hmd@runheimdall.dev` was retired 2026-08-20 for the `runhmd`
# GitHub account. `hmd init`'s prepare-commit-msg hook rewrites the old form, but only in a repo
# that hook is wired into — a fresh worktree before `hmd init`, or any other checkout, keeps
# whatever THIS tool wrote. So the tool must emit the current form itself, and this section
# grades its own output in a repo with hooks switched off.
PINNED_TRAILER='Co-Authored-By: runhmd <318965969+runhmd@users.noreply.github.com>'
RETIRED_ADDR='hmd@runheimdall.dev'

make_hookless_project() {
  local d
  d="$(make_project)"
  git -C "$d" config core.hooksPath "$d/.git/no-hooks"
  printf '%s' "$d"
}

assert_attribution() { # <repo> <label> — grades HEAD's full message
  local msg
  msg="$(git -C "$1" log -1 --format=%B)"
  if [ "$(printf '%s\n' "$msg" | grep -Fxc "$PINNED_TRAILER")" -eq 1 ]; then
    ok "$2: exactly one runhmd trailer line"
  else
    bad "$2: runhmd trailer line count != 1: $msg"
  fi
  if printf '%s' "$msg" | grep -qF "$RETIRED_ADDR"; then
    bad "$2: carries the retired $RETIRED_ADDR address: $msg"
  else
    ok "$2: no retired $RETIRED_ADDR address"
  fi
  if [ "$(printf '%s\n' "$msg" | git -C "$1" interpret-trailers --only-trailers)" = "$PINNED_TRAILER" ]; then
    ok "$2: git parses it as the sole trailer (the form GitHub links to the runhmd account)"
  else
    bad "$2: git does not parse the runhmd line as the sole trailer: $msg"
  fi
}

P="$(make_hookless_project)"
dirty_one_file "$P" "i1.txt"
( cd "$P" && "$WIP" checkpoint ) >/dev/null 2>&1
assert_attribution "$P" "checkpoint commit"
rm -rf "$P"

P="$(make_hookless_project)"
dirty_one_file "$P" "i2.txt"
( cd "$P" && HEIMDALL_WIP_EDIT_THRESHOLD=1 "$WIP" note ) >/dev/null 2>&1
assert_attribution "$P" "note-at-threshold commit"
rm -rf "$P"

P="$(make_hookless_project)"
BASE_SHA="$(git -C "$P" rev-parse HEAD)"
for n in 1 2 3; do
  dirty_one_file "$P" "i3-$n.txt"; ( cd "$P" && "$WIP" checkpoint ) >/dev/null 2>&1
done
( cd "$P" && "$WIP" squash --base "$BASE_SHA" ) >/dev/null 2>&1
case "$(git -C "$P" log -1 --format=%s)" in
  "wip: squashed 3 checkpoint commit(s)"*) ok "squash commit is HEAD (3 wip commits collapsed)" ;;
  *) bad "HEAD is not the squash commit: $(git -C "$P" log -1 --format=%s)" ;;
esac
assert_attribution "$P" "squash commit"
rm -rf "$P"

echo ""
echo "heimdall-wip-commit.test.sh: $PASS passed, $FAIL failed."
[ "$FAIL" -eq 0 ] || exit 1
exit 0
