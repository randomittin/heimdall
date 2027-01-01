#!/usr/bin/env bash
# heimdall-journal.test.sh — acceptance for the durable, git-committed, human-readable
# NARRATIVE log of findings/decisions/corrections/communications written DURING work.
#
# THE GAP this closes: bin/heimdall-checkpoint (CHECKPOINT.md + notes) and
# bin/lib/resume-contract.sh (resume-notes.ndjson) are the existing mechanical,
# LLM-free persistence — but resume-contract.sh's own header says its notes store
# "live[s] here, not in git" (bin/lib/resume-contract.sh: rc_home defaults to
# <repo>/.heimdall, gitignored), and its 4 categories (in_progress/gated_decisions/
# held_branches/unpushed/open_warnings/refuted_claims) carry short flat strings for a
# RESUME snapshot, not a narrative log with evidence + a finding/communication type.
# .planning/ledger/decisions.md is the closest git-committed precedent (ADR-lite,
# append-only) but is single-file/single-type/hand-curated, not sharded across
# concurrent writers. heimdall-journal fills the specific remaining gap: git-committed,
# incremental (append-the-moment-you-learn-it), one-writer-per-file (no merge
# conflicts across concurrent worktree agents), 4 typed entries with an evidence
# field, `correction`/`refuted` as first-class (most perishable, most valuable).
#
# Guarantees proved (hermetic — own temp git project per section, own HOME untouched):
#   A. HELP            — prints usage naming all subcommands, exit 0.
#   B. ADD SHAPE        — creates .planning/journal/{date}-{haid-slug}.md with a file
#                          header + a `## ts — [TYPE] subject` entry + body + **By:**;
#                          prints the file path to stdout; exit 0.
#   C. ADD COMMITS      — the append is followed by a scoped mechanical commit
#                          (git add <journal-file> only, not -A) carrying the
#                          Co-Authored-By: runhmd trailer (exactly one, never the retired
#                          hmd@runheimdall.dev address); tree is clean afterward.
#   D. NO-AUTOCOMMIT    — .heimdall-no-autocommit present: entry is still WRITTEN
#                          (durability never skipped) but NOT committed (tree dirty).
#   E. INVALID TYPE     — unknown type: exit 2, no file created, no commit.
#   F. MISSING SUBJECT  — empty subject: exit 2, no file created.
#   G. MISSING BODY     — no --body and empty stdin: exit 2, no file created.
#   H. OVERSIZED BODY   — body over the cap is REJECTED outright (not truncated):
#                          exit 2, no file created.
#   I. REFUTED ALIAS    — `add refuted ...` normalizes to [CORRECTION] in the file —
#                          the first-class correction/refuted type this exists for.
#   J. SAME-DAY APPEND  — two adds, same day + writer: ONE file header, TWO entries.
#   K. HAID OVERRIDE    — HEIMDALL_HAID selects the per-writer filename shard.
#   L. TODAY            — prints today's file content for the resolved/overridden haid.
#   M. TAIL             — returns exactly the last N entries, most-recent-last order.
#   N. GREP             — finds a planted string across journal files, file:line shape.
#   O. PATH             — computes the deterministic path without requiring the file
#                          to exist (--date/--haid override both honored).
#   P. EVIDENCE LINE    — --evidence renders a **Evidence:** line in the entry.
#   Q. ALL FOUR TYPES   — finding/decision/correction/communication all accepted.
#   R. SYNTAX           — bash -n clean.
#   S. NESTED PREFIX    — leading `journal: [X] ` prefixes are stripped from the subject, so a
#                          journal commit's own subject fed back in cannot nest: the entry header
#                          and the commit subject carry the bare subject; only a LEADING prefix
#                          goes; a prefix-only subject is rejected as empty; the length cap
#                          judges the stripped subject.
#
# Falsifiability (quoted in the implementing commit): the type-validation branch was
# temporarily mutated to accept any string, which turned section E red (bad type no
# longer rejected, file created when it should not have been) with the exact expected
# wrong behavior, then reverted back to green. Counts quoted both ways in the commit.
#
# Usage: bash test/heimdall-journal.test.sh   (exit 0 = all hold)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed
# shellcheck source=test/lib/trust-repo.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/trust-repo.sh"   # hmd commits by itself only in a repository with the person's yes

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
JRNL="$REPO/bin/heimdall-journal"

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

ncommits() { git -C "$1" log --oneline 2>/dev/null | wc -l | tr -d ' '; }
dirty_count() { git -C "$1" status --porcelain 2>/dev/null | wc -l | tr -d ' '; }

