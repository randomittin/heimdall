#!/usr/bin/env bash
# test/suite-cache-e2e.test.sh -- THE SUITE CACHE, END TO END: A GREEN RESULT IS REUSED ONLY WHILE NOTHING IT COULD DEPEND ON HAS CHANGED.
#
# WHAT IT TESTS. test/run-all.sh consulting bin/lib/suite-cache.sh through bin/heimdall-suite-closure: per suite, a green result whose closure hash and salt are
# unchanged (and that is under 7 days old, and fits the budget it would run under now) is served from the cache instead of launched; a seeded sample of those
# hits is re-run anyway (the audit) and a sample suite that fails with an unchanged closure is CLOSURE UNSOUND: the run is red and the whole cache is purged.
# `--cold` ignores the cache, `--no-cache` never touches it, `--failed` runs the previous receipt's non-green suites plus every suite without a valid cache
# entry, plus the audit sample any sweep draws, and composes the receipt from the rest. The receipt keeps kind=full and gains a `cache` block that bin/heimdall-suite-closure verify-receipt
# re-derives at the graded commit: bin/heimdall-state check-quality-gates and release/ship.sh refuse a receipt that does not verify, and ship.sh asks for a
# COLD receipt for an x.y.0 release.
#
# WHY IT EXISTS. A sweep is ~540 suites and 20-75 minutes, and every change staled the one whole-tree receipt, so an interrupted, cancelled or follow-up sweep
# threw away every suite it had finished (2.4.8: ~144 minutes of wall clock to confirm 116 s of fixes). A cache is only safe if "unchanged" really means
# unchanged, so it is graded by MUTATION: each way a cached green could go stale or be forged is made one at a time and the run MUST notice
# (`falsifiability: k/k`, red unless every mutant is killed).
#
# Proven here, against throwaway git repos holding the REAL run-all.sh, the REAL closure engine, cache library and gate, and 40 tiny fixture suites (each
# sources its own bin/dep-NN.sh; s40 reads data/payload.txt through a path assembled at run time, which no static scan can see). A sweep of 40 suites audits
# max(20, 10%) = 20 of its hits, so a warm run launches exactly: the misses plus that seeded sample -- the test recomputes the sample with the library itself:
#   A  a first run on an empty cache is cold by construction; --cold launches everything again even with valid entries
#   B  a warm run launches exactly the audit sample and serves the rest; its receipt verifies; the gate accepts it and refuses a forged copy; ship.sh refuses one too
#   C  a dependency broken -> only that suite (plus the sample) re-runs, goes RED, run exits 1, no entry is kept for it     D  reverted -> green again
#   E  a comment-only edit of run-all.sh keeps the cache; a real edit changes the salt and every suite re-runs
#   F  an entry 8 days old, an entry with a forged closure_sha, an entry whose recorded duration exceeds the budget: each MISSES, with its reason printed
#   G  a suite red in the parallel run and GREEN in its solo re-run (FLAKY-UNDER-LOAD) is recorded in the cache, its solo run being the verdict everywhere else: a COLD sweep on a loaded host
#      stays cold AND full-equivalent, verifies, and takes the gate and an x.y.0 release; --fail-fast resumes and records it too; a suite red in BOTH runs stays red, with no entry
#   Q  a flake is re-run by the NEXT sweep: its solo green is MARKED (flaky_under_load) so it counts for the receipt that wrote it and is never served again. The sweep after a flake
#      launches it although its closure, salt and entry age are unchanged ("re-running N suites flaky last time"), the gate names it again when the race recurs, and one clean
#      parallel run clears the mark, after which the cache serves it as any other suite
#   H  an audited suite that fails with an unchanged closure -> CLOSURE UNSOUND, red, cache purged, and the receipt names it
#   J  --failed: greens of a RED run are kept; the red suite plus the audit sample re-run, and the amend's receipt verifies and passes the gate in that one command; a
#      dependency broken under a green suite re-runs it RED (the amend cannot hide a regression); a forged amend is refused
#   L  forged cache blocks of a REAL receipt are refused by verify-receipt, each with its reason
#   N  --dry-run writes nothing; an uncommitted change turns the cache off (a legacy sweep); --no-cache; incompatible flags are refused
#   S  release/ship.sh: a forged receipt, and a warm one for an x.y.0 release, are refused; a warm patch release and a cold x.y.0 release are accepted
# HERMETIC: every case runs in a throwaway repo under $TMPDIR with its own HOME; nothing touches the real receipts or the real work tree.
# EXIT: 0 = every proof holds and falsifiability is 1.0; 1 = anything else.
# shellcheck disable=SC2016  # the fixture suites are written LITERALLY: their $VARs must reach the file unexpanded
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
RA_SRC="$ROOT/test/run-all.sh"
STATE_BIN="$ROOT/bin/heimdall-state"
SHIP="$ROOT/release/ship.sh"
LIB_HOOK="$ROOT/bin/lib/hook-owned-path.sh"
LIB_CHAIN="$ROOT/bin/lib/sweep-chain.sh"

PASS=0; FAIL=0; KILLED=0; MUTANTS=0
ok()  { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2" >&2; return 0; }
eq()    { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got [$2] want [$3]"; fi; }
has()   { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "missing [$3] in: $(printf '%s' "$2" | tail -c 900)" ;; esac; }
lacks() { case "$2" in *"$3"*) bad "$1" "unexpected [$3] in: $(printf '%s' "$2" | tail -c 900)" ;; *) ok "$1" ;; esac; }
# mutant NAME yes|no [DETAIL] -- a way the cache could go wrong that the run MUST notice; counts toward falsifiability
mutant() { MUTANTS=$((MUTANTS+1)); if [ "$2" = yes ]; then KILLED=$((KILLED+1)); ok "mutant killed: $1"; else bad "mutant SURVIVED: $1" "${3:-}"; fi; }

for tool in git jq python3 perl; do command -v "$tool" >/dev/null 2>&1 || { echo "FATAL: $tool required" >&2; exit 2; }; done
for f in "$RA_SRC" "$STATE_BIN" "$SHIP" "$LIB_HOOK" "$LIB_CHAIN" "$ROOT/bin/heimdall-suite-closure" "$ROOT/bin/lib/suite_closure.py" "$ROOT/bin/lib/suite-cache.sh" \
         "$ROOT/release/sync-release.sh"; do
  [ -f "$f" ] || { echo "FATAL: missing $f" >&2; exit 2; }
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hmd-sce.XXXXXX")"
[ -n "$WORK" ] || { echo "FATAL: mktemp failed" >&2; exit 2; }
mkdir -p "$WORK/tmp" "$WORK/home"
cleanup() { local p; for p in $(jobs -p); do kill "$p" 2>/dev/null; done; rm -rf "$WORK"; }
trap cleanup EXIT
unset HEIMDALL_HOME HMD_COLD HMD_SUITE_CACHE_MAX_DAYS HMD_SUITE_CACHE_AUDIT_PCT GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR 2>/dev/null || true
# `mark-clean` only sets lint_clean against a passing lint receipt; these fixtures prove sweep receipts, not lint evidence, so they waive it visibly (as
# test/run-all-incremental.test.sh does)
LINT_WAIVER="fixture: suite-cache-e2e proves sweep receipts, not lint evidence"
ZEROS="0000000000000000000000000000000000000000000000000000000000000000"

