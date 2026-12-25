#!/usr/bin/env bash
# test/suite-closure.test.sh -- THE STATIC DEPENDENCY CLOSURE OF A SUITE, AND THE PROOF THAT IT CANNOT MISS A DEPENDENCY IT CLAIMS TO SEE.
#
# WHAT IT TESTS. bin/heimdall-suite-closure (the launcher) and bin/lib/suite_closure.py (the engine): for every test/*.test.sh the
# set of tracked files its result can depend on (the closure), the closure hash (sha256 over sorted `path<TAB>mode<TAB>id`; the id is the blob id
# read from git objects, or, for a shell or Python file, the digest of what it is without its comments, blank lines and trailing blanks),
# the salt that invalidates every cached result at once, test/closure-hints.json (the escape hatch for what a static scan cannot see) and
# `verify-receipt`, which re-derives every closure hash at the graded commit instead of trusting a receipt's flag.
# bin/lib/hook-owned-path.sh decides which tracked paths are never part of any closure (the hooks' own journal and ledger writes).
#
# WHY IT EXISTS. A per-suite result cache is only safe if "this suite's closure did not change" really means "nothing it could read
# changed". A closure that misses an edge turns a cached green into a hidden regression, so the engine is graded the way the oracles
# are: by MUTATION. Each kind of dependency below is edited one byte at a time in a throwaway git repo built from real files (no mocks),
# and the suite's closure hash MUST change; an unrelated edit MUST NOT. `falsifiability: <killed>/<total>` counts the dependency
# mutations noticed over the ones made, and the run is red unless that is 1.0.
#
# Proven here:
#   A  the CLI on the real repo (HEAD, read from git objects): one `suite<TAB>sha` line per test/*.test.sh, bin/heimdall is in the
#      closure of test/banner-version.test.sh, the salt is a sha256
#   B  the fixture's CLI contract: hash-all / hash / deps agree, `deps` lists exactly what is hashed, output is deterministic,
#      a dirty tree is REFUSED (a cache key must describe HEAD) while --rev reads objects only
#   C  mutation proof, one fixture suite per dependency kind: source of a library, exec by PATH basename, a data file read by path,
#      a directory token with fixture files, a test/lib helper, a dispatcher sub-command, a wildcard (git ls-files), hints `extra`,
#      a header comment in a SUITE, a transitive dependency through an executable, hints `always_run`; plus the precision half:
#      an edit to an unrelated file, to a dispatcher arm nobody invoked, and to a tool only an executable's COMMENT names changes nothing,
#      and neither does a comment, a blank line or a trailing blank in a shell or Python dependency -- unless what reads that file reads its
#      text: a suite that greps it or enumerates its directory, the whole-tree suites, a script that prints its own header (--help), a file
#      that cannot be tokenized. Here-document bodies, multi-line strings and a line joined by a backslash are never touched.
#      A here-document written to a file keeps its edges (it may be a script a later command runs: k32), and the git mode of a file (an
#      exec bit, or a symlink swapped in for a file with the same bytes) is part of the hash.
#   D  hints are validated (an `extra` path that names nothing, an unknown key, a non-boolean refuse; they never silently no-op)
#   E  the salt moves with test/run-all.sh (its code, not its full-line comments), the two runner libraries test/lib/run-all-guards.sh and
#      test/lib/py-pin.sh, bin/lib/sweep-chain.sh, bin/lib/hook-owned-path.sh, the hints file and bin/lib/suite-cache.sh -- and not with a
#      comment of run-all.sh, a per-suite test/lib helper (a closure edge, section C) or an unrelated file. A heredoc body line that starts
#      with # makes the run-all.sh comment stripper unsafe, so its raw blob is salted then; a here-string (<<<) starts no heredoc; the REAL
#      run-all.sh is proven to stay on the stripper
#   F  verify-receipt: a green cold receipt and a green cache-composed receipt pass; each field of the cache block mutated alone is
#      refused with its reason (stale closure, old entry, salt, under-audited, missing suite, forged head, lying `cold`, ...); a gate
#      may only TIGHTEN the age limit and RAISE the audit share; an ARCHIVED receipt keeps verifying: an entry's age is counted from the
#      receipt's own finished_at (what it was when the receipt was written), never from today
#   G  the normal forms themselves (test/lib/suite_closure_normalize_cases.py): for shell, every here-document form, every quoting form and a
#      backslash continuation; for Python, comments, docstrings, the shebang and the encoding cookie; which file is shell, which is Python
#   H  verify-receipt salts the engine as COMMITTED at the receipt's own commit: editing the engine afterwards does not make an archived
#      receipt unverifiable, and a receipt cannot be moved to a commit whose engine differs from the one its salt was computed with
#
# HERMETIC: the fixture lives under $TMPDIR with its own HOME; nothing touches the real receipts or the real work tree.
# EXIT: 0 = every proof holds and falsifiability is 1.0; 1 = anything else.
# shellcheck disable=SC2016  # the fixture files are written LITERALLY: their $VARs must reach the file unexpanded
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
CLI="$ROOT/bin/heimdall-suite-closure"

PASS=0; FAIL=0; KILLED=0; MUTANTS=0
ok()  { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2" >&2; return 0; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got [$2] want [$3]"; fi; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "missing [$3] in: $(printf '%s' "$2" | tail -c 600)" ;; esac; }
# mutant NAME yes|no [DETAIL] -- a dependency mutation the engine MUST notice; counts toward falsifiability
mutant() {
  MUTANTS=$((MUTANTS+1))
  if [ "$2" = yes ]; then KILLED=$((KILLED+1)); ok "mutant killed: $1"; else bad "mutant SURVIVED: $1" "${3:-}"; fi
}

for tool in git jq python3; do command -v "$tool" >/dev/null 2>&1 || { echo "FATAL: $tool required" >&2; exit 2; }; done
[ -x "$CLI" ] || { echo "FATAL: $CLI is missing or not executable" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hmd-closure.XXXXXX")"
[ -n "$WORK" ] || { echo "FATAL: mktemp failed" >&2; exit 2; }
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home"
export HOME="$WORK/home"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR HMD_SUITE_CACHE_MAX_DAYS HMD_SUITE_CACHE_AUDIT_PCT

echo "════════════════════════════════════════════════════════════════"
echo "suite closure: static dependency closure, closure hash, salt, verify-receipt"
echo "════════════════════════════════════════════════════════════════"

# ── A. the real repo, HEAD read from git objects (never the work tree) ───────────────────────────────────────────────
echo "── A. the CLI on the real repo"
if [ -e "$ROOT/.git" ]; then
  REAL_TSV="$WORK/real.tsv"
  "$CLI" hash-all --repo "$ROOT" --rev HEAD > "$REAL_TSV" 2>"$WORK/real.err"; rc=$?
  eq "A1 hash-all --rev HEAD exits 0 on the real repo" "$rc" 0
  want_n="$(git -C "$ROOT" ls-tree -r --name-only HEAD -- test | grep -c '^test/[^/]*\.test\.sh$')"
  eq "A2 one line per test/*.test.sh at HEAD ($want_n)" "$(wc -l < "$REAL_TSV" | tr -d ' ')" "$want_n"
  bad_lines="$(grep -cvE '^test/[^/]+\.test\.sh	[0-9a-f]{64}$' "$REAL_TSV" || true)"
  eq "A3 every line is  suite<TAB>64 hex" "$bad_lines" 0
  banner_deps="$("$CLI" deps --suite test/banner-version.test.sh --repo "$ROOT" --rev HEAD 2>/dev/null)"
  case "$(printf '%s\n' "$banner_deps" | grep -x 'bin/heimdall')" in bin/heimdall) ok "A4 bin/heimdall is in the closure of test/banner-version.test.sh" ;; *) bad "A4 bin/heimdall missing from the closure of test/banner-version.test.sh" ;; esac
  has "A5 the suite is in its own closure" "$banner_deps" "test/banner-version.test.sh"
  real_salt="$("$CLI" salt --repo "$ROOT" --rev HEAD 2>/dev/null)"
  if printf '%s' "$real_salt" | grep -qE '^[0-9a-f]{64}$'; then ok "A6 salt is a sha256"; else bad "A6 salt is a sha256" "got [$real_salt]"; fi
else
  echo "  SKIP A (not a git checkout: $ROOT/.git is absent)"
fi

# ── fixture: a git repo of REAL files, one suite per dependency kind ─────────────────────────────────────────────────
FIX="$WORK/fix"
mk() { # PATH LINE... -- write fixture file PATH (directories created), one LINE per argument
  local p="$1"; shift
  mkdir -p "$(dirname "$FIX/$p")"
  printf '%s\n' "$@" > "$FIX/$p"
}
mkh() { # PATH -- write fixture file PATH (directories created) from stdin, byte for byte: trailing blanks, a here-document and a continuation survive
  mkdir -p "$(dirname "$FIX/$1")"; cat > "$FIX/$1"
}
suite() { # NAME LINE... -- a fixture suite that prints a result line the way real ones do
  local n="$1"; shift
  mk "test/$n.test.sh" '#!/usr/bin/env bash' "$@" 'echo "1 passed, 0 failed"'
}
gitf() { git -C "$FIX" "$@"; }
commit_all() { gitf add -A && gitf commit -q --no-verify -m "${1:-change}"; }