# A writer identity that needs no real heimdall-haid resolution (tests run outside
# any HAID-registered checkout) — HEIMDALL_HAID is the existing override convention
# (bin/heimdall-activity:148-150), reused verbatim rather than inventing a new var.
W="haid:test.writer-0001"

# ─────────────────────────────────────────────────────────────────────────────
echo "A. HELP — usage names all subcommands, exit 0:"
OUT="$("$JRNL" help 2>&1)"; RC=$?
if [ "$RC" -eq 0 ]; then ok "help exits 0"; else bad "help exit=$RC"; fi
ALL_NAMED=1
for word in add today tail grep path; do
  printf '%s' "$OUT" | grep -q "$word" || ALL_NAMED=0
done
if [ "$ALL_NAMED" -eq 1 ]; then
  ok "usage names add/today/tail/grep/path"
else
  bad "usage missing a subcommand:
$OUT"
fi

# ─────────────────────────────────────────────────────────────────────────────
echo "B. ADD SHAPE — file header + entry header + body + By:, path printed:"
P="$(make_project)"
FILE="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add finding "pyenv shim adds ~400ms" --body "bare python3 goes through the pyenv shim; statusline 2.35-4.09s before, 0.53-0.96s after pointing at the real interpreter." --evidence "measured via hyperfine, n=20")"
RC=$?
if [ "$RC" -eq 0 ]; then ok "add exits 0"; else bad "add exit=$RC"; fi
if [ -f "$FILE" ]; then ok "printed path exists on disk: $FILE"; else bad "printed path does not exist: $FILE"; fi
case "$FILE" in *".planning/journal/"*"-haid_test.writer-0001.md") ok "path shaped {date}-{haid-slug}.md under .planning/journal/" ;; *) bad "unexpected path shape: $FILE" ;; esac
if grep -q "^# Journal — " "$FILE"; then ok "file header present"; else bad "missing file header"; fi
if grep -Eq '^## [0-9T:Z-]+ — \[FINDING\] pyenv shim adds ~400ms$' "$FILE"; then
  ok "entry header shaped correctly"
else
  bad "entry header wrong shape:
$(cat "$FILE")"
fi
if grep -q "0.53-0.96s after" "$FILE"; then ok "body text present"; else bad "body text missing"; fi
if grep -q "^\*\*By:\*\* $W$" "$FILE"; then ok "By: attribution present"; else bad "By: attribution missing"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "C. ADD COMMITS — scoped mechanical commit, Co-Authored-By trailer, tree clean:"
P="$(make_project)"
# Hooks off: grade the tool's OWN message, not the normalization `hmd init`'s prepare-commit-msg
# hook applies (it rewrites the retired trailer, which would mask an emitter that still wrote it).
git -C "$P" config core.hooksPath "$P/.git/no-hooks"
BEFORE="$(ncommits "$P")"
FILE="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add decision "extend, do not compete" --body "resume-contract.sh notes are explicitly not-in-git; build an additive tool instead of bending checkpoint's shape to fit.")"
AFTER="$(ncommits "$P")"
if [ "$AFTER" -eq $((BEFORE + 1)) ]; then ok "exactly one new commit landed"; else bad "commit count before=$BEFORE after=$AFTER"; fi
SUBJ="$(git -C "$P" log -1 --format=%s)"
case "$SUBJ" in "journal: [DECISION]"*) ok "commit subject carries type: $SUBJ" ;; *) bad "unexpected subject: $SUBJ" ;; esac
TRAILER_BODY="$(git -C "$P" log -1 --format=%b)"
if [ "$(printf '%s\n' "$TRAILER_BODY" | grep -Fxc 'Co-Authored-By: runhmd <318965969+runhmd@users.noreply.github.com>')" -eq 1 ]; then ok "exactly one Co-Authored-By: runhmd trailer"; else bad "runhmd trailer not present exactly once: $TRAILER_BODY"; fi
if printf '%s' "$TRAILER_BODY" | grep -qF "hmd@runheimdall.dev"; then bad "retired hmd@runheimdall.dev address still emitted: $TRAILER_BODY"; else ok "no retired hmd@runheimdall.dev address"; fi
CHANGED="$(git -C "$P" diff --name-only HEAD~1 HEAD)"
if [ "$(printf '%s\n' "$CHANGED" | wc -l | tr -d ' ')" -eq 1 ]; then ok "commit touched exactly one file (scoped add, not -A): $CHANGED"; else bad "commit touched more than the journal file: $CHANGED"; fi
if [ "$(dirty_count "$P")" -eq 0 ]; then ok "tree clean after commit"; else bad "tree still dirty after commit"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "D. NO-AUTOCOMMIT — entry still WRITTEN, but not committed:"
P="$(make_project)"
touch "$P/.heimdall-no-autocommit"
BEFORE="$(ncommits "$P")"
FILE="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add finding "no-autocommit path" --body "durability (the append) must never be skipped even when the commit side-effect is opted out.")"
AFTER="$(ncommits "$P")"
if [ -f "$FILE" ] && grep -q "no-autocommit path" "$FILE"; then ok "entry written to disk despite no-autocommit"; else bad "entry missing on disk"; fi
if [ "$AFTER" -eq "$BEFORE" ]; then ok "no commit created (no-autocommit respected)"; else bad "commit fired despite .heimdall-no-autocommit"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "E. INVALID TYPE — rejected outright, nothing written or committed:"
P="$(make_project)"
BEFORE="$(ncommits "$P")"
OUT="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add bogus-type "x" --body "y" 2>&1)"; RC=$?
if [ "$RC" -eq 2 ]; then ok "exit 2 on invalid type"; else bad "exit=$RC (want 2)"; fi
if printf '%s' "$OUT" | grep -qi "invalid type"; then ok "clear error message: $OUT"; else bad "unclear error: $OUT"; fi
if [ -d "$P/.planning/journal" ]; then bad "journal dir created despite rejection"; else ok "no journal dir created"; fi
if [ "$(ncommits "$P")" -eq "$BEFORE" ]; then ok "no commit created"; else bad "commit fired despite invalid type"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "F. MISSING SUBJECT — rejected, exit 2:"
P="$(make_project)"
OUT="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add finding "" --body "y" 2>&1)"; RC=$?
if [ "$RC" -eq 2 ]; then ok "exit 2 on empty subject"; else bad "exit=$RC (want 2): $OUT"; fi
if [ -d "$P/.planning/journal" ]; then bad "journal dir created despite missing subject"; else ok "no journal dir created"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "G. MISSING BODY — no --body, empty stdin: rejected, exit 2:"
P="$(make_project)"
OUT="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add finding "no body given" < /dev/null 2>&1)"; RC=$?
if [ "$RC" -eq 2 ]; then ok "exit 2 on missing body"; else bad "exit=$RC (want 2): $OUT"; fi
if [ -d "$P/.planning/journal" ]; then bad "journal dir created despite missing body"; else ok "no journal dir created"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "H. OVERSIZED BODY — rejected outright (not silently truncated):"
P="$(make_project)"
BIG="$(printf 'x%.0s' $(seq 1 5000))"
OUT="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add finding "too big" --body "$BIG" 2>&1)"; RC=$?
if [ "$RC" -eq 2 ]; then ok "exit 2 on oversized body"; else bad "exit=$RC (want 2)"; fi
if [ -d "$P/.planning/journal" ]; then bad "journal dir created despite oversized body"; else ok "no journal dir / no partial write created"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "I. REFUTED ALIAS — normalizes to [CORRECTION], the first-class type:"
P="$(make_project)"
FILE="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add refuted "headroom link to token-spend-forensics" --body "sibling agent measured token-spend-forensics.md is entirely innocent of any headroom link (100% context-lifecycle) — hmd's earlier claim tying the cost delta to headroom was wrong." --evidence "sibling agent measurement, token-spend-forensics.md content audit")"
if grep -q "\[CORRECTION\] headroom link" "$FILE"; then
  ok "refuted normalized to [CORRECTION] in the file"
else
  bad "alias did not normalize:
$(cat "$FILE" 2>/dev/null)"
fi
if grep -qi "\[REFUTED\]" "$FILE"; then bad "raw REFUTED leaked into the file (should be CORRECTION)"; else ok "no raw REFUTED tag leaked"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "J. SAME-DAY APPEND — one writer, one day, two adds: one header, two entries:"
P="$(make_project)"
F1="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add finding "first-entry" --body "body one")"
F2="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add finding "second-entry" --body "body two")"
if [ "$F1" = "$F2" ]; then ok "both adds resolved to the same file"; else bad "file path drifted: $F1 vs $F2"; fi
if [ "$(grep -c '^# Journal — ' "$F1")" -eq 1 ]; then ok "exactly one file header (not duplicated on 2nd add)"; else bad "file header duplicated"; fi
if [ "$(grep -c '^## ' "$F1")" -eq 2 ]; then ok "exactly two entry headers accumulated"; else bad "entry count wrong: $(grep -c '^## ' "$F1")"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "K. HAID OVERRIDE — HEIMDALL_HAID selects the per-writer filename shard:"
P="$(make_project)"
FA="$(cd "$P" && HEIMDALL_HAID="haid:writer.a" "$JRNL" add finding "from A" --body "a")"
FB="$(cd "$P" && HEIMDALL_HAID="haid:writer.b" "$JRNL" add finding "from B" --body "b")"
if [ "$FA" != "$FB" ]; then ok "different HEIMDALL_HAID values shard into different files"; else bad "both writers collided into one file"; fi
if printf '%s' "$FA" | grep -q "writer.a"; then ok "writer A slug reflected in filename"; else bad "writer A slug missing from: $FA"; fi
if printf '%s' "$FB" | grep -q "writer.b"; then ok "writer B slug reflected in filename"; else bad "writer B slug missing from: $FB"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "L. TODAY — prints today's file content for the resolved haid:"
P="$(make_project)"
( cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add finding "today-marker-entry" --body "body for today test" ) >/dev/null
OUT="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" today)"
if printf '%s' "$OUT" | grep -q "today-marker-entry"; then
  ok "today prints the entry just added"
else
  bad "today missing the entry:
$OUT"
fi
OUT2="$(cd "$P" && HEIMDALL_HAID="haid:nobody.here" "$JRNL" today)"
if [ -z "$OUT2" ]; then ok "today for a writer with no entries prints nothing (not an error)"; else bad "today printed unexpected content: $OUT2"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "M. TAIL — exactly the last N entries, most-recent-last:"
P="$(make_project)"
( cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add finding "tail-first" --body "1" ) >/dev/null
( cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add finding "tail-second" --body "2" ) >/dev/null
( cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add finding "tail-third" --body "3" ) >/dev/null
OUT="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" tail 2)"
if printf '%s' "$OUT" | grep -q "tail-second" && printf '%s' "$OUT" | grep -q "tail-third"; then
  ok "tail 2 contains the last two entries"
else
  bad "tail 2 missing an expected entry:
$OUT"
fi
if printf '%s' "$OUT" | grep -q "tail-first"; then bad "tail 2 leaked the older 3rd-from-last entry"; else ok "tail 2 correctly excludes the older entry"; fi
LAST_LINE_ENTRY="$(printf '%s' "$OUT" | grep '^## ' | tail -1)"
if printf '%s' "$LAST_LINE_ENTRY" | grep -q "tail-third"; then ok "most recent entry is last in output order"; else bad "ordering wrong, last header: $LAST_LINE_ENTRY"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "N. GREP — finds a planted string across journal files, file:line shape:"
P="$(make_project)"
( cd "$P" && HEIMDALL_HAID="haid:writer.a" "$JRNL" add finding "grep-target-alpha" --body "unique-needle-xyz here" ) >/dev/null
( cd "$P" && HEIMDALL_HAID="haid:writer.b" "$JRNL" add decision "unrelated" --body "nothing to see" ) >/dev/null
OUT="$(cd "$P" && "$JRNL" grep "unique-needle-xyz")"; RC=$?
if [ "$RC" -eq 0 ]; then ok "grep exits 0 on a match"; else bad "grep exit=$RC on a match"; fi
if printf '%s' "$OUT" | grep -q "unique-needle-xyz"; then
  ok "grep found the planted needle"
else
  bad "grep missed the needle:
$OUT"
fi
case "$OUT" in *:*:*) ok "output is file:line:content shaped" ;; *) bad "output not file:line shaped: $OUT" ;; esac
if printf '%s' "$OUT" | grep -q "writer.a"; then ok "match attributed to the writer.a shard file"; else bad "wrong shard matched"; fi
OUT2="$(cd "$P" && "$JRNL" grep "no-such-string-anywhere")"; RC2=$?
if [ "$RC2" -ne 0 ]; then ok "grep exits nonzero on no match (real grep semantics passthrough)"; else bad "grep exit=$RC2 on no match (want nonzero)"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "O. PATH — deterministic, does not require the file to exist:"
P="$(make_project)"
OUT="$(cd "$P" && "$JRNL" path --date 2020-01-01 --haid "haid:fixed.one")"
case "$OUT" in *".planning/journal/2020-01-01-haid_fixed.one.md") ok "path computed deterministically: $OUT" ;; *) bad "unexpected path: $OUT" ;; esac
if [ -f "$OUT" ]; then bad "path subcommand unexpectedly created the file"; else ok "path does not create the file"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "P. EVIDENCE LINE — --evidence renders a **Evidence:** line:"
P="$(make_project)"
FILE="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add finding "with evidence" --body "body text" --evidence "npm test exit 0, 47 passing")"
if grep -q "^\*\*Evidence:\*\* npm test exit 0, 47 passing$" "$FILE"; then
  ok "Evidence line rendered"