# ── fixture ───────────────────────────────────────────────────────────────────────────────────────────────────────────
ALLN=""; i=1; while [ "$i" -le 40 ]; do ALLN="$ALLN s$(printf '%02d' "$i")"; i=$((i+1)); done
mksuite() { # dir NN -- suite sNN: logs its start to $MARKLOG, sources its own bin/dep-NN.sh and goes red when dep_ok fails
  printf '%s\n' '#!/usr/bin/env bash' "# fixture suite s$2 -- exercises: bin/dep-$2.sh" \
    'n="$(basename "$0" .test.sh)"' '[ -n "${MARKLOG:-}" ] && echo "$n" >> "$MARKLOG"' 'HERE="$(cd "$(dirname "$0")" && pwd)"' \
    ". \"\$HERE/../bin/dep-$2.sh\"" \
    'if dep_ok; then echo "$n: 1 passed, 0 failed"; else echo "  FAIL dependency broken in $n"; echo "$n: 0 passed, 1 failed"; exit 1; fi' > "$1/test/s$2.test.sh"
  printf '%s\n' '#!/usr/bin/env bash' 'dep_ok() { return 0; }' > "$1/bin/dep-$2.sh"
}
mkunsound() { # dir -- s40: its input is a path built at run time, which the static closure cannot see
  printf '%s\n' '#!/usr/bin/env bash' '# fixture suite s40 -- reads its data through a path assembled at run time' \
    'n="$(basename "$0" .test.sh)"' '[ -n "${MARKLOG:-}" ] && echo "$n" >> "$MARKLOG"' 'HERE="$(cd "$(dirname "$0")" && pwd)"' \
    'p1=data; p2=payload.txt' 'v="$(cat "$HERE/../$p1/$p2")"' \
    'if [ "$v" = good ]; then echo "$n: 1 passed, 0 failed"; else echo "  FAIL payload is [$v]"; echo "$n: 0 passed, 1 failed"; exit 1; fi' > "$1/test/s40.test.sh"
}
STUB="$WORK/stubbin"; mkdir -p "$STUB"
printf '#!/usr/bin/env bash\nexit 0\n' > "$STUB/gh"; printf '#!/usr/bin/env bash\nexit 0\n' > "$STUB/gitleaks"; chmod +x "$STUB/gh" "$STUB/gitleaks"
NOOP="$WORK/noop"; printf '#!/usr/bin/env bash\nexit 0\n' > "$NOOP"; chmod +x "$NOOP"
mkfix() { # dir -- a git repo (also a plugin repo with a bare origin) holding the REAL run-all.sh, closure engine, cache library and gate, and the 40 suites
  local d="$1" n
  mkdir -p "$d/test" "$d/bin/lib" "$d/release" "$d/.claude-plugin" "$d/data"
  git -C "$d" init -q; git -C "$d" config user.email rj@runheimdall.dev; git -C "$d" config user.name RJ
  printf '.heimdall/\n' > "$d/.gitignore"
  cp "$RA_SRC" "$d/test/run-all.sh"
  cp "$ROOT/bin/heimdall-suite-closure" "$d/bin/heimdall-suite-closure"; cp "$ROOT/bin/lib/suite_closure.py" "$ROOT/bin/lib/suite-cache.sh" "$d/bin/lib/"
  cp "$LIB_HOOK" "$d/bin/lib/hook-owned-path.sh"; cp "$LIB_CHAIN" "$d/bin/lib/sweep-chain.sh"; cp "$STATE_BIN" "$d/bin/heimdall-state"
  cp "$ROOT"/bin/lib/hmd_repo_trust.* "$ROOT"/bin/lib/hmd_{repo_git,worktree_trust}.py "$d/bin/lib/"      # what heimdall-state asks git with
  cp "$SHIP" "$d/release/ship.sh"; cp "$ROOT/release/sync-release.sh" "$d/release/sync-release.sh"
  printf '{\n  "name": "heimdall",\n  "version": "9.9.9"\n}\n' > "$d/.claude-plugin/plugin.json"
  printf '#!/usr/bin/env bash\necho "- line"\n' > "$d/bin/generate-changelog"; chmod +x "$d/bin/generate-changelog" "$d/release/ship.sh"
  printf 'good\n' > "$d/data/payload.txt"
  for n in $(seq 1 39); do mksuite "$d" "$(printf '%02d' "$n")"; done
  mkunsound "$d"
  git -C "$d" add -A; git -C "$d" -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -qm fixture; git -C "$d" branch -M main
  git init -q --bare "$d.git"; git -C "$d" remote add origin "$d.git"; git -C "$d" push -q -u origin main
}
newfix() { # name -> FIX (built and committed, gate state initialised, nothing swept yet)
  FIX="$WORK/$1"; mkfix "$FIX"
  ( cd "$FIX" && HEIMDALL_STATE_FILE="$FIX.state.json" "$FIX/bin/heimdall-state" init >/dev/null 2>&1 \
    && HMD_LINT_WAIVER="$LINT_WAIVER" HEIMDALL_STATE_FILE="$FIX.state.json" "$FIX/bin/heimdall-state" mark-clean >/dev/null 2>&1 )
}
cm() { git -C "$1" add -A && git -C "$1" -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -qm "${2:-change}"; }
runit() { # dir [run-all args] -> OUT, RC. $dir.marks gets one line per suite START; EXTRA = extra VAR=val words for the sweep's environment
  local d="$1"; shift; : > "$d.marks"
  OUT="$( cd "$d" && env HOME="$WORK/home" TMPDIR="$WORK/tmp" MARKLOG="$d.marks" HEIMDALL_STATE_FILE="$d.state.json" ${EXTRA:-} \
          bash test/run-all.sh --min 1 --jobs 4 "$@" 2>&1 )"; RC=$?
}
ran() { sort -u "$1.marks" | tr '\n' ' ' | sed 's/ $//'; }
nran() { sort -u "$1.marks" | grep -c . || true; }
rj() { jq -r "$2" "$1" 2>/dev/null; }
LAST() { printf '%s/.heimdall/receipts/last-sweep.json' "$1"; }
FULLG() { printf '%s/.heimdall/receipts/last-full-green.json' "$1"; }
ENT() { printf '%s/.heimdall/receipts/suite-cache' "$1"; }
nent() { ls "$(ENT "$1")"/*.json 2>/dev/null | wc -l | tr -d ' '; }
sha() { { sha256sum "$1" 2>/dev/null || shasum -a 256 "$1"; } | awk '{print $1}'; }
gate() { GOUT="$( cd "$1" && HOME="$WORK/home" HEIMDALL_STATE_FILE="$1.state.json" "$1/bin/heimdall-state" check-quality-gates 2>&1 )"; GRC=$?; }
vr() { # fixture receipt -> VR_RC, VR_ERR: the fixture's own copy of the engine, grading the receipt at ITS commit
  "$1/bin/heimdall-suite-closure" verify-receipt --repo "$1" --receipt "$2" >/dev/null 2>"$WORK/vr.err"; VR_RC=$?; VR_ERR="$(cat "$WORK/vr.err")"
}
ship() { # dir [args] -> SOUT, SHRC
  local d="$1"; shift
  SOUT="$( cd "$d" && HOME="$WORK/home" GUARD_GITLEAKS_RC=0 SHIP_LANDMINE_LINT="$NOOP" SHIP_RENDERER="$NOOP" SHIP_SYNC_RELEASE="$NOOP" \
           PATH="$STUB:$PATH" bash "$d/release/ship.sh" "$@" 2>&1 )"; SHRC=$?
}
bumps() { git -C "$1" log --oneline | grep -c 'chore(release)' || true; }
expected_ran() { # dir MISS... -> what a default sweep at the fixture's HEAD must launch: the misses, plus the audit sample drawn from every other suite
  local d="$1" s hits="" head salt; shift
  for s in $ALLN; do case " $* " in *" $s "*) ;; *) hits="$hits $s.test.sh" ;; esac; done
  head="$(git -C "$d" rev-parse HEAD)"; salt="$("$d/bin/heimdall-suite-closure" salt --repo "$d")"
  printf '%s\n' $hits > "$WORK/hits.lst"
  { printf '%s\n' "$@"; ( . "$d/bin/lib/suite-cache.sh"; suite_cache_audit_pick "$(suite_cache_audit_seed "$head" "$salt")" "$WORK/hits.lst" 2>/dev/null | sed 's/\.test\.sh$//' ); } \
    | grep . | sort -u | tr '\n' ' ' | sed 's/ $//'
}
entry_edit() { # dir suite JQ-FILTER -- edit one cache entry in place (the result still passes the entry schema)
  local f; f="$(ENT "$1")/$2.test.sh.json"; jq -c "$3" "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}
days_ago() { date -u -v-"$1"d '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "$1 days ago" '+%Y-%m-%dT%H:%M:%SZ'; }
now_ms() { perl -MTime::HiRes=time -e 'printf "%d", time * 1000'; }
setdep() { printf '#!/usr/bin/env bash\ndep_ok() { return %s; }\n' "$3" > "$1/bin/dep-$2.sh"; }   # dir NN 0|1
setflaky() { printf '#!/usr/bin/env bash\ndep_ok() { if [ ! -e "$FLAKY_MARK" ]; then : > "$FLAKY_MARK"; return 1; fi; return 0; }\n' > "$1/bin/dep-$2.sh"; }   # dir NN -- red while the file $FLAKY_MARK is absent (the parallel run makes it), green once it exists (the solo re-run)

echo "════════════════════════════════════════════════════════════════"
echo "suite cache, end to end: reuse, audit, cold, failed, receipts, gate, ship"
echo "════════════════════════════════════════════════════════════════"

# ══ A. cold by construction, and --cold ═══════════════════════════════════════════════════════════════════════════════
echo "-- A. an empty cache is a cold run; --cold re-runs everything even with valid entries ----------------"
newfix f; F="$FIX"
runit "$F"
eq "A1 first run on an empty cache is green" "$RC" "0"
eq "A2 all 40 suites ran" "$(nran "$F")" "40"
eq "A3 40 entries were written" "$(nent "$F")" "40"
eq "A4 receipt: kind full, 40 fresh, 0 cached, 0 audited" "$(rj "$(LAST "$F")" '[.kind, .cache.suites_fresh, .cache.suites_cached, .cache.audited]|join(",")')" "full,40,0,0"
eq "A5 nothing came from the cache, so the receipt says cold" "$(rj "$(LAST "$F")" '.cache.cold')" "true"
eq "A6 full_equivalent, and the totals count every suite" "$(rj "$(LAST "$F")" '[.full_equivalent, .suites_total, .suites_passed]|join(",")')" "true,40,40"
has "A7 the run prints the cache summary" "$OUT" "cache: 40 fresh, 0 cached (audited 0)"
vr "$F" "$(LAST "$F")"; eq "A8 verify-receipt accepts the cold receipt" "$VR_RC" "0"; [ "$VR_RC" = 0 ] || printf '        %s\n' "$VR_ERR" >&2
eq "A9 the green full sweep is the chain anchor" "$(rj "$(FULLG "$F")" '.head_sha')" "$(git -C "$F" rev-parse HEAD)"
runit "$F" --cold
eq "A10 --cold launches all 40 although every entry is valid" "$(nran "$F")" "40"
eq "A11 --cold: cold receipt, nothing cached" "$(rj "$(LAST "$F")" '[.cache.cold, .cache.suites_cached, .cache.audited]|join(",")')" "true,0,0"
has "A12 the banner says so" "$OUT" "cache: cold"
if [ "$(uname -s)" = Darwin ] && command -v caffeinate >/dev/null 2>&1; then has "A13 on macOS the sweep holds the Mac awake (caffeinate -i -w <runner pid>)" "$OUT" "keep-awake: caffeinate -i -w"; fi

# ══ B. a warm run ═════════════════════════════════════════════════════════════════════════════════════════════════════
echo "-- B. a warm run launches exactly the audit sample and serves the rest ----------------------------"
runit "$F"
eq "B1 green" "$RC" "0"
eq "B2 exactly the audit sample ran (recomputed here with the library)" "$(ran "$F")" "$(expected_ran "$F")"
eq "B3 receipt: 20 fresh (all audited), 20 cached, not cold" "$(rj "$(LAST "$F")" '[.cache.suites_fresh, .cache.suites_cached, .cache.audited, .cache.cold]|join(",")')" "20,20,20,false"
eq "B4 the receipt still counts the whole sweep" "$(rj "$(LAST "$F")" '[.kind, .full_equivalent, .suites_total, .suites_passed, .exit_code]|join(",")')" "full,true,40,40,0"
eq "B5 the receipt lists a green entry per suite" "$(rj "$(LAST "$F")" '.cache.entries|length')" "40"
has "B6 the run prints the cache summary" "$OUT" "cache: 20 fresh, 20 cached (audited 20)"
has "B7 CACHED rows are in the table" "$OUT" "CACHED"
vr "$F" "$(LAST "$F")"; eq "B8 verify-receipt accepts the cache-composed receipt" "$VR_RC" "0"; [ "$VR_RC" = 0 ] || printf '        %s\n' "$VR_ERR" >&2
cp "$(LAST "$F")" "$WORK/golden.json"
gate "$F"; eq "B9 the push gate accepts it" "$GRC" "0"; has "B10 and says so" "$GOUT" "All quality gates pass"
jq '.cache.entries[3].closure_sha = "'"$ZEROS"'"' "$WORK/golden.json" > "$(LAST "$F")"; gate "$F"
if [ "$GRC" = 2 ] && printf '%s' "$GOUT" | grep -qi 'closure'; then mutant "the push gate refuses a receipt whose entry closure_sha was forged" yes; else mutant "the push gate refuses a forged closure_sha" no "rc=$GRC $GOUT"; fi
cp "$WORK/golden.json" "$(LAST "$F")"; gate "$F"; eq "B11 the gate accepts the restored receipt again" "$GRC" "0"
# a verifier that dies without a word verified nothing: its exit status decides, not its text
mv "$F/bin/heimdall-suite-closure" "$WORK/engine.real"
printf '#!/bin/sh\nexit 137\n' > "$F/bin/heimdall-suite-closure"; chmod +x "$F/bin/heimdall-suite-closure"; gate "$F"
eq "B12 a verifier killed without a word is refused" "$GRC" "2"; has "B13 and the gate names its exit status" "$GOUT" "the verifier exited 137 without giving a reason"
rm -f "$F/bin/heimdall-suite-closure"; gate "$F"
eq "B14 a missing verifier is refused" "$GRC" "2"; has "B15 and named" "$GOUT" "heimdall-suite-closure is missing next to heimdall-state"
mv "$WORK/engine.real" "$F/bin/heimdall-suite-closure"; gate "$F"; eq "B16 the real verifier back, the gate accepts again" "$GRC" "0"
jq --arg z "$ZEROS" '.cache.entries[3].closure_sha = $z' "$WORK/golden.json" > "$(FULLG "$F")"; ship "$F" --no-npm
if [ "$SHRC" != 0 ] && printf '%s' "$SOUT" | grep -qi 'verify' && [ "$(bumps "$F")" = 0 ]; then mutant "release/ship.sh refuses a receipt whose entry closure_sha was forged, before bumping anything" yes
else mutant "release/ship.sh refuses a forged closure_sha" no "rc=$SHRC bumps=$(bumps "$F") $(printf '%s' "$SOUT" | tail -c 600)"; fi
cp "$WORK/golden.json" "$(FULLG "$F")"

# ══ C. a dependency broken ════════════════════════════════════════════════════════════════════════════════════════════
echo "-- C. a broken dependency: that suite re-runs, goes RED, nothing is cached for it ---------------------"
setdep "$F" 02 1; cm "$F" "break dep 02"
runit "$F"
eq "C1 the run launched exactly s02 plus the audit sample" "$(ran "$F")" "$(expected_ran "$F" s02)"
eq "C2 the run is red" "$RC" "1"
has "C3 the red suite is named" "$OUT" "dependency broken in s02"
eq "C4 the receipt names s02 as the only non-green suite" "$(rj "$(LAST "$F")" '.non_green_suites|join(",")')" "s02.test.sh"
eq "C5 no entry is kept for the red suite" "$([ -e "$(ENT "$F")/s02.test.sh.json" ] && echo kept || echo none)" "none"
eq "C6 the other 39 greens are still there" "$(nent "$F")" "39"
eq "C7 the receipt is red and not full-equivalent" "$(rj "$(LAST "$F")" '[.exit_code, .full_equivalent]|join(",")')" "1,false"
if [ "$RC" = 1 ] && [ "$([ -e "$(ENT "$F")/s02.test.sh.json" ] && echo kept || echo none)" = none ] && ran "$F" | grep -qw s02; then mutant "a broken dependency re-runs the suite and it goes RED" yes
else mutant "a broken dependency re-runs the suite and it goes RED" no "rc=$RC ran=$(ran "$F")"; fi
gate "$F"; eq "C8 the push gate refuses the red receipt" "$GRC" "2"

# ══ D. reverted ═══════════════════════════════════════════════════════════════════════════════════════════════════════
echo "-- D. the dependency is fixed: s02 runs again, and goes green ------------------------------------"
setdep "$F" 02 0; cm "$F" "fix dep 02"
runit "$F"
eq "D1 s02 (no entry) plus the audit sample ran; the greens of the red run were reused" "$(ran "$F")" "$(expected_ran "$F" s02)"
eq "D2 green, and s02 has an entry again" "$RC:$([ -e "$(ENT "$F")/s02.test.sh.json" ] && echo entry || echo none)" "0:entry"
vr "$F" "$(LAST "$F")"; eq "D3 the receipt verifies" "$VR_RC" "0"

# ══ E. the salt ═══════════════════════════════════════════════════════════════════════════════════════════════════════
echo "-- E. a comment-only edit of run-all.sh keeps the cache; a real edit invalidates all of it ----------"
printf '# a note about nothing: comments of the runner are not the runner\n' >> "$F/test/run-all.sh"; cm "$F" "comment-only edit of run-all.sh"
runit "$F"
eq "E1 the cache survived: only the audit sample ran" "$(ran "$F")" "$(expected_ran "$F")"
eq "E2 and the receipt says 20 served from the cache" "$(rj "$(LAST "$F")" '.cache.suites_cached')" "20"
perl -pi -e 's/^TIMEOUT=180$/TIMEOUT=181/' "$F/test/run-all.sh"; grep -q '^TIMEOUT=181$' "$F/test/run-all.sh" || bad "E3 fixture edit did not land"; cm "$F" "real edit of run-all.sh"
runit "$F"
eq "E4 the salt changed: all 40 suites ran" "$(nran "$F")" "40"
eq "E5 nothing was served from the cache" "$(rj "$(LAST "$F")" '[.cache.suites_cached, .cache.audited]|join(",")')" "0,0"
has "E6 the reason is the salt" "$OUT" "salt changed"
if [ "$(nran "$F")" = 40 ]; then mutant "a runner edit changes the salt and every cached result is re-run" yes; else mutant "a runner edit changes the salt" no "ran $(nran "$F")"; fi

# ══ F. stale, forged and over-budget entries ══════════════════════════════════════════════════════════════════════════
echo "-- F. an 8-day-old entry, a forged closure_sha and an over-budget duration each MISS --------------"
entry_edit "$F" s05 ".finished_at = \"$(days_ago 8)\""
entry_edit "$F" s07 ".closure_sha = \"$ZEROS\""
entry_edit "$F" s09 ".duration_s = 9999"
runit "$F"
eq "F1 s05, s07, s09 plus the audit sample of the others ran" "$(ran "$F")" "$(expected_ran "$F" s05 s07 s09)"
eq "F2 green" "$RC" "0"
has "F3 s05: the entry is 8 days old" "$OUT" "s05.test.sh: entry is 8 day(s) old"
has "F4 s07: the closure_sha does not match" "$OUT" "s07.test.sh: closure changed"
has "F5 s09: the recorded duration is over the budget" "$OUT" "s09.test.sh: recorded 9999s is over the budget of 181s"
for pair in "s05:an entry 8 days old" "s07:an entry with a forged closure_sha" "s09:an entry recorded over the budget it would run under now"; do
  if ran "$F" | grep -qw "${pair%%:*}"; then mutant "${pair#*:} is not served from the cache" yes; else mutant "${pair#*:} is not served from the cache" no "ran=$(ran "$F")"; fi
done

# ══ H. an unsound closure ═════════════════════════════════════════════════════════════════════════════════════════════
echo "-- H. a suite whose dependency the closure cannot see: the audit finds it, the cache is purged -----"
eq "H0 premise: the closure of s40 does not hold the file it reads" "$("$F/bin/heimdall-suite-closure" deps --suite test/s40.test.sh --repo "$F" | tr '\n' ' ' | sed 's/ $//')" "test/s40.test.sh"
printf 'bad\n' > "$F/data/payload.txt"; cm "$F" "break the payload s40 reads through a computed path"
EXTRA="HMD_SUITE_CACHE_AUDIT_PCT=100" runit "$F"
eq "H1 the audit was raised to 100%: all 40 suites ran" "$(nran "$F")" "40"
eq "H2 the run is red" "$RC" "1"
has "H3 CLOSURE UNSOUND names the suite" "$OUT" "CLOSURE UNSOUND"
has "H4 s40 is the one" "$OUT" "s40.test.sh"
eq "H5 the cache was purged" "$(nent "$F")" "0"
eq "H6 the receipt names it" "$(rj "$(LAST "$F")" '.cache.unsound|join(",")')" "s40.test.sh"
eq "H7 and is red, not full-equivalent" "$(rj "$(LAST "$F")" '[.exit_code, .full_equivalent]|join(",")')" "1,false"
if [ "$RC" = 1 ] && [ "$(nent "$F")" = 0 ] && printf '%s' "$OUT" | grep -q 'CLOSURE UNSOUND'; then mutant "an audited suite failing with an unchanged closure is CLOSURE UNSOUND: red, cache purged" yes
else mutant "an audited suite failing with an unchanged closure is CLOSURE UNSOUND" no "rc=$RC entries=$(nent "$F")"; fi
printf 'good\n' > "$F/data/payload.txt"; cm "$F" "restore the payload"
runit "$F"
eq "H8 after a purge the next run is cold: all 40 ran, green" "$(nran "$F"):$RC" "40:0"
eq "H9 and its receipt says cold" "$(rj "$(LAST "$F")" '.cache.cold')" "true"

# ══ L. forged cache blocks of a REAL receipt ═════════════════════════════════════════════════════════════════════════
echo "-- L. verify-receipt refuses each forged field of a receipt run-all.sh wrote ----------------------"
vr "$F" "$WORK/golden.json"; eq "L0 the golden receipt of section B still verifies at ITS commit" "$VR_RC" "0"
lmut() { # LABEL JQ-FILTER REASON
  jq "$2" "$WORK/golden.json" > "$WORK/forged.json"; vr "$F" "$WORK/forged.json"
  if [ "$VR_RC" = 1 ] && printf '%s' "$VR_ERR" | grep -qiF -- "$3"; then mutant "verify-receipt: $1" yes; else mutant "verify-receipt: $1" no "rc=$VR_RC want [$3] got [$VR_ERR]"; fi
}
lmut "an entry's closure_sha forged" ".cache.entries[5].closure_sha = \"$ZEROS\"" "closure"
lmut "the salt forged" ".cache.salt = \"$ZEROS\"" "salt"
lmut "audited lowered under max(20, 10%) of the hits" ".cache.audited = 3" "audited"
lmut "a suite's entry removed" ".cache.entries |= .[1:]" "no green entry"
lmut "cold claimed although suites were served from the cache" ".cache.cold = true" "cold"
lmut "the receipt says it is not full-equivalent" ".full_equivalent = false" "full_equivalent"
lmut "exit_code forged" ".exit_code = 1" "exit_code"
lmut "the cache block removed from a cache-composed receipt" "del(.cache)" "cache"

# ══ N. dry run, dirty tree, --no-cache, flags ═════════════════════════════════════════════════════════════════════════
echo "-- N. --dry-run writes nothing; a dirty tree and --no-cache run as before; bad flag mixes are refused --"
runit "$F"; SUM0="$(sha "$(LAST "$F")")"; ENT0="$(sha "$(ENT "$F")/s01.test.sh.json")"
runit "$F" --dry-run
eq "N1 --dry-run exits 0 and launches nothing" "$RC:$(nran "$F")" "0:0"
has "N2 and prints the cache plan" "$OUT" "cache:"
eq "N3 and writes no receipt" "$(sha "$(LAST "$F")")" "$SUM0"
printf '# local edit\n' >> "$F/bin/dep-01.sh"
runit "$F"
eq "N4 an uncommitted change: the cache is off and all 40 ran" "$(nran "$F")" "40"
has "N5 and the run says why" "$OUT" "cache: off"
has "N6 naming the uncommitted change" "$OUT" "uncommitted"
eq "N7 the receipt is a legacy one: no cache block" "$(rj "$(LAST "$F")" 'has("cache")')" "false"
eq "N8 and no entry was touched" "$(sha "$(ENT "$F")/s01.test.sh.json")" "$ENT0"
git -C "$F" checkout -q -- bin/dep-01.sh
runit "$F" --no-cache
eq "N9 --no-cache: all 40 ran, no cache block, entries untouched" "$(nran "$F"):$(rj "$(LAST "$F")" 'has("cache")'):$(sha "$(ENT "$F")/s01.test.sh.json")" "40:false:$ENT0"
runit "$F" --failed --cold;          eq "N10 --failed with --cold is refused (exit 2)" "$RC" "2"
runit "$F" --failed --filter s01;    eq "N11 --failed with --filter is refused (exit 2)" "$RC" "2"
runit "$F" --cold --no-cache;        eq "N12 --cold with --no-cache is refused (exit 2)" "$RC" "2"
runit "$F" --failed --since-green;   eq "N13 --failed with --since-green is refused (exit 2)" "$RC" "2"

# ══ J. --failed ═══════════════════════════════════════════════════════════════════════════════════════════════════════
echo "-- J. --failed: the red suite and the audit sample re-run, the amend's receipt verifies and the gate takes it --"
newfix k; K="$FIX"
setdep "$K" 03 1; cm "$K" "s03 is red"
runit "$K" --cold
eq "J1 the cold run is red (s03)" "$RC" "1"
eq "J2 the 39 greens of a RED run were stored" "$(nent "$K")" "39"
eq "J3 only s03 is non-green" "$(rj "$(LAST "$K")" '.non_green_suites|join(",")')" "s03.test.sh"
setdep "$K" 03 0; cm "$K" "fix s03"
PREV="$(sha "$(LAST "$K")")"
T0="$(now_ms)"; runit "$K" --failed; T1="$(now_ms)"
eq "J4 --failed launched s03 (red last time) plus the audit sample of the other 39 suites, nothing else" "$(ran "$K")" "$(expected_ran "$K" s03)"
printf '  info: the --failed run (s03 + the %s-suite audit sample, %s suites launched in all) took %s ms wall; the run itself says: %s\n' \
  "$(rj "$(LAST "$K")" '.cache.audited')" "$(nran "$K")" "$((T1 - T0))" "$(printf '%s' "$OUT" | grep -m1 '^wall clock:')"
eq "J5 and is green" "$RC" "0"
eq "J6 the receipt names what the amend re-ran" "$(rj "$(LAST "$K")" '.amended|join(",")')" "s03.test.sh"
eq "J7 and the receipt it amended (its sha256)" "$(rj "$(LAST "$K")" '.amended_from')" "$PREV"
eq "J8 composed: full_equivalent, 19 cached, 20 audited (max(20, 10%) of the 39 hits), not cold" "$(rj "$(LAST "$K")" '[.full_equivalent, .cache.suites_cached, .cache.audited, .cache.cold]|join(",")')" "true,19,20,false"
has "J9 the run says failed-first" "$OUT" "failed-first"
cp "$(LAST "$K")" "$WORK/amend.json"
vr "$K" "$(LAST "$K")"; eq "J10 --failed ALONE yields a receipt verify-receipt accepts: every closure, the salt, every entry and the audit sample check out" "$VR_RC" "0"
[ "$VR_RC" = 0 ] || printf '        %s\n' "$VR_ERR" >&2
gate "$K"; eq "J11 and the push gate takes it, with no second run" "$GRC" "0"
setdep "$K" 04 1; cm "$K" "break the dependency of a GREEN suite (s04)"
runit "$K" --failed
eq "J16 --failed re-ran s04, whose closure moved, plus the audit sample of the other 39 suites" "$(ran "$K")" "$(expected_ran "$K" s04)"
eq "J17 and it went RED: the amend hides nothing" "$RC:$(rj "$(LAST "$K")" '[.exit_code, .full_equivalent, (.non_green_suites|join(","))]|join(",")')" "1:1,false,s04.test.sh"
if [ "$RC" = 1 ] && ran "$K" | grep -qw s04; then mutant "--failed re-runs a green suite whose dependency broke and the run is red" yes; else mutant "--failed re-runs a green suite whose dependency broke" no "rc=$RC ran=$(ran "$K")"; fi
HEAD2="$(git -C "$K" rev-parse HEAD)"
jq --arg h "$HEAD2" '.head_sha = $h | .amended = []' "$WORK/amend.json" > "$WORK/forged-amend.json"; vr "$K" "$WORK/forged-amend.json"
if [ "$VR_RC" = 1 ] && printf '%s' "$VR_ERR" | grep -qi 'closure'; then mutant "a forged amend (amended:[] on a commit where a closure moved) is refused" yes; else mutant "a forged amend is refused" no "rc=$VR_RC $VR_ERR"; fi

# ══ G. red under load, green alone ═══════════════════════════════════════════════════════════════════════════════════════
echo "-- G. a suite red in the parallel run and green in its solo re-run is recorded in the cache: a cold sweep stays cold AND full-equivalent --"
newfix g; G="$FIX"; MARK="$WORK/flaky.mark"
setflaky "$G" 05; cm "$G" "s05 goes red under load and green alone"
rm -f "$MARK"; EXTRA="FLAKY_MARK=$MARK" runit "$G" --cold
eq "G1 the run is green: the solo re-run of s05 is the verdict" "$RC" "0"
has "G2 and it prints s05 under FLAKY-UNDER-LOAD" "$OUT" "FLAKY-UNDER-LOAD"
eq "G3 s05 started twice (the parallel run, then alone) and every other suite once" "$(grep -c '^s05$' "$G.marks"):$(grep -vc '^s05$' "$G.marks")" "2:39"
eq "G4 the receipt keeps the flake: both exit codes and the line the parallel run printed" "$(rj "$(LAST "$G")" '.flaky_under_load | map("\(.suite) \(.parallel_exit)/\(.solo_exit) \(.parallel_fail_lines | join("|"))") | join(",")')" "s05.test.sh 1/0 FAIL dependency broken in s05"
eq "G5 the solo green of s05 is in the suite cache: an entry for each of the 40 suites" "$(nent "$G")" "40"
eq "G6 the receipt is full-equivalent AND cold: 0 cached, 0 audited, 40 entries, 40 suites passed" "$(rj "$(LAST "$G")" '[.exit_code, .full_equivalent, .cache.cold, .cache.suites_cached, .cache.audited, (.cache.entries | length), .suites_passed] | join(",")')" "0,true,true,0,0,40,40"
G_RECORDED=no; [ "$(nent "$G")" = 40 ] && [ "$(rj "$(LAST "$G")" '.full_equivalent and .cache.cold')" = true ] && G_RECORDED=yes
vr "$G" "$(LAST "$G")"; eq "G7 verify-receipt re-derives it from the closures at the graded commit and accepts it" "$VR_RC" "0"; [ "$VR_RC" = 0 ] || printf '        %s\n' "$VR_ERR" >&2
cp "$(LAST "$G")" "$WORK/golden-flaky.json"
eq "G8 it is the chain anchor: the full-green receipt names HEAD" "$(rj "$(FULLG "$G")" '.head_sha')" "$(git -C "$G" rev-parse HEAD)"
gate "$G"; eq "G9 the push gate takes it" "$GRC" "0"; has "G10 and still names the flaky suite" "$GOUT" "s05.test.sh"
mutant "a suite red under load and green on its solo re-run is recorded in the suite cache: the cold sweep stays full-equivalent and cold" "$G_RECORDED" "entries=$(nent "$G")"
gmut() { # LABEL JQ-FILTER REASON -- verify-receipt on a forged copy of the cold receipt above
  jq "$2" "$WORK/golden-flaky.json" > "$WORK/forged.json"; vr "$G" "$WORK/forged.json"
  if [ "$VR_RC" = 1 ] && printf '%s' "$VR_ERR" | grep -qiF -- "$3"; then mutant "verify-receipt: $1" yes; else mutant "verify-receipt: $1" no "rc=$VR_RC want [$3] got [$VR_ERR]"; fi
}
gmut "the entry of the flaky suite removed (nothing binds its solo green to a closure)" '.cache.entries |= map(select(.suite != "s05.test.sh"))' "no green entry"
gmut "a suite counted green although it was red when run alone" '.flaky_under_load[0].solo_exit = 1' "solo re-run"
rm -f "$MARK"; EXTRA="FLAKY_MARK=$MARK" runit "$G" --cold --fail-fast
eq "G11 --fail-fast: the solo re-run clears the red, so the sweep resumes, is green and kind=full" "$RC:$(rj "$(LAST "$G")" '[.kind, (.flaky_under_load | map(.suite) | join(",")), has("aborted")] | join(",")')" "0:full,s05.test.sh,false"
eq "G12 and that receipt is cold and full-equivalent too, with the entry of s05" "$(rj "$(LAST "$G")" '[.full_equivalent, .cache.cold, (.cache.entries | map(select(.suite == "s05.test.sh")) | length)] | join(",")')" "true,true,1"
setdep "$G" 07 1; cm "$G" "s07 is red for good"
ANCHOR0="$(sha "$(FULLG "$G")")"
rm -f "$MARK"; EXTRA="FLAKY_MARK=$MARK" runit "$G" --cold
eq "G13 a suite red in BOTH runs is red: the run exits 1" "$RC" "1"
eq "G14 s07 is the only non-green suite and s05 the only flake" "$(rj "$(LAST "$G")" '[(.non_green_suites | join(",")), (.flaky_under_load | map(.suite) | join(","))] | join(" ")')" "s07.test.sh s05.test.sh"
G_S07="$([ -e "$(ENT "$G")/s07.test.sh.json" ] && echo entry || echo none)"; G_S05="$([ -e "$(ENT "$G")/s05.test.sh.json" ] && echo entry || echo none)"
eq "G15 s05 keeps its solo green, s07 has no entry: 39 entries" "$G_S05:$G_S07:$(nent "$G")" "entry:none:39"
eq "G16 the receipt is red and not full-equivalent, and the anchor did not move" "$(rj "$(LAST "$G")" '[.exit_code, .full_equivalent] | join(",")'):$([ "$(sha "$(FULLG "$G")")" = "$ANCHOR0" ] && echo kept || echo moved)" "1,false:kept"
if [ "$RC" = 1 ] && [ "$G_S07" = none ]; then mutant "a suite red in both the parallel run and the solo re-run stays red: no cache entry, the run exits 1" yes; else mutant "a suite red in both runs stays red" no "rc=$RC s07=$G_S07"; fi

# ══ Q. a flake is re-run by the NEXT sweep ═══════════════════════════════════════════════════════════════════════════════
echo "-- Q. the solo green of a flake counts for the receipt that wrote it and is never served again: the next sweep re-runs the suite --"
newfix q; Q="$FIX"; QM="$WORK/q-flaky.mark"
setflaky "$Q" 05; cm "$Q" "s05 goes red under load and green alone"
rm -f "$QM"; EXTRA="FLAKY_MARK=$QM" runit "$Q" --cold
eq "Q1 the cold sweep trips s05: green, cold, full-equivalent, and the receipt names the flake" "$RC:$(rj "$(LAST "$Q")" '[.full_equivalent, .cache.cold, (.flaky_under_load | map(.suite) | join(","))] | join(",")')" "0:true,true,s05.test.sh"
Q_MARKED="$(jq -s -r '[.[] | select(.flaky_under_load == true) | .suite] | join(",")' "$(ENT "$Q")"/*.json)"
eq "Q2 its solo green is recorded AND marked flaky_under_load in the cache, no other entry is marked, and every suite has an entry" "$Q_MARKED:$(nent "$Q")" "s05.test.sh:40"
vr "$Q" "$(LAST "$Q")"; eq "Q3 verify-receipt accepts that receipt: the mark changes nothing the receipt counts" "$VR_RC" "0"; [ "$VR_RC" = 0 ] || printf '        %s\n' "$VR_ERR" >&2
Q_COLD_OK=no; [ "$Q_MARKED" = s05.test.sh ] && [ "$VR_RC" = 0 ] && [ "$(rj "$(LAST "$Q")" '.full_equivalent and .cache.cold')" = true ] && Q_COLD_OK=yes
rm -f "$QM"; EXTRA="FLAKY_MARK=$QM" runit "$Q"
eq "Q4 the next sweep launches s05 although its closure, the salt and the age of its entry are unchanged, plus the audit sample of the 39 other suites" "$(ran "$Q")" "$(expected_ran "$Q" s05)"
has "Q5 and says so: re-running 1 suite flaky last time" "$OUT" "re-running 1 suite flaky last time"
has "Q6 with the reason beside the suite" "$OUT" "s05.test.sh: flaky under load"
eq "Q7 the race recurred: green, full-equivalent, not cold, 21 fresh (s05 and the 20 audited), 19 cached, and s05 is named in flaky_under_load again" "$RC:$(rj "$(LAST "$Q")" '[.full_equivalent, .cache.cold, .cache.suites_fresh, .cache.suites_cached, .cache.audited, (.flaky_under_load | map(.suite) | join(","))] | join(",")')" "0:true,false,21,19,20,s05.test.sh"
has "Q8 the summary says how the re-run went" "$OUT" "flaky last time: s05.test.sh (flaky again)"
vr "$Q" "$(LAST "$Q")"; eq "Q9 verify-receipt accepts the warm receipt that re-ran the flake" "$VR_RC" "0"; [ "$VR_RC" = 0 ] || printf '        %s\n' "$VR_ERR" >&2
gate "$Q"; eq "Q10 the push gate takes it" "$GRC" "0"; has "Q11 and names the flake again: a real race is not hidden by the cache" "$GOUT" "s05.test.sh"
Q_RERAN=no; ran "$Q" | grep -qw s05 && [ "$(rj "$(LAST "$Q")" '.flaky_under_load | map(.suite) | join(",")')" = s05.test.sh ] && printf '%s' "$GOUT" | grep -q 's05.test.sh' && Q_RERAN=yes
EXTRA="FLAKY_MARK=$QM" runit "$Q"
eq "Q12 the mark holds until a parallel run passes: s05 is launched once more" "$(ran "$Q")" "$(expected_ran "$Q" s05)"
eq "Q13 it passed in the parallel run this time: green, no flake in the receipt, and its entry is clean again" "$RC:$(rj "$(LAST "$Q")" '.flaky_under_load | length'):$(rj "$(ENT "$Q")/s05.test.sh.json" '.flaky_under_load // false')" "0:0:false"
has "Q14 the summary says how the re-run went" "$OUT" "flaky last time: s05.test.sh (clean this time)"
EXTRA="FLAKY_MARK=$QM" runit "$Q"
eq "Q15 one clean parallel run clears it: the next sweep serves s05 from the cache again, so only the audit sample runs" "$(ran "$Q")" "$(expected_ran "$Q")"
lacks "Q16 and no suite is listed as flaky last time" "$OUT" "flaky last time"
Q_CLEARED=no; [ "$(ran "$Q")" = "$(expected_ran "$Q")" ] && ! printf '%s' "$OUT" | grep -q 'flaky last time' && [ "$(rj "$(ENT "$Q")/s05.test.sh.json" '.flaky_under_load // false')" = false ] && Q_CLEARED=yes
mutant "a flake's solo green is recorded for the receipt that counts it and marked flaky_under_load: the cold sweep stays full-equivalent and cold" "$Q_COLD_OK" "marked=[$Q_MARKED] entries=$(nent "$Q")"
mutant "the sweep after a flake re-runs it although its closure, salt and entry age are unchanged, and the push gate names it again when the race recurs" "$Q_RERAN" "ran=$(ran "$Q")"
mutant "one clean parallel run clears the mark: the sweep after that serves the suite from the cache again" "$Q_CLEARED" "ran=$(ran "$Q") want=$(expected_ran "$Q")"

# ══ S. release/ship.sh ════════════════════════════════════════════════════════════════════════════════════════════════
echo "-- S. release/ship.sh: forged and warm-for-x.y.0 receipts are refused; warm patch and cold x.y.0 pass --"
newfix s; S="$FIX"
runit "$S"; runit "$S"
eq "S0 the anchor is a warm receipt (not cold)" "$(rj "$(FULLG "$S")" '.cache.cold')" "false"
ship "$S" --minor --no-npm
if [ "$SHRC" != 0 ] && printf '%s' "$SOUT" | grep -q 'COLD' && [ "$(bumps "$S")" = 0 ]; then mutant "ship.sh refuses a warm receipt for an x.y.0 release (COLD required), bumping nothing" yes
else mutant "ship.sh refuses a warm receipt for an x.y.0 release" no "rc=$SHRC bumps=$(bumps "$S") $(printf '%s' "$SOUT" | tail -c 500)"; fi
ship "$S" --no-npm
has "S1 a warm receipt is fine for a patch release" "$SOUT" "green FULL sweep receipt"
lacks "S2 and is not refused" "$SOUT" "does not verify"
has "S3 ship carries on to the version bump" "$SOUT" "Version bump"
newfix t; T="$FIX"
runit "$T"
eq "S4 the anchor is cold by construction" "$(rj "$(FULLG "$T")" '.cache.cold')" "true"
ship "$T" --minor --no-npm
has "S5 a cold receipt covers an x.y.0 release" "$SOUT" "green FULL sweep receipt"
lacks "S6 and is not refused" "$SOUT" "COLD"
has "S7 ship carries on to the version bump" "$SOUT" "Version bump"
newfix u; U="$FIX"; setflaky "$U" 05; cm "$U" "s05 goes red under load and green alone"
rm -f "$MARK"; EXTRA="FLAKY_MARK=$MARK" runit "$U" --cold
eq "S8 a loaded host: the cold sweep trips s05 (red under load, green alone) and the anchor is still green, cold and full-equivalent" "$RC:$(rj "$(FULLG "$U")" '[.cache.cold, .full_equivalent, (.flaky_under_load | length)] | join(",")')" "0:true,true,1"
ship "$U" --minor --no-npm
has "S9 that cold receipt, flake and all, covers an x.y.0 release" "$SOUT" "green FULL sweep receipt"
lacks "S10 and is not refused for being warm or unverifiable" "$SOUT" "COLD"
has "S11 ship carries on to the version bump" "$SOUT" "Version bump"
if printf '%s' "$SOUT" | grep -q 'Version bump' && ! printf '%s' "$SOUT" | grep -q 'COLD'; then mutant "an x.y.0 release is reachable on a loaded host: a cold sweep whose only blemish is a solo-green flake is accepted by ship.sh" yes
else mutant "an x.y.0 release is reachable on a loaded host" no "rc=$SHRC $(printf '%s' "$SOUT" | tail -c 500)"; fi

# ══ P. the sweep's python3 is recorded, and a mismatch is named to the gate and ship.sh ════════════════════════════════
echo "-- P. a receipt written under another python3 ------------------------------------------------------"
newfix p; F="$FIX"
runit "$F"
eq "P1 green" "$RC" "0"
eq "P2 the receipt records the python3 that wrote it" "$(rj "$(LAST "$F")" '.cache.python_version')" "$(python3 -I -c 'import platform; print(platform.python_version())')"
P_SALT="$(python3 -I -c '
import importlib.util, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("e", sys.argv[1])
sc = importlib.util.module_from_spec(spec); spec.loader.exec_module(sc)
sc.platform.python_version = lambda: "9.9.9"
repo = sc.Repo(sys.argv[2])
print(sc.Graph(repo, repo.resolve("HEAD"), edges=False).salt(committed_engine=True))' "$F/bin/lib/suite_closure.py" "$F")"
for R in "$(LAST "$F")" "$(FULLG "$F")"; do
  jq --arg s "$P_SALT" '.cache.salt = $s | .cache.python_version = "9.9.9"' "$R" > "$R.tmp" && mv "$R.tmp" "$R"
done
gate "$F"
eq "P3 the push gate still refuses" "$([ "$GRC" -ne 0 ] && echo refused)" "refused"
has "P4 and names the python3 that wrote the receipt" "$GOUT" "written under python3 9.9.9"
lacks "P5 (no 'Run: bash test/run-all.sh' on the python3 refusal)" "$(printf '%s' "$GOUT" | grep 'python3 9.9.9')" "Run: bash test/run-all.sh"
ship "$F"
eq "P6 ship.sh still refuses" "$([ "$SHRC" -ne 0 ] && echo refused)" "refused"
has "P7 and names the python3 mismatch" "$SOUT" "written under python3 9.9.9"
lacks "P8 without advising a sweep" "$SOUT" "Run: bash test/run-all.sh"

# ── falsifiability ───────────────────────────────────────────────────────────────────────────────────────────────────
echo "════════════════════════════════════════════════════════════════"
echo "falsifiability: ${KILLED}/${MUTANTS}"
echo "${PASS} passed, ${FAIL} failed"
if [ "$KILLED" -ne "$MUTANTS" ] || [ "$MUTANTS" -eq 0 ]; then echo "FAIL: falsifiability score is not 1.0" >&2; exit 1; fi
[ "$FAIL" -eq 0 ] || exit 1
exit 0