# the shell and Python files whose comments the hash ignores, and the places where it must not: each holds one thing a careless stripper would
# get wrong (a here-document body, a multi-line string, a continuation, a script that prints its own header, a file that cannot be tokenized)
build_normal_fixtures() {
  mkh bin/pyhelper.py <<'FIXTURE'
#!/usr/bin/env python3
"""pyhelper: a docstring is visible at run time (__doc__), so it stays in the hash."""
# a comment only a human reads
import sys


def greet(name):
    # an inner comment
    return "hello " + name   # a trailing comment


if __name__ == "__main__":
    print(greet(sys.argv[0]))
FIXTURE
  mkh bin/pybroken.py <<'FIXTURE'
#!/usr/bin/env python3
x = """a string that is never closed
# a line inside it
FIXTURE
  mk bin/heredoc.sh '#!/usr/bin/env bash' '# a header comment' "cat <<'EOF'" '# a body line that only looks like a comment' 'payload   ' 'EOF' \
    '# a comment after the here-document' 'echo done   '
  mkh bin/quoted.sh <<'FIXTURE'
#!/usr/bin/env bash
msg='first line
# a quoted line that only looks like a comment
last line'
echo "$msg"
echo hi # don't let this apostrophe open a quote
# a real comment after it
echo after
FIXTURE
  mk bin/contin.sh '#!/usr/bin/env bash' 'echo one \' '# the comment between two halves of one command' '  two' 'echo a \ ' 'echo b'
  mkh bin/selfread.sh <<'FIXTURE'
#!/usr/bin/env bash
# selfread: prints its own header as --help
# second header line
SELF="$0"
usage() { sed -n '2,3p' "$SELF"; }
usage
FIXTURE
  mkh bin/selfread2.sh <<'FIXTURE'
#!/usr/bin/env bash
# selfread2: the direct form
usage() { grep '^#' "$0"; }
usage
FIXTURE
  mkh bin/selfread3.sh <<'FIXTURE'
#!/usr/bin/env bash
# selfread3: the full path of the script, built from dirname and basename
# second header line
SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
usage() { sed -n '2,3p' "$SELF"; }
usage
FIXTURE
  mkh bin/nested.sh <<'FIXTURE'
#!/usr/bin/env bash
x="$(printf %s "a
# looks like a comment inside the nested string
b")"
echo "$x"
FIXTURE
  mkh bin/pyself.py <<'FIXTURE'
#!/usr/bin/env python3
# pyself header v1
import sys
print(open(sys.argv[0]).read())
FIXTURE
  mkh bin/readme-tool <<'FIXTURE'
#!/usr/bin/env bash
# a note about the tool v1
echo tool
FIXTURE
  mkh libdir/one.sh <<'FIXTURE'
#!/usr/bin/env bash
# one v1
echo one
FIXTURE
  mkh libdir/two.sh <<'FIXTURE'
#!/usr/bin/env bash
# two v1
echo two
FIXTURE
}

# what a tool only SAYS (no edge) and what it may read or run (an edge, or the engine is not sure and keeps it), the dispatcher's callers, and the files a tool reads as text
build_display_fixtures() {
  mkh bin/helptool <<'FIXTURE'
#!/usr/bin/env bash
echo "see docs/guide.md for the long story"
printf '%s\n' "run bin/helptarget to try it" >&2
cat <<'EOF'
Usage: helptool
  docs/manual.md describes every flag
EOF
echo "done"   # see docs/trailer.md
FIXTURE
  mk docs/guide.md 'guide v1'; mk docs/manual.md 'manual v1'; mk docs/trailer.md 'trailer v1'
  mk bin/helptarget '#!/usr/bin/env bash' 'echo helptarget v1'
  mkh bin/readtool <<'FIXTURE'
#!/usr/bin/env bash
DOC="$(dirname "$0")/../docs/read.md"
cat "$DOC"
FIXTURE
  mk docs/read.md 'read v1'
  mkh bin/valuetool <<'FIXTURE'
#!/usr/bin/env bash
echo "docs/value.md"
FIXTURE
  mk docs/value.md 'value v1'
  mkh bin/gentool <<'FIXTURE'
#!/usr/bin/env bash
echo "exec bin/genpayload now" >> "$HOME/hook.sh"
echo "run bin/pipedtarget now" | sh
FIXTURE
  mk bin/genpayload '#!/usr/bin/env bash' 'echo genpayload v1'
  mk bin/pipedtarget '#!/usr/bin/env bash' 'echo pipedtarget v1'
  mkh bin/binuser.sh <<'FIXTURE'
#!/usr/bin/env bash
FACE_BIN="$(dirname "$0")/heimdall-face"
echo "run hmd other to see more"
"$FACE_BIN" "$1"
FIXTURE
  mk bin/heimdall-face '#!/usr/bin/env bash' 'echo face v1'
  mkh bin/grepper.sh <<'FIXTURE'
#!/usr/bin/env bash
REPO="$(cd "$(dirname "$0")/.." && pwd)"
grep -q needle "$REPO/bin/commented-lib.sh"
FIXTURE
  mk bin/commented-lib.sh '#!/usr/bin/env bash' '# lib note v1' 'lib() { :; }'
}

build_fixture() {
  mkdir -p "$FIX"
  gitf init -q
  gitf config user.email t@example.com; gitf config user.name T
  gitf config commit.gpgsign false; gitf config core.hooksPath /dev/null
  mk bin/dep.sh '#!/usr/bin/env bash' '. "$(dirname "$0")/dep-inner.sh"' 'echo dep v1'
  mk bin/dep-inner.sh '#!/usr/bin/env bash' 'echo inner v1'
  mk bin/tool-x '#!/usr/bin/env bash' 'echo tool-x v1'
  mk data/config.txt 'config v1'
  printf '%s' 'swap-target' > "$FIX/data/swap.txt"        # no newline: the same blob as a symlink that points at swap-target
  mk bin/heredoc-target '#!/usr/bin/env bash' 'echo heredoc-target v1'
  mk fixtures/dir/a.txt 'a v1'
  mk fixtures/dir/b.txt 'b v1'
  mk test/lib/helper.sh '#!/usr/bin/env bash' 'helper() { echo helper v1; }'
  # the runner's own infrastructure (what the salt covers): the two runner libraries in test/lib and the two shared policy libraries in bin/lib
  mk test/lib/run-all-guards.sh '#!/usr/bin/env bash' 'guards() { echo guards v1; }'
  mk test/lib/py-pin.sh '#!/usr/bin/env bash' 'pin() { echo pin v1; }'
  mk bin/lib/sweep-chain.sh '#!/usr/bin/env bash' 'chain() { echo chain v1; }'
  mk bin/lib/hook-owned-path.sh '#!/usr/bin/env bash' 'owned() { echo owned v1; }'
  mk bin/heimdall '#!/usr/bin/env bash' 'unused_helper() {' '  "$PLUGIN_DIR/bin/heimdall-lazy"' '}' 'called_helper() {' '  "$PLUGIN_DIR/bin/heimdall-called"' '}' \
    'case "${1:-}" in' '  sub)' '    called_helper' '    exec "$PLUGIN_DIR/bin/heimdall-sub" "$@"' '    ;;' \
    '  other)' '    exec "$PLUGIN_DIR/bin/heimdall-other" "$@"' '    ;;' '  *)' '    echo usage' '    ;;' 'esac'
  mk bin/heimdall-lazy '#!/usr/bin/env bash' 'echo lazy v1'
  mk bin/heimdall-called '#!/usr/bin/env bash' 'echo called v1'
  mk bin/heimdall-sub '#!/usr/bin/env bash' 'echo sub v1'
  mk bin/heimdall-other '#!/usr/bin/env bash' 'echo other v1'
  mk bin/hmd '#!/usr/bin/env bash' 'dir="$(cd "$(dirname "$0")" && pwd)"' 'exec "$dir/heimdall" "$@"'
  mk extra/hinted.txt 'hinted v1'
  mk unrelated/noise.txt 'noise v1'
  mk bin/mentions.sh '#!/usr/bin/env bash' '# calls bin/never-run-tool' 'echo hi'
  mk bin/never-run-tool '#!/usr/bin/env bash' 'echo never v1'
  mk bin/mentions-code.sh '#!/usr/bin/env bash' '"$(dirname "$0")/run-tool"'
  mk bin/run-tool '#!/usr/bin/env bash' 'echo run-tool v1'
  mk bin/commented-tool '#!/usr/bin/env bash' 'echo commented v1'
  build_display_fixtures
  build_normal_fixtures
  mk test/run-all.sh '#!/usr/bin/env bash' '# the fixture runner: verify-receipt reads only its live list' 'live_reason() {' '  # a live suite is never cached' \
    '  case "$(basename "$1")" in' '    *-deployed.test.sh)' '      echo "deployed" ;;' \
    '    *) echo "" ;;' '  esac' '}'
  mk test/closure-hints.json '{"test/k8-hint.test.sh":{"extra":["extra/hinted.txt"]},"test/k11-always.test.sh":{"always_run":true}}'
  suite k1-source 'REPO="$(cd "$(dirname "$0")/.." && pwd)"' '. "$REPO/bin/dep.sh"'
  suite k2-path 'out="$(tool-x)"'
  suite k3-data 'cat "$REPO/data/config.txt" >/dev/null'
  suite k4-dir 'ls "$REPO/fixtures/dir" >/dev/null'
  suite k5-lib 'HERE="$(cd "$(dirname "$0")" && pwd)"' '. "$HERE/lib/helper.sh"'
  suite k6-dispatch '"$REPO/bin/hmd" sub'
  suite k7-wild 'git ls-files | head -1 >/dev/null'
  suite k8-hint 'echo hinted'
  suite k9-comment '# exercises bin/commented-tool' 'echo ok'
  suite k10-nocomment '"$REPO/bin/mentions.sh"'
  suite k10b-code '"$REPO/bin/mentions-code.sh"'
  suite k11-always 'echo always'
  suite x-deployed 'echo live'
  suite k12-py 'python3 "$REPO/bin/pyhelper.py"'
  suite k13-pybroken 'python3 "$REPO/bin/pybroken.py"'
  suite k14-heredoc '"$REPO/bin/heredoc.sh"'
  suite k15-quoted '"$REPO/bin/quoted.sh"'
  suite k16-cont '"$REPO/bin/contin.sh"'
  suite k17-selfread '"$REPO/bin/selfread.sh"' '"$REPO/bin/selfread2.sh"'
  suite k18-greps 'grep -q needle "$REPO/bin/readme-tool"'
  suite k18b-execs '"$REPO/bin/readme-tool"'
  suite k19-dirgrep 'grep -rq needle "$REPO/libdir"'
  suite k19b-dirpath 'LIB="$REPO/libdir"'
  suite k17b-selfread3 '"$REPO/bin/selfread3.sh"'
  suite k22-help '"$REPO/bin/helptool"'
  suite k23-read '"$REPO/bin/readtool"'
  suite k24-value '"$REPO/bin/valuetool"'
  suite k25-generated '"$REPO/bin/gentool"'
  suite k26-dyn '"$REPO/bin/hmd" "$sub"'
  suite k27-bin '"$REPO/bin/binuser.sh"'
  suite k28-toolgreps '"$REPO/bin/grepper.sh"'
  suite k29-sources '. "$REPO/bin/commented-lib.sh"'
  suite k30-nested '"$REPO/bin/nested.sh"'
  suite k31-pyself 'python3 "$REPO/bin/pyself.py"'
  suite k32-genscript 'd="$(mktemp -d)"' 'cat > "$d/run.sh" <<EOF' '"$REPO/bin/heredoc-target" --now' 'EOF' 'bash "$d/run.sh"'
  suite k33-swap 'cat "$REPO/data/swap.txt" >/dev/null'
  local i=1 n
  while [ "$i" -le 30 ]; do n="$(printf 'p%02d' "$i")"; suite "$n" 'echo plain'; i=$((i+1)); done
  commit_all base >/dev/null 2>&1
}
build_fixture
BASE="$(gitf rev-parse HEAD)"
SUITES_N="$(find "$FIX/test" -maxdepth 1 -name '*.test.sh' | wc -l | tr -d ' ')"

BASE_TSV="$WORK/base.tsv"; MUT_TSV="$WORK/mut.tsv"
hashes() { "$CLI" hash-all --repo "$FIX" 2>"$WORK/hashes.err"; }
hashes > "$BASE_TSV"
[ -s "$BASE_TSV" ] || { echo "FATAL: hash-all produced nothing on the fixture: $(cat "$WORK/hashes.err")" >&2; exit 1; }
pick() { awk -F'\t' -v s="test/$2.test.sh" '$1 == s {print $2}' "$1"; }

# ── B. the fixture's CLI contract ────────────────────────────────────────────────────────────────────────────────────
echo "── B. CLI contract on the fixture"
eq "B1 hash-all prints one line per suite ($SUITES_N)" "$(wc -l < "$BASE_TSV" | tr -d ' ')" "$SUITES_N"
hashes > "$WORK/again.tsv"
eq "B2 hash-all is deterministic" "$(cat "$BASE_TSV")" "$(cat "$WORK/again.tsv")"
eq "B3 hash --suite test/x == its hash-all line" "$("$CLI" hash --suite test/k1-source.test.sh --repo "$FIX")" "$(pick "$BASE_TSV" k1-source)"
eq "B4 hash --suite accepts the bare file name" "$("$CLI" hash --suite k1-source.test.sh --repo "$FIX")" "$(pick "$BASE_TSV" k1-source)"
eq "B5 deps k1 = the suite, bin/dep.sh and what it sources (sorted)" "$("$CLI" deps --suite test/k1-source.test.sh --repo "$FIX")" \
  "$(printf '%s\n' bin/dep-inner.sh bin/dep.sh test/k1-source.test.sh)"
eq "B6 deps k6 follows ONLY the invoked dispatcher arm and the function that arm calls (not the function nobody calls)" "$("$CLI" deps --suite test/k6-dispatch.test.sh --repo "$FIX")" \
  "$(printf '%s\n' bin/heimdall bin/heimdall-called bin/heimdall-sub bin/hmd test/k6-dispatch.test.sh)"
eq "B7 deps k4 pulls every file under the directory token" "$("$CLI" deps --suite test/k4-dir.test.sh --repo "$FIX")" \
  "$(printf '%s\n' fixtures/dir/a.txt fixtures/dir/b.txt test/k4-dir.test.sh)"
eq "B8 deps k10 ignores a tool only an executable's COMMENT names" "$("$CLI" deps --suite test/k10-nocomment.test.sh --repo "$FIX")" \
  "$(printf '%s\n' bin/mentions.sh test/k10-nocomment.test.sh)"
eq "B9 deps k9 counts the header COMMENT of a suite" "$("$CLI" deps --suite test/k9-comment.test.sh --repo "$FIX")" \
  "$(printf '%s\n' bin/commented-tool test/k9-comment.test.sh)"
eq "B10 deps k7 (git ls-files) is every tracked file" "$("$CLI" deps --suite test/k7-wild.test.sh --repo "$FIX" | wc -l | tr -d ' ')" "$(gitf ls-files | wc -l | tr -d ' ')"
has "B11 deps k8 holds the hinted file" "$("$CLI" deps --suite test/k8-hint.test.sh --repo "$FIX")" "extra/hinted.txt"
printf '{}\n' > "$WORK/empty-hints.json"
case "$("$CLI" deps --suite test/k8-hint.test.sh --repo "$FIX" --hints "$WORK/empty-hints.json")" in
  *extra/hinted.txt*) bad "B12 --hints replaces the hints file (the hinted file is still there)" ;;
  *) ok "B12 --hints replaces the hints file (no hinted file without the hint)" ;;
esac
# a dirty tree is refused: a cache key must describe HEAD, and the suite would run against the work tree
printf 'x' >> "$FIX/bin/dep.sh"
"$CLI" hash-all --repo "$FIX" >"$WORK/d.out" 2>"$WORK/d.err"; rc=$?
if [ "$rc" -ne 0 ] && grep -qi 'uncommitted' "$WORK/d.err"; then ok "B13 hash-all refuses a tree with an uncommitted edit (exit $rc)"; else bad "B13 hash-all refuses a dirty tree" "rc=$rc $(cat "$WORK/d.err")"; fi
"$CLI" hash --suite test/k1-source.test.sh --repo "$FIX" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ]; then ok "B14 hash refuses it too"; else bad "B14 hash refuses a dirty tree"; fi
eq "B15 --rev HEAD reads git objects only: the dirty tree changes nothing" "$("$CLI" hash-all --repo "$FIX" --rev HEAD)" "$(cat "$BASE_TSV")"
gitf checkout -q -- bin/dep.sh
"$CLI" hash-all --repo "$FIX" >/dev/null 2>&1; eq "B16 clean again: hash-all exits 0" "$?" 0
"$CLI" bogus >/dev/null 2>&1; eq "B17 an unknown sub-command exits 2" "$?" 2
"$CLI" hash --repo "$FIX" >/dev/null 2>&1; eq "B18 hash without --suite exits 2" "$?" 2
"$CLI" hash --suite test/no-such.test.sh --repo "$FIX" >/dev/null 2>&1; eq "B19 a suite that does not exist exits 2" "$?" 2
"$CLI" hash-all --repo "$WORK" >/dev/null 2>&1; eq "B20 a directory that is not a git repository exits 2" "$?" 2
has "B21 --help names every sub-command" "$("$CLI" --help 2>&1)" "verify-receipt"
eq "B22 deps k22: text a tool only prints (echo, printf, a bare cat here-document, a trailing comment) is no edge" "$("$CLI" deps --suite test/k22-help.test.sh --repo "$FIX")" \
  "$(printf '%s\n' bin/helptool test/k22-help.test.sh)"
eq "B23 deps k27: a variable named like a binary is not the dispatcher, and the words hmd other in text are no call" "$("$CLI" deps --suite test/k27-bin.test.sh --repo "$FIX")" \
  "$(printf '%s\n' bin/binuser.sh bin/heimdall-face test/k27-bin.test.sh)"
eq "B24 deps k26: a word nobody can read follows every arm and the functions they call" "$("$CLI" deps --suite test/k26-dyn.test.sh --repo "$FIX")" \
  "$(printf '%s\n' bin/heimdall bin/heimdall-called bin/heimdall-other bin/heimdall-sub bin/hmd test/k26-dyn.test.sh)"
eq "B25 deps k32: a here-document written to a file (cat > f <<EOF) keeps its edges, the generated script runs bin/heredoc-target" "$("$CLI" deps --suite test/k32-genscript.test.sh --repo "$FIX")" \
  "$(printf '%s\n' bin/heredoc-target test/k32-genscript.test.sh)"

# ── C. mutation proof ────────────────────────────────────────────────────────────────────────────────────────────────
echo "── C. mutation proof: each dependency edited -> the closure hash changes; unrelated edits -> nothing changes"
subst() { # FILE OLD NEW -- replace the first OLD (literal text) in a fixture file; an OLD that is not there is a bug in this test, so it is loud
  python3 -I - "$FIX/$1" "$2" "$3" <<'PY' || bad "fixture edit: [$2] is not in $1"
import sys
path, old, new = sys.argv[1:4]
text = open(path, encoding="utf-8", newline="").read()
if old not in text:
    sys.exit(1)
open(path, "w", encoding="utf-8", newline="").write(text.replace(old, new, 1))
PY
}
mutate() { # FILE byte|comment|ws|chmod|symlink|sub|OLD|NEW -- one byte appended, a comment-only line appended, one newline (JSON stays valid), the exec bit set, the file replaced by a symlink to the text it held, or OLD replaced by NEW
  case "$2" in
    byte) printf 'x' >> "$FIX/$1" ;;
    comment) printf '# note\n' >> "$FIX/$1" ;;
    ws) printf '\n' >> "$FIX/$1" ;;
    chmod) chmod +x "$FIX/$1" ;;
    symlink) local target; target="$(cat "$FIX/$1")"; rm -f "$FIX/$1"; ln -s "$target" "$FIX/$1" ;;
    sub\|*) local rest="${2#sub|}"; subst "$1" "${rest%%|*}" "${rest#*|}" ;;
  esac
}
PROBE_OK=1
probe() { # FILE HOW -- commit the edit, hash every suite, put the repo back on the base commit
  mutate "$1" "$2"; commit_all "mutate $1 ($2)" >/dev/null 2>&1
  hashes > "$MUT_TSV"
  gitf reset -q --hard "$BASE"
  PROBE_OK=1
  if [ "$(wc -l < "$MUT_TSV" | tr -d ' ')" != "$SUITES_N" ]; then PROBE_OK=0; bad "probe $1 ($2): hash-all failed on the mutated commit" "$(cat "$WORK/hashes.err")"; fi
}
changed_set() { # the suites whose closure hash differs between base and mutated, sorted, space separated
  join -t "$(printf '\t')" <(sort "$BASE_TSV") <(sort "$MUT_TSV") \
    | awk -F'\t' '$2 != $3 {n = $1; sub(/^test\//, "", n); sub(/\.test\.sh$/, "", n); print n}' | sort | tr '\n' ' ' | sed 's/ $//'
}
# k11-always and k7-wild are the two suites whose closure is the whole tree: ANY edit changes them
expected() { printf '%s\n' "$@" k11-always k7-wild | sort -u | tr '\n' ' ' | sed 's/ $//'; }
# kill LABEL FILE HOW TARGET [ALSO...] -- edit FILE; TARGET's hash must change (a killed mutant), and exactly the expected set changes
kill() {
  local label="$1" file="$2" how="$3" target="$4"; shift 4
  probe "$file" "$how"
  [ "$PROBE_OK" = 1 ] || { mutant "$label" no "no hashes"; return; }
  local got want; got="$(changed_set)"; want="$(expected "$target" "$@")"
  case " $got " in *" $target "*) mutant "$label" yes ;; *) mutant "$label" no "$target did not change; changed: [$got]" ;; esac
  eq "   precision: only [$want] may change" "$got" "$want"
}
# same LABEL FILE HOW -- an edit that must change nothing but the whole-tree suites
same() {
  probe "$2" "$3"
  [ "$PROBE_OK" = 1 ] || return 0
  eq "$1" "$(changed_set)" "$(expected)"
}
kill "1 source: one byte of the sourced library bin/dep.sh" bin/dep.sh byte k1-source
kill "1 source: transitive, bin/dep.sh sources bin/dep-inner.sh" bin/dep-inner.sh byte k1-source
kill "2 PATH basename: one byte of bin/tool-x" bin/tool-x byte k2-path
kill "3 data file: one byte of data/config.txt" data/config.txt byte k3-data
kill "4 directory token: one byte of fixtures/dir/b.txt" fixtures/dir/b.txt byte k4-dir
kill "5 test/lib helper: one byte of test/lib/helper.sh" test/lib/helper.sh byte k5-lib
kill "6 dispatcher sub-command: one byte of bin/heimdall-sub" bin/heimdall-sub byte k6-dispatch k26-dyn
kill "6 dispatcher function: one byte of bin/heimdall-called, run by the function the invoked arm calls" bin/heimdall-called byte k6-dispatch k26-dyn
kill "6 dispatcher: one byte of bin/heimdall itself" bin/heimdall byte k6-dispatch k26-dyn
kill "7 wildcard (git ls-files): one byte of an unrelated file" unrelated/noise.txt byte k7-wild
kill "8 hints extra: one byte of the hinted extra/hinted.txt" extra/hinted.txt byte k8-hint
kill "9 suite comment: one byte of bin/commented-tool named only in the suite's header" bin/commented-tool byte k9-comment
kill "10 executable code mention: one byte of bin/mentions.sh" bin/mentions.sh byte k10-nocomment
kill "10 transitive: bin/mentions-code.sh runs bin/run-tool" bin/run-tool byte k10b-code
kill "11 hints always_run: one byte of an unrelated file" unrelated/noise.txt byte k11-always
same "C-p1 an unrelated edit changes only the whole-tree suites" unrelated/noise.txt byte
kill "26 a word nobody can read: every arm is followed, so one byte of bin/heimdall-other reaches k26-dyn and no suite that named another arm or none" bin/heimdall-other byte k26-dyn
kill 'a real read: cat "$DOC" in a tool, one byte of docs/read.md' docs/read.md byte k23-read
kill "uncertain is kept: an echo of a lone path is a value a function may hand back (docs/value.md)" docs/value.md byte k24-value
kill "uncertain is kept: an echo written to a file may be a generated script (bin/genpayload)" bin/genpayload byte k25-generated
kill "uncertain is kept: an echo piped on may be run (bin/pipedtarget)" bin/pipedtarget byte k25-generated
kill "28 a TOOL greps the file: a comment-only edit of bin/commented-lib.sh reaches the suite that runs the grepping tool, not the one that sources it" bin/commented-lib.sh 'sub|lib note v1|lib note v2' k28-toolgreps
same "C-p3 a tool only an executable's COMMENT names (bin/never-run-tool) adds no edge" bin/never-run-tool byte
same "C-p4 a function of the dispatcher that nothing calls (bin/heimdall-lazy) adds no edge" bin/heimdall-lazy byte
same "C-p5 a file named only in echo text (docs/guide.md) adds no edge" docs/guide.md byte
same "C-p6 a file named only in a bare cat here-document (docs/manual.md) adds no edge" docs/manual.md byte
same "C-p7 a tool named only in a printf message (bin/helptarget) adds no edge" bin/helptarget byte
same "C-p8 a file named only in a trailing comment (docs/trailer.md) adds no edge" docs/trailer.md byte
kill "32 here-document written to a file: one byte of bin/heredoc-target, which only the generated script runs" bin/heredoc-target byte k32-genscript
kill "33 file mode: chmod +x of bin/dep.sh with the same bytes (the closure hash covers the git mode)" bin/dep.sh chmod k1-source
kill "33 file mode: data/swap.txt replaced by a symlink with the same bytes (same blob id, mode 120000)" data/swap.txt symlink k33-swap

# What cannot change what a shell or Python file does is not in the closure hash. A suite that sources, runs or imports the file does not see it
# (only the whole-tree suites, which read every file as text, do); a here-document body, a multi-line string, a continuation, a script that
# prints its own header, a file that cannot be tokenized, and a suite that greps the file or enumerates its directory do.
same "N1 shell: a comment-only edit of the sourced library bin/dep.sh" bin/dep.sh comment
same "N2 shell: a comment-only edit of bin/tool-x, found by its PATH basename" bin/tool-x comment
same "N3 shell: a comment-only edit of the test/lib helper" test/lib/helper.sh comment
same "N4 shell: a blank line appended to bin/dep.sh" bin/dep.sh ws
same "N5 shell: a comment edited before a here-document" bin/heredoc.sh 'sub|a header comment|a header comment v2'
same "N6 shell: a comment edited after a here-document" bin/heredoc.sh 'sub|after the here-document|after the here-document v2'
same "N7 shell: trailing blanks removed from a code line" bin/heredoc.sh 'sub|echo done   |echo done'
same "N8 shell: a comment after a trailing comment that holds an apostrophe" bin/quoted.sh 'sub|a real comment after it|a real comment after it v2'
same "N9 python: a comment-only edit (a comment line appended)" bin/pyhelper.py comment
same "N10 python: a blank line appended" bin/pyhelper.py ws
same "N11 python: a comment inside a function" bin/pyhelper.py 'sub|an inner comment|an inner comment v2'
same "N12 python: a trailing comment" bin/pyhelper.py 'sub|a trailing comment|a trailing comment v2'
kill "14 here-document body: a # line inside it is data" bin/heredoc.sh 'sub|only looks like|only LOOKS like' k14-heredoc
kill "14 here-document body: trailing blanks inside it are data" bin/heredoc.sh 'sub|payload   |payload' k14-heredoc
kill "14 here-document: a code line after it" bin/heredoc.sh 'sub|echo done   |echo finished' k14-heredoc
kill "15 multi-line string: a # line inside it is data" bin/quoted.sh 'sub|only looks like a comment|only LOOKS like a comment' k15-quoted
kill "16 continuation: the comment line between the two halves of one command" bin/contin.sh 'sub|between two halves|between 2 halves' k16-cont
kill "16 continuation: a blank after the backslash is not a continuation" bin/contin.sh 'sub|echo a \ |echo a \' k16-cont
kill "17 prints its own header through a variable holding $0: its comments are its --help" bin/selfread.sh 'sub|second header line|second header LINE' k17-selfread
kill "17 prints its own header through $0: its comments are its --help" bin/selfread2.sh 'sub|the direct form|the DIRECT form' k17-selfread
kill "17 prints its own header through a path built from dirname and basename: its comments are its --help" bin/selfread3.sh 'sub|second header line|second header LINE' k17b-selfread3
kill "30 nested quoting the scanner cannot follow (a command substitution inside double quotes that runs past the line): a # line inside it is data" bin/nested.sh 'sub|looks like a comment|LOOKS like a comment' k30-nested
kill "31 a Python file that opens its own path: its comments are visible" bin/pyself.py 'sub|pyself header v1|pyself header v2' k31-pyself
kill "18 python code: a string in bin/pyhelper.py" bin/pyhelper.py 'sub|"hello "|"hi "' k12-py
kill "18 python docstring: it is visible at run time" bin/pyhelper.py 'sub|visible at run time|visible at RUN time' k12-py
kill "18 python shebang" bin/pyhelper.py 'sub|#!/usr/bin/env python3|#!/usr/bin/python3' k12-py
kill "19 python that cannot be tokenized is hashed as committed" bin/pybroken.py comment k13-pybroken
kill "20 greps the file: a comment-only edit of bin/readme-tool reaches the suite that reads it, not the one that runs it" bin/readme-tool 'sub|a note about the tool v1|a note about the tool v2' k18-greps
kill "20 greps the file: one byte of bin/readme-tool reaches both" bin/readme-tool byte k18-greps k18b-execs
kill "21 enumerates the directory: a comment-only edit of libdir/one.sh reaches the suite that greps it, not the one that names the path" libdir/one.sh 'sub|one v1|one v2' k19-dirgrep
kill "21 enumerates the directory: one byte of libdir/one.sh reaches both" libdir/one.sh byte k19-dirgrep k19b-dirpath

# ── D. hints are validated, never silently ignored ───────────────────────────────────────────────────────────────────
echo "── D. hints validation"
hint_refused() { # LABEL JSON REASON
  printf '%s\n' "$2" > "$WORK/hints.json"
  "$CLI" hash-all --repo "$FIX" --hints "$WORK/hints.json" >"$WORK/h.out" 2>"$WORK/h.err"; local rc=$?
  if [ "$rc" -eq 2 ] && grep -qiF -- "$3" "$WORK/h.err"; then ok "$1"; else bad "$1" "rc=$rc stderr=$(cat "$WORK/h.err")"; fi
}
hint_refused "D1 an extra path that names nothing is refused" '{"test/k8-hint.test.sh":{"extra":["no/such/path"]}}' "no/such/path"
hint_refused "D2 an unknown key is refused" '{"test/k8-hint.test.sh":{"extras":["extra/hinted.txt"]}}' "extras"
hint_refused "D3 always_run must be a boolean" '{"test/k8-hint.test.sh":{"always_run":"yes"}}' "always_run"
hint_refused "D4 the file must be a JSON object" '[1,2]' "object"
hint_refused "D5 invalid JSON is refused" '{not json' "hints"
printf '%s\n' '{"test/gone.test.sh":{"always_run":true}}' > "$WORK/hints.json"
"$CLI" hash-all --repo "$FIX" --hints "$WORK/hints.json" >/dev/null 2>"$WORK/h.err"; rc=$?
if [ "$rc" -eq 0 ] && grep -qF 'gone.test.sh' "$WORK/h.err"; then ok "D6 a hint for a suite that no longer exists warns on stderr and is ignored"; else bad "D6 hint for a removed suite" "rc=$rc $(cat "$WORK/h.err")"; fi

# ── E. the salt ──────────────────────────────────────────────────────────────────────────────────────────────────────
echo "── E. salt"
SALT0="$("$CLI" salt --repo "$FIX")"
if printf '%s' "$SALT0" | grep -qE '^[0-9a-f]{64}$'; then ok "E1 salt is a sha256"; else bad "E1 salt is a sha256" "got [$SALT0]"; fi
eq "E2 salt is stable" "$("$CLI" salt --repo "$FIX")" "$SALT0"
salt_after() { # FILE HOW -- the salt of a commit that edits FILE
  mutate "$1" "$2"; commit_all "salt probe" >/dev/null 2>&1
  SALT_NOW="$("$CLI" salt --repo "$FIX")"; gitf reset -q --hard "$BASE"
}
salt_moved() { # LABEL -- the probe just taken (SALT_NOW) must differ from the base salt: a killed mutant
  if [ -n "$SALT_NOW" ] && [ "$SALT_NOW" != "$SALT0" ]; then mutant "$1" yes; else mutant "$1" no "salt did not move ($SALT_NOW)"; fi
}
salt_kill() { # LABEL FILE HOW
  salt_after "$2" "$3"; salt_moved "$1"
}
salt_same() { # LABEL A B -- two probes must agree (and not be empty: an engine that failed twice would agree with itself)
  if [ -n "$2" ] && [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got [$2] want [$3] (empty = the engine failed)"; fi
}
# The narrowed salt (plan item 7) is the RUNNER's own infrastructure and nothing else: test/run-all.sh with its full-line comments stripped, the two runner libraries
# (test/lib/run-all-guards.sh, test/lib/py-pin.sh), bin/lib/sweep-chain.sh, bin/lib/hook-owned-path.sh, the hints, suite-cache.sh, the engine and the toolchain. The other
# test/lib files are per-suite helpers: closure edges (section C), so editing one re-runs the suites that name it and does not make the whole sweep cold.
salt_shebang() { # FILE -- the salt of a commit that rewrites FILE's first line (its shebang) to #!/bin/bash
  { printf '#!/bin/bash\n'; tail -n +2 "$FIX/$1"; } > "$WORK/shebang.next"; cat "$WORK/shebang.next" > "$FIX/$1"
  commit_all "salt probe: shebang" >/dev/null 2>&1
  SALT_NOW="$("$CLI" salt --repo "$FIX")"; gitf reset -q --hard "$BASE"
}
runall_salt() { # LINE... -- the salt of a commit whose test/run-all.sh is the fixture's text followed by LINE... (one per argument)
  { cat "$FIX/test/run-all.sh"; printf '%s\n' "$@"; } > "$WORK/runall.next"; cat "$WORK/runall.next" > "$FIX/test/run-all.sh"
  commit_all "salt probe: run-all.sh text" >/dev/null 2>&1
  SALT_NOW="$("$CLI" salt --repo "$FIX")"; gitf reset -q --hard "$BASE"
}
salt_kill "E3 salt moves with test/run-all.sh (one byte of code)" test/run-all.sh byte
salt_shebang test/run-all.sh
salt_moved "E3b salt moves with test/run-all.sh (its shebang line is not a comment)"
salt_after test/run-all.sh comment
eq "E3c a full-line comment appended to test/run-all.sh leaves the salt unchanged (a comment-only edit of the runner must not make the next sweep cold)" "$SALT_NOW" "$SALT0"
HD_OPEN="cat <<'EOF' >/dev/null"
TAB="$(printf '\t')"
# a heredoc body is DATA: a line of it that starts with # may be real input, so the stripper is unsafe and the raw blob is salted (a body edit then moves the salt)
runall_salt "$HD_OPEN" '# body line v1' 'payload' 'EOF'; HD1="$SALT_NOW"
runall_salt "$HD_OPEN" '# body line v2' 'payload' 'EOF'; HD2="$SALT_NOW"
if [ -n "$HD1" ] && [ -n "$HD2" ] && [ "$HD1" != "$HD2" ]; then mutant "E3d a heredoc body line starting with # is input: editing it moves the salt (raw-blob fallback)" yes
else mutant "E3d a heredoc body line starting with # is input: editing it moves the salt (raw-blob fallback)" no "salt did not move ($HD1 / $HD2)"; fi
# precision: a heredoc with no # line in its body keeps the stripper on, a here-string (<<<) starts no heredoc, and every heredoc form ends at its own delimiter
runall_salt "$HD_OPEN" 'payload' 'EOF' '# a note v1'; SP1="$SALT_NOW"
runall_salt "$HD_OPEN" 'payload' 'EOF' '# a note v2'; SP2="$SALT_NOW"
salt_same "E3e a heredoc body without a # line keeps the stripper on: a comment after it is ignored" "$SP2" "$SP1"
runall_salt 'read -r word <<< "text"' '# a note v1'; HS1="$SALT_NOW"
runall_salt 'read -r word <<< "text"' '# a note v2'; HS2="$SALT_NOW"
salt_same "E3f a here-string (<<<) starts no heredoc: a comment after it is ignored" "$HS2" "$HS1"
forms_salt() { # NOTE -- four heredoc forms back to back, then a full-line comment NOTE
  runall_salt 'cat <<-EOT >/dev/null' "${TAB}body one" "${TAB}EOT" 'cat <<"END OF" >/dev/null' 'body two' 'END OF' \
    'cat <<\BS >/dev/null' 'body three' 'BS' 'cat <<ONE <<TWO >/dev/null' 'body four' 'ONE' 'body five' 'TWO' "# $1"
}
forms_salt "note v1"; FM1="$SALT_NOW"
forms_salt "note v2"; FM2="$SALT_NOW"
salt_same "E3g every heredoc form ends at its own delimiter (<<- with a tab-indented terminator, a quoted delimiter with a space, a backslash one, two on a line)" "$FM2" "$FM1"
salt_after test/lib/helper.sh byte
eq "E4 salt does not move with a per-suite test/lib helper (a closure edge, not runner infrastructure)" "$SALT_NOW" "$SALT0"
salt_kill "E4b salt moves with test/lib/run-all-guards.sh (a runner library)" test/lib/run-all-guards.sh byte
salt_kill "E4c salt moves with test/lib/py-pin.sh (a runner library)" test/lib/py-pin.sh byte
salt_kill "E4d salt moves with bin/lib/sweep-chain.sh" bin/lib/sweep-chain.sh byte
salt_kill "E4e salt moves with bin/lib/hook-owned-path.sh as committed in the repo" bin/lib/hook-owned-path.sh byte
salt_kill "E5 salt moves with the hints file (a JSON-valid whitespace edit)" test/closure-hints.json ws
salt_after unrelated/noise.txt byte
eq "E6 salt does not move with an unrelated file" "$SALT_NOW" "$SALT0"
# the REAL run-all.sh: it has no heredoc, so the stripper stays on and a comment-only edit of it is invisible to the salt (finding 9: 2.4.8's comment-only fixes
# of run-all.sh would otherwise have made the next sweep cold)
REAL="$WORK/real-runall"; mkdir -p "$REAL/test"
git -C "$REAL" init -q; git -C "$REAL" config user.email t@example.com; git -C "$REAL" config user.name T
git -C "$REAL" config commit.gpgsign false; git -C "$REAL" config core.hooksPath /dev/null
cp "$ROOT/test/run-all.sh" "$REAL/test/run-all.sh"; git -C "$REAL" add -A; git -C "$REAL" commit -q --no-verify -m "the real run-all.sh"
RSALT0="$("$CLI" salt --repo "$REAL")"
printf '# a full-line comment appended to the real run-all.sh\n' >> "$REAL/test/run-all.sh"; git -C "$REAL" add -A; git -C "$REAL" commit -q --no-verify -m "comment only"
salt_same "E8 the REAL test/run-all.sh: a full-line comment leaves the salt unchanged (the stripper is on, not the raw-blob fallback)" "$("$CLI" salt --repo "$REAL")" "$RSALT0"
eq "E8b the real test/run-all.sh starts no heredoc (the premise of E8: nothing in it can make the stripper unsafe)" "$(grep -v '<<<' "$ROOT/test/run-all.sh" | grep -c '<<')" "0"
mk bin/lib/suite-cache.sh '#!/usr/bin/env bash' 'suite_cache_lookup() { :; }'
commit_all "add suite-cache.sh" >/dev/null 2>&1
SALT_NOW="$("$CLI" salt --repo "$FIX")"
if [ "$SALT_NOW" != "$SALT0" ]; then mutant "E7 salt moves when bin/lib/suite-cache.sh appears" yes; else mutant "E7 salt moves when bin/lib/suite-cache.sh appears" no; fi
gitf reset -q --hard "$BASE"

# ── F. verify-receipt ────────────────────────────────────────────────────────────────────────────────────────────────
echo "── F. verify-receipt"
iso_now() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }
days_ago() { date -u -v-"$1"d '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "$1 days ago" '+%Y-%m-%dT%H:%M:%SZ'; }
days_ahead() { date -u -v+"$1"d '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "$1 days" '+%Y-%m-%dT%H:%M:%SZ'; }
ZEROS="0000000000000000000000000000000000000000000000000000000000000000"
mkreceipt() { # OUT HEAD COLD CACHED AUDITED [REPO [CLI]] -- a receipt whose entries are every non-live suite at HEAD (x-deployed is live); REPO and CLI default to the fixture and the engine under test
  local out="$1" head="$2" cold="$3" cached="$4" audited="$5" repo="${6:-$FIX}" cli="${7:-$CLI}" now salt
  now="$(iso_now)"; salt="$("$cli" salt --repo "$repo" --rev "$head")" || return 1
  "$cli" hash-all --repo "$repo" --rev "$head" | grep -v 'deployed' \
    | jq -R -s --arg head "$head" --arg salt "$salt" --arg now "$now" --argjson cold "$cold" --argjson cached "$cached" --argjson audited "$audited" '
        (split("\n") | map(select(length > 0) | split("\t"))) as $rows
        | {finished_at: $now, head_sha: $head, tree_clean: true, exit_code: 0, kind: "full",
           cache: {mode: "closure", salt: $salt, suites_fresh: (($rows | length) - $cached), suites_cached: $cached, audited: $audited,
                   cold: $cold, oldest_entry_age_days: 0, entries: ($rows | map({suite: .[0], closure_sha: .[1], finished_at: $now}))}}' > "$out"
}
vr() { # RECEIPT [REPO [CLI]] -> VR_RC, VR_ERR
  "${3:-$CLI}" verify-receipt --repo "${2:-$FIX}" --receipt "$1" >"$WORK/vr.out" 2>"$WORK/vr.err"; VR_RC=$?; VR_ERR="$(cat "$WORK/vr.err")"
}
COLD="$WORK/cold.json"; GOOD="$WORK/good.json"
mkreceipt "$COLD" "$BASE" true 0 0 || bad "F0 could not build the cold receipt"
mkreceipt "$GOOD" "$BASE" false 22 20 || bad "F0 could not build the cache-composed receipt"
vr "$COLD"; eq "F1 a cold receipt (every suite fresh, the live suite absent) passes" "$VR_RC" 0
[ "$VR_RC" = 0 ] || printf '        %s\n' "$VR_ERR" >&2
vr "$GOOD"; eq "F2 a cache-composed receipt (22 cached, 20 audited of 42 hits) passes" "$VR_RC" 0
[ "$VR_RC" = 0 ] || printf '        %s\n' "$VR_ERR" >&2
rjq() { jq "$1" "$2" > "$WORK/r.mut.json"; }
rmut() { # LABEL FILTER REASON [BASE_RECEIPT] -- the receipt, mutated by one jq filter, MUST be refused (exit 1) and say why
  rjq "$2" "${4:-$GOOD}"; vr "$WORK/r.mut.json"
  if [ "$VR_RC" = 1 ] && printf '%s' "$VR_ERR" | grep -qiF -- "$3"; then mutant "receipt: $1" yes
  else mutant "receipt: $1" no "rc=$VR_RC want reason [$3], stderr=[$VR_ERR]"; fi
}
rpass() { # LABEL FILTER [BASE_RECEIPT] -- the mutated receipt is still fine (precision)
  rjq "$2" "${3:-$GOOD}"; vr "$WORK/r.mut.json"
  if [ "$VR_RC" = 0 ]; then ok "$1"; else bad "$1" "rc=$VR_RC stderr=[$VR_ERR]"; fi
}
OLD="$(days_ago 8)"; RECENT="$(days_ago 6)"
rmut "one entry's closure_sha is wrong (the closure changed since it was recorded)" ".cache.entries[2].closure_sha = \"$ZEROS\"" "closure"
rmut "an entry is 8 days old (limit 7)" ".cache.entries[3].finished_at = \"$OLD\"" "days old"
rmut "the salt differs (test infrastructure, hints, engine or toolchain changed)" ".cache.salt = \"$ZEROS\"" "salt"
rmut "audited (5) is under max(20, 10%) of the 42 hits" ".cache.audited = 5" "audited"
rmut "a non-live suite has no entry" ".cache.entries |= .[1:]" "no green entry"
rmut "an entry names a suite that does not exist at the graded commit" ".cache.entries += [{suite: \"test/ghost.test.sh\", closure_sha: \"$ZEROS\", finished_at: \"$(iso_now)\"}]" "ghost"
rmut "an entry is listed twice" ".cache.entries += [.cache.entries[0]]" "twice"
rmut "exit_code is not 0" ".exit_code = 1" "exit_code"
rmut "kind is not full" ".kind = \"incremental\"" "kind"
rmut "cache.mode is not closure" ".cache.mode = \"other\"" "mode"
rmut "cache.cold is true yet suites were served from the cache" ".cache.cold = true" "cold"
rmut "the receipt itself says full_equivalent is false" ".full_equivalent = false" "full_equivalent"
rmut "the cache block is missing" "del(.cache)" "cache"
rmut "an entry's closure_sha is not a sha256" ".cache.entries[0].closure_sha = \"nothex\"" "closure_sha"
rmut "head_sha names no commit" ".head_sha = \"$(printf 'f%.0s' $(seq 1 40))\"" "head_sha"
mutate bin/dep.sh byte; commit_all "dep edit" >/dev/null 2>&1; C1="$(gitf rev-parse HEAD)"; gitf reset -q --hard "$BASE"
rmut "head_sha moved to a commit where a dependency of k1-source changed" ".head_sha = \"$C1\"" "closure"
rpass "F-p1 an entry 6 days old is still inside the limit" ".cache.entries[4].finished_at = \"$RECENT\""
rpass "F-p2 entries named by bare file name verify too" ".cache.entries |= map(.suite |= sub(\"^test/\"; \"\"))"
rpass "F-p3 a cold receipt is not aged out (every suite ran in that sweep)" ".cache.entries |= map(.finished_at = \"$OLD\")" "$COLD"
mutate unrelated/noise.txt byte; commit_all "later commit" >/dev/null 2>&1
vr "$GOOD"; eq "F-p4 the receipt is graded at ITS commit, not at whatever HEAD is now" "$VR_RC" 0
gitf reset -q --hard "$BASE"
# a gate may only TIGHTEN the age limit and RAISE the audit share
rjq ".cache.entries[4].finished_at = \"$RECENT\"" "$GOOD"
HMD_SUITE_CACHE_MAX_DAYS=5 "$CLI" verify-receipt --repo "$FIX" --receipt "$WORK/r.mut.json" >/dev/null 2>"$WORK/vr.err"; rc=$?
if [ "$rc" -eq 1 ] && grep -qi 'days old' "$WORK/vr.err"; then mutant "HMD_SUITE_CACHE_MAX_DAYS=5 tightens the limit: a 6-day entry is refused" yes; else mutant "HMD_SUITE_CACHE_MAX_DAYS=5 tightens the limit" no "rc=$rc $(cat "$WORK/vr.err")"; fi
rjq ".cache.entries[3].finished_at = \"$OLD\"" "$GOOD"
HMD_SUITE_CACHE_MAX_DAYS=30 "$CLI" verify-receipt --repo "$FIX" --receipt "$WORK/r.mut.json" >/dev/null 2>"$WORK/vr.err"; rc=$?
if [ "$rc" -eq 1 ]; then mutant "HMD_SUITE_CACHE_MAX_DAYS=30 cannot loosen the limit: an 8-day entry is still refused" yes; else mutant "HMD_SUITE_CACHE_MAX_DAYS=30 cannot loosen the limit" no "rc=$rc"; fi
HMD_SUITE_CACHE_AUDIT_PCT=100 "$CLI" verify-receipt --repo "$FIX" --receipt "$GOOD" >/dev/null 2>"$WORK/vr.err"; rc=$?
if [ "$rc" -eq 1 ] && grep -qi 'audited' "$WORK/vr.err"; then mutant "HMD_SUITE_CACHE_AUDIT_PCT=100 raises the share: 20 of 42 is under-audited" yes; else mutant "HMD_SUITE_CACHE_AUDIT_PCT=100 raises the share" no "rc=$rc $(cat "$WORK/vr.err")"; fi
HMD_SUITE_CACHE_AUDIT_PCT=1 "$CLI" verify-receipt --repo "$FIX" --receipt "$GOOD" >/dev/null 2>&1; eq "F-p5 HMD_SUITE_CACHE_AUDIT_PCT=1 cannot lower the share (the receipt still passes at the floor)" "$?" 0
printf '{"not":"a receipt"' > "$WORK/broken.json"
"$CLI" verify-receipt --repo "$FIX" --receipt "$WORK/broken.json" >/dev/null 2>&1; eq "F-p6 an unreadable receipt is refused (exit 1)" "$?" 1
"$CLI" verify-receipt --repo "$FIX" --receipt "$WORK/no-such-receipt.json" >/dev/null 2>&1; eq "F-p7 a missing receipt is refused (exit 1)" "$?" 1
# An ARCHIVED receipt (release/ship.sh's tag fallback grades receipts/full-green/<head_sha>.json long after the sweep) must keep verifying: an entry's age is what it was when the
# receipt was WRITTEN, so it is counted from the receipt's own finished_at, never from today (a cold receipt was never aged out; this one is cache-composed)
ARCH_AT="$(days_ago 20)"
ARCHIVED=".finished_at = \"$ARCH_AT\" | .cache.entries |= map(.finished_at = \"$ARCH_AT\")"
rpass "F-p8 an archived receipt (written 20 days ago, its oldest entry 6 days older than the receipt) verifies today" "$ARCHIVED | .cache.entries[4].finished_at = \"$(days_ago 26)\""
rmut "an entry was 8 days old when the receipt was written (limit 7), however long ago that was" "$ARCHIVED | .cache.entries[3].finished_at = \"$(days_ago 28)\"" "days old"
rmut "an entry finished a day AFTER the receipt that lists it" "$ARCHIVED | .cache.entries[2].finished_at = \"$(days_ago 19)\"" "future"
FUTURE_AT="$(days_ahead 2)"
rmut "a receipt and all its entries dated two days from now" ".finished_at = \"$FUTURE_AT\" | .cache.entries |= map(.finished_at = \"$FUTURE_AT\")" "future"
rmut "the receipt has no finished_at: nothing to count an entry's age from" "del(.finished_at)" "finished_at"
rmut "the receipt's finished_at is not a time" ".finished_at = \"yesterday\"" "finished_at"
# a stamp that has the shape and names no date is refused by name, never by a crash
for where in '.finished_at' '.cache.entries[1].finished_at'; do
  rjq "$where = \"2026-13-45T25:61:61Z\"" "$GOOD"; vr "$WORK/r.mut.json"
  if [ "$VR_RC" = 1 ] && printf '%s' "$VR_ERR" | grep -qiF 'finished_at' && ! printf '%s' "$VR_ERR" | grep -qF 'Traceback'; then mutant "receipt: $where names no date: refused by name, not by a crash" yes
  else mutant "receipt: $where names no date: refused by name, not by a crash" no "rc=$VR_RC $(printf '%s' "$VR_ERR" | tail -c 300)"; fi
done

# ── F2. the python3 version: part of the salt, so the refusal says so instead of blaming the tree ─────────────────────
echo "── F2. a receipt written under another python3"
salt_under_python() { # VERSION -- the salt of $FIX at BASE as a python3 of that version would compute it
  python3 -I -c '
import importlib.util, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("engine_under_test", sys.argv[1])
sc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sc)
sc.platform.python_version = lambda: sys.argv[4]
repo = sc.Repo(sys.argv[2])
print(sc.Graph(repo, repo.resolve(sys.argv[3]), edges=False).salt())' "$ROOT/bin/lib/suite_closure.py" "$FIX" "$BASE" "$1"
}
PY_NOW="$(python3 -I -c 'import platform; print(platform.python_version())')"
OTHERPY="$WORK/other python"; mkdir -p "$OTHERPY"   # a space in the name: the command printed must still be runnable
printf '#!/usr/bin/env bash\necho 9.9.9\n' > "$OTHERPY/python3"; chmod +x "$OTHERPY/python3"
# the receipt a sweep under python3 9.9.9 writes: its salt, its recorded version, and closure hashes this python3 does not reproduce
jq --arg s "$(salt_under_python 9.9.9)" --arg z "$ZEROS" '.cache.salt = $s | .cache.python_version = "9.9.9" | .cache.entries |= map(.closure_sha = $z)' "$GOOD" > "$WORK/py.json"
vrp() { PATH="$PATH:$OTHERPY" "$CLI" verify-receipt --repo "$FIX" --receipt "$1" "${@:2}" >/dev/null 2>"$WORK/vr.err"; VR_RC=$?; VR_ERR="$(cat "$WORK/vr.err")"; }
hasnt() { case "$2" in *"$3"*) bad "$1" "found [$3] in: $2" ;; *) ok "$1" ;; esac; }
vrp "$WORK/py.json" --rerun './release/ship.sh --npm-only'
eq "F2-1 the python3 mismatch alone is refused, with its own exit status" "$VR_RC" 3
has "F2-2 says which version wrote it" "$VR_ERR" "written under python3 9.9.9"
has "F2-3 says which is on PATH now" "$VR_ERR" "python3 on PATH now is $PY_NOW"
has "F2-4 names the directory in a ready-to-run command with the caller's own mode" "$VR_ERR" "PATH='$OTHERPY':\$PATH ./release/ship.sh --npm-only"
has "F2-5 says no sweep is needed" "$VR_ERR" "no sweep is needed"
hasnt "F2-6 does not list suites as changed" "$VR_ERR" "closure of"
jq '.cache.python_version = "9.9.8" | .cache.salt = $s' --arg s "$(salt_under_python 9.9.8)" "$WORK/py.json" > "$WORK/py-none.json"
vrp "$WORK/py-none.json"
eq "F2-7 still the python3 mismatch when no such python3 is installed" "$VR_RC" 3
has "F2-8 and it says none was found" "$VR_ERR" "no python3 9.9.8 was found"
jq '.cache.audited = 5' "$WORK/py.json" > "$WORK/py-more.json"; vrp "$WORK/py-more.json"
if [ "$VR_RC" = 1 ] && ! printf '%s' "$VR_ERR" | grep -qF 'no sweep is needed'; then mutant "F2: a second fault beside the python3 mismatch is a plain refusal (exit 1)" yes
else mutant "F2: a second fault beside the python3 mismatch" no "rc=$VR_RC $VR_ERR"; fi
jq 'del(.cache.python_version)' "$WORK/py.json" > "$WORK/py-old.json"; vrp "$WORK/py-old.json"
eq "F2-9 an older receipt without the version is refused as before (exit 1)" "$VR_RC" 1
has "F2-10 and says the python3 version may be the cause, naming the current one" "$VR_ERR" "may be the cause: python3 on PATH is $PY_NOW"
hasnt "F2-11 without the suite list" "$VR_ERR" "closure of"
jq --arg z "$ZEROS" '.cache.salt = $z | .cache.python_version = "9.9.9"' "$GOOD" > "$WORK/py-infra.json"; vrp "$WORK/py-infra.json"
if [ "$VR_RC" = 1 ] && printf '%s' "$VR_ERR" | grep -qF 'that alone does not explain it'; then mutant "F2: a genuine infrastructure change is not excused by a python3 mismatch (exit 1)" yes
else mutant "F2: a genuine infrastructure change beside a python3 mismatch" no "rc=$VR_RC $VR_ERR"; fi
jq --arg z "$ZEROS" --arg v "$PY_NOW" '.cache.salt = $z | .cache.python_version = $v' "$GOOD" > "$WORK/py-same.json"; vrp "$WORK/py-same.json"
eq "F2-12 a genuine infrastructure change under the same python3 is refused (exit 1)" "$VR_RC" 1
has "F2-13 with today's reason" "$VR_ERR" "salt changed: the test infrastructure"
hasnt "F2-14 and no python3 excuse" "$VR_ERR" "PATH now"

# ── G. the normal forms themselves ───────────────────────────────────────────────────────────────────────────────────
echo "── G. what the hash sees of a shell or Python file"
CASES_OUT="$WORK/cases.out"
python3 -I "$HERE/lib/suite_closure_normalize_cases.py" "$ROOT/bin/lib/suite_closure.py" > "$CASES_OUT" 2> "$WORK/cases.err"; rc=$?
eq "G0 the cases file runs to its end (exit 0)" "$rc" 0
[ "$rc" = 0 ] || printf '        %s\n' "$(tail -c 600 "$WORK/cases.err")" >&2
CASES_N="$(grep -Ec '^(same|diff|none) (ok|FAIL) ' "$CASES_OUT")"
eq "G1 it printed a verdict for every case it counted ($(grep '^cases ' "$CASES_OUT" | tail -1))" "cases $CASES_N" "$(grep '^cases ' "$CASES_OUT" | tail -1)"
if [ "$CASES_N" -ge 60 ]; then ok "G2 at least 60 cases ran ($CASES_N)"; else bad "G2 at least 60 cases ran" "only $CASES_N"; fi
while IFS= read -r verdict_line; do
  case "$verdict_line" in
    "same ok "*)   ok "G ${verdict_line#same ok }" ;;
    "none ok "*)   ok "G ${verdict_line#none ok }" ;;
    "diff ok "*)   mutant "G ${verdict_line#diff ok }" yes ;;
    "same FAIL "*) bad "G ${verdict_line#same FAIL }" ;;
    "none FAIL "*) bad "G ${verdict_line#none FAIL }" ;;
    "diff FAIL "*) mutant "G ${verdict_line#diff FAIL }" no ;;
  esac
done < <(grep -E '^(same|diff|none) (ok|FAIL) ' "$CASES_OUT")

# ── H. the engine at the graded commit ───────────────────────────────────────────────────────────────────────────────
echo "── H. verify-receipt salts the engine as committed at the receipt's own commit"
# A repository that TRACKS its engine (this one does): a sweep runs the copy in its own work tree, so for the receipt's commit the committed bytes are what the sweep ran. An archived receipt is
# graded after the engine moved on (the work tree holds a later copy), and must still verify; the same receipt moved to the commit that edits the engine must not.
ENG="$WORK/eng"; ENGCLI="$ENG/bin/heimdall-suite-closure"
mkdir -p "$ENG/bin/lib" "$ENG/test"
cp "$ROOT/bin/heimdall-suite-closure" "$ENGCLI"
cp "$ROOT/bin/lib/suite_closure.py" "$ROOT/bin/lib/hook-owned-path.sh" "$ENG/bin/lib/"
cp "$FIX/test/run-all.sh" "$ENG/test/run-all.sh"
printf '#!/usr/bin/env bash\necho "1 passed, 0 failed"\n' > "$ENG/test/e1.test.sh"; cp "$ENG/test/e1.test.sh" "$ENG/test/e2.test.sh"
git -C "$ENG" init -q; git -C "$ENG" config user.email t@example.com; git -C "$ENG" config user.name T
git -C "$ENG" config commit.gpgsign false; git -C "$ENG" config core.hooksPath /dev/null
git -C "$ENG" add -A; git -C "$ENG" commit -q --no-verify -m "a repository that tracks its own engine"
ENG0="$(git -C "$ENG" rev-parse HEAD)"; ER0="$WORK/eng-r0.json"
mkreceipt "$ER0" "$ENG0" true 0 0 "$ENG" "$ENGCLI" || bad "H0 could not build the receipt of the engine fixture"
vr "$ER0" "$ENG" "$ENGCLI"; eq "H1 a receipt verifies with the engine copy its own commit carries" "$VR_RC" 0
[ "$VR_RC" = 0 ] || printf '        %s\n' "$VR_ERR" >&2
for f in bin/lib/suite_closure.py bin/heimdall-suite-closure bin/lib/hook-owned-path.sh; do
  printf '# edited after the sweep\n' >> "$ENG/$f"
  git -C "$ENG" add -A; git -C "$ENG" commit -q --no-verify -m "edit $f"; ENG1="$(git -C "$ENG" rev-parse HEAD)"
  vr "$ER0" "$ENG" "$ENGCLI"
  if [ "$VR_RC" = 0 ]; then mutant "H: $f edited AFTER the graded commit: the archived receipt still verifies (its salt reads the engine as committed at the receipt's commit)" yes
  else mutant "H: $f edited AFTER the graded commit: the archived receipt still verifies" no "rc=$VR_RC $VR_ERR"; fi
  jq --arg h "$ENG1" '.head_sha = $h' "$ER0" > "$WORK/eng-r1.json"; vr "$WORK/eng-r1.json" "$ENG" "$ENGCLI"
  if [ "$VR_RC" = 1 ] && printf '%s' "$VR_ERR" | grep -qi 'salt'; then mutant "H: the receipt cannot be moved to the commit that edits $f (its salt was computed with another engine)" yes
  else mutant "H: the receipt cannot be moved to the commit that edits $f" no "rc=$VR_RC $VR_ERR"; fi
  git -C "$ENG" reset -q --hard "$ENG0"
done
# SCHEMA stays live: a receipt composed under other rules is refused although the engine's files are read as committed (the salt of the same commit under SCHEMA - 1)
salt_with_schema_delta() { # DELTA -- the salt of $ENG at ENG0 computed by the engine under test with SCHEMA lowered by DELTA
  python3 -I -c '
import importlib.util, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("engine_under_test", sys.argv[1])
sc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sc)
sc.SCHEMA -= int(sys.argv[4])
repo = sc.Repo(sys.argv[2])
print(sc.Graph(repo, repo.resolve(sys.argv[3]), edges=False).salt())' "$ENG/bin/lib/suite_closure.py" "$ENG" "$ENG0" "$1"
}
ER_SALT="$(jq -r '.cache.salt' "$ER0")"; SALT_SAME="$(salt_with_schema_delta 0)"; SALT_OLD="$(salt_with_schema_delta 1)"
eq "H2 the harness reproduces the receipt's own salt when SCHEMA is untouched" "$SALT_SAME" "$ER_SALT"
if printf '%s' "$SALT_OLD" | grep -qE '^[0-9a-f]{64}$' && [ "$SALT_OLD" != "$ER_SALT" ]; then
  jq --arg s "$SALT_OLD" '.cache.salt = $s' "$ER0" > "$WORK/eng-r2.json"; vr "$WORK/eng-r2.json" "$ENG" "$ENGCLI"
  if [ "$VR_RC" = 1 ] && printf '%s' "$VR_ERR" | grep -qi 'salt changed'; then mutant "H: a receipt salted under the previous SCHEMA is refused although the engine is read as committed" yes
  else mutant "H: a receipt salted under the previous SCHEMA is refused" no "rc=$VR_RC $VR_ERR"; fi
else bad "H3 SCHEMA - 1 gives another salt (a sha256)" "got [$SALT_OLD] receipt [$ER_SALT]"; fi

# ── falsifiability ───────────────────────────────────────────────────────────────────────────────────────────────────
echo "════════════════════════════════════════════════════════════════"
echo "falsifiability: ${KILLED}/${MUTANTS}"
echo "${PASS} passed, ${FAIL} failed"
if [ "$KILLED" -ne "$MUTANTS" ] || [ "$MUTANTS" -eq 0 ]; then echo "FAIL: falsifiability score is not 1.0" >&2; exit 1; fi
[ "$FAIL" -eq 0 ] || exit 1
exit 0