else
  bad "Evidence line missing/malformed:
$(cat "$FILE")"
fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "Q. ALL FOUR TYPES — finding/decision/correction/communication all accepted:"
P="$(make_project)"
ALL_OK=1
for t in finding decision correction communication; do
  F="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add "$t" "type-$t" --body "body for $t")" || ALL_OK=0
  U="$(printf '%s' "$t" | tr '[:lower:]' '[:upper:]')"
  grep -q "\[$U\] type-$t" "$F" 2>/dev/null || ALL_OK=0
done
if [ "$ALL_OK" -eq 1 ]; then ok "all four canonical types accepted and tagged correctly"; else bad "one or more types failed"; fi
rm -rf "$P"

# ─────────────────────────────────────────────────────────────────────────────
echo "R. SYNTAX — bash -n clean on heimdall-journal:"
if bash -n "$JRNL"; then ok "bash -n clean"; else bad "syntax error in $JRNL"; fi

# ─────────────────────────────────────────────────────────────────────────────
echo "S. NESTED PREFIX — leading 'journal: [X] ' prefixes are stripped from the subject:"
P="$(make_project)"
# Hooks off, as in section C: grade this tool's own commit message.
git -C "$P" config core.hooksPath "$P/.git/no-hooks"
FILE="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add communication "journal: [COMMUNICATION] journal: [COMMUNICATION] chore(release): v9.9.9" --body "a journal commit's own subject, fed back in")"; RC=$?
if [ "$RC" -eq 0 ]; then ok "add accepts a prefix-nested subject"; else bad "exit=$RC on a prefix-nested subject"; fi
if grep -Eq '^## [0-9T:Z-]+ — \[COMMUNICATION\] chore\(release\): v9\.9\.9$' "$FILE"; then
  ok "entry header carries the bare subject"
else
  bad "entry header kept a nested prefix:
$(cat "$FILE" 2>/dev/null)"
fi
SUBJ="$(git -C "$P" log -1 --format=%s)"
if [ "$SUBJ" = "journal: [COMMUNICATION] chore(release): v9.9.9" ]; then ok "commit subject carries exactly one journal prefix"; else bad "commit subject nested: $SUBJ"; fi
# Only a LEADING prefix goes: the same text mid-subject is content and survives.
FILE="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add finding "see journal: [FINDING] entry from yesterday" --body "text in the middle of a subject is content, not a prefix")"
if grep -Fq '[FINDING] see journal: [FINDING] entry from yesterday' "$FILE"; then
  ok "a 'journal: [X]' in the middle of a subject is kept verbatim"
else
  bad "mid-subject text was altered:
$(cat "$FILE" 2>/dev/null)"
fi
# The 200-char cap judges the stripped subject: nine prefixes are 225 chars on their own.
DEEP="$(printf 'journal: [COMMUNICATION] %.0s' 1 2 3 4 5 6 7 8 9)deep chain subject"
FILE="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add communication "$DEEP" --body "nine nested prefixes, past the length cap on raw size")"; RC=$?
if [ "$RC" -eq 0 ]; then ok "length cap judges the stripped subject (nine prefixes accepted)"; else bad "exit=$RC: a deep prefix chain was rejected on raw length"; fi
if grep -Eq '^## [0-9T:Z-]+ — \[COMMUNICATION\] deep chain subject$' "$FILE"; then
  ok "deep chain stripped to the bare subject"
else
  bad "deep chain not fully stripped:
$(cat "$FILE" 2>/dev/null)"
fi
rm -rf "$P"
# A subject that is nothing but prefixes has no real subject left: rejected like an empty one.
P="$(make_project)"
OUT="$(cd "$P" && HEIMDALL_HAID="$W" "$JRNL" add communication "journal: [COMMUNICATION] " --body "y" 2>&1)"; RC=$?
if [ "$RC" -eq 2 ]; then ok "a prefix-only subject is rejected as empty (exit 2)"; else bad "exit=$RC (want 2): $OUT"; fi
if [ -d "$P/.planning/journal" ]; then bad "journal dir created despite a prefix-only subject"; else ok "no journal dir created"; fi
rm -rf "$P"

echo ""
echo "heimdall-journal.test.sh: $PASS passed, $FAIL failed."
[ "$FAIL" -eq 0 ] || exit 1
exit 0
