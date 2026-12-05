#!/usr/bin/env bash
# run-all-guards.test.sh -- proves the two things test/run-all.sh does about the machine (handoff 2026-10-11):
#
#   1. THE QUIET GATE (--wait-quiet, test/lib/run-all-guards.sh hmd_test_wait_quiet) can always open: the threshold is
#      relative to the cpu count, the wait is bounded, and when the bound passes the sweep runs anyway with half the
#      jobs. The old gate (15-min load < an absolute 15, three checks) never opened on a 10-core box with three
#      long-lived sessions: load sat at ~55 for five hours.
#   2. NOTHING LEAKS PAST A SUITE: timeout_run kills whatever a suite left in its own process group the moment the suite
#      ends (the dashboards suite left 14 hmd ui servers that way), records it, and the end-of-sweep guard names the
#      suites and asserts no hmd server on a temp repo survives.
#
# The functions are taken from the REAL run-all.sh (sed-extracted, never copied) and driven directly: a `sysctl` shim on PATH
# supplies the load average and cpu count.
#
# Usage:  bash test/run-all-guards.test.sh        bash 3.2 compatible.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
RUNALL="$REPO/test/run-all.sh"
LIB="$REPO/test/lib/run-all-guards.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/run-all-guards.XXXXXX")"; T="$(cd "$T" && pwd -P)"
MARK="runallguards$$"
cleanup() { pkill -f "$MARK" 2>/dev/null || true; pkill -f "$T/fake/" 2>/dev/null || true; sleep 0.2; pkill -9 -f "$T/fake/" 2>/dev/null || true; rm -f "/tmp/$MARK-hardcoded.dat"; chmod -R u+rwX "$T" 2>/dev/null; rm -rf "$T"; if [ -n "${ERT:-}" ]; then chmod -R u+rwX "$ERT" 2>/dev/null; rm -rf "$ERT"; fi; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# ERT is the TMPDIR the fixture sweeps (sections 7-9) run run-all.sh under, and it has to be SHORT. run-all.sh refuses to start (exit 6) when its per-suite temp dir,
# $TMPDIR/hr.XXXX/s<N>, leaves a unix socket path no room. Inside a sweep THIS suite's own TMPDIR is such a dir already (~70 bytes on macOS: /private/var/folders/../T/hr.XXXX/s451),
# so $T is ~90 and a fixture TMPDIR under it ($T/ert, plus the fixture's own /hr.XXXX/s3) came to 106 bytes: every fixture sweep was refused and 10 assertions failed -- in a
# sweep only, never on a plain run. The fixture TMPDIR is therefore a private dir directly under /tmp, made from a template and removed by the trap above, whatever TMPDIR is.
# No socket goes into the shared /tmp: the fixture's per-suite dirs, where its suites would put one, are under ERT. The refusal itself is untouched (section 9 drives it with a deep TMPDIR).
ERT="$(mktemp -d /tmp/rag.XXXXXX 2>/dev/null || mktemp -d "${TMPDIR:-/tmp}/rag.XXXXXX")" || exit 1
ERT="$(cd "$ERT" && pwd -P)"

echo "run-all-guards (--wait-quiet gate, process-group sweep per suite, end-of-sweep orphan guard)"
[ -f "$LIB" ] || { bad "test/lib/run-all-guards.sh is missing"; printf '\nrun-all-guards: %s passed, %s failed\n' "$PASS" "$FAIL"; exit 1; }

eval "$(sed -n '/^_load_avg() {/,/^}/p' "$RUNALL")"
eval "$(sed -n '/^timeout_run() {/,/^}/p' "$RUNALL")"
# shellcheck source=lib/run-all-guards.sh disable=SC1091
. "$LIB"

mkdir -p "$T/shim"
cat > "$T/shim/sysctl" <<'SHIM_EOF'
#!/bin/sh
case "$*" in
  "-n vm.loadavg") printf '{ %s }\n' "$(cat "$SHIM_LOAD_FILE")" ;;
  "-n hw.ncpu") echo 10 ;;
  *) exit 1 ;;
esac
SHIM_EOF
chmod +x "$T/shim/sysctl"
export SHIM_LOAD_FILE="$T/load"
gate() { # LOAD15 [env...] -> "<gate output>|outcome=.. jobs=.. reduced=.. secs=.."
  local l15="$1"; shift
  echo "1.00 2.00 $l15" > "$T/load"
  # shellcheck disable=SC2163  # kv is a NAME=VALUE string by design; export "$kv" must export it as-is
  ( export PATH="$T/shim:$PATH"; NCPU=10 JOBS=6; export HMD_QUIET_POLL_S=0 HMD_QUIET_MAX_WAIT_S=2; for kv in "$@"; do export "$kv"; done
    s0=$(date +%s); hmd_test_wait_quiet >"$T/gate.out"; s1=$(date +%s)
    printf '%s|outcome=%s jobs=%s reduced=%s secs=%s' "$(cat "$T/gate.out")" "$QUIET_GATE_OUTCOME" "$JOBS" "${HMD_TEST_REDUCED_PARALLELISM:-}" "$((s1 - s0))" )
}

echo "-- 1. the quiet gate: relative, bounded, and it always opens --"
R="$(gate 5.00)"
case "$R" in *"machine quiet"*"outcome=quiet jobs=6 reduced= "*) ok "15-min load 5 on 10 cores (< 1.5 x 10): quiet on 3 consecutive checks, jobs untouched" ;; *) bad "low load: $R" ;; esac
R="$(gate 14.00)"
case "$R" in *"outcome=quiet jobs=6"*) ok "load 14 < 15.0 (1.5 x 10 cores): quiet" ;; *) bad "load 14: $R" ;; esac
R="$(gate 55.00 HMD_QUIET_MAX_WAIT_S=2 HMD_QUIET_POLL_S=0.2)"
case "$R" in *"gave up"*"outcome=timeout jobs=3 reduced=1 "*) ok "load stuck at 55 (the measured box): gives up after the bound, halves jobs 6 -> 3, exports HMD_TEST_REDUCED_PARALLELISM=1" ;; *) bad "stuck load: $R" ;; esac
SECS="${R##*secs=}"
if [ "$SECS" -ge 2 ] && [ "$SECS" -lt 15 ]; then ok "the bound is honoured: waited ${SECS}s for a 2s limit (not forever)"; else bad "waited ${SECS}s for a 2s limit"; fi
R="$(gate 55.00 HMD_QUIET_LOAD15_MAX=60)"
case "$R" in *"outcome=quiet jobs=6"*) ok "HMD_QUIET_LOAD15_MAX pins an absolute threshold (55 < 60: quiet)" ;; *) bad "absolute override: $R" ;; esac
R="$(gate 55.00 HMD_QUIET_FACTOR=6)"
case "$R" in *"outcome=quiet jobs=6"*) ok "HMD_QUIET_FACTOR scales the relative threshold (6 x 10 = 60 > 55: quiet)" ;; *) bad "factor override: $R" ;; esac
echo "1.00 2.00 55.00" > "$T/load"
( sleep 1; echo "1.00 2.00 3.00" > "$T/load" ) &
R="$( export PATH="$T/shim:$PATH"; NCPU=10 JOBS=6 HMD_QUIET_POLL_S=0.2 HMD_QUIET_MAX_WAIT_S=20; hmd_test_wait_quiet >"$T/gate.out"; printf '%s|outcome=%s jobs=%s' "$(cat "$T/gate.out")" "$QUIET_GATE_OUTCOME" "$JOBS" )"
wait
case "$R" in *"outcome=quiet jobs=6"*) ok "load that drops while waiting opens the gate (no reduction)" ;; *) bad "load drop: $R" ;; esac
# shellcheck disable=SC2034  # read by hmd_test_wait_quiet (test/lib/run-all-guards.sh:95), which this subshell calls
R="$( export PATH="$T/shim:$PATH"; NCPU=""; JOBS=6; hmd_test_wait_quiet >"$T/gate.out"; printf '%s|outcome=%s' "$(cat "$T/gate.out")" "$QUIET_GATE_OUTCOME" )"
case "$R" in *"not waiting"*"outcome=unreadable") ok "an unknown cpu count never blocks the sweep" ;; *) bad "unknown cpu: $R" ;; esac

echo "-- 2. timeout_run kills what a suite left in its process group --"
export RUN_ALL_LEAK_FILE="$T/leak"; : > "$T/leak"
timeout_run 60 bash -c '( exec -a '"$MARK"'-sleeper sleep 300 ) & sleep 0.3; exit 3'; RC=$?
i=0; while pgrep -f "$MARK-sleeper" >/dev/null 2>&1 && [ "$i" -lt 30 ]; do sleep 0.1; i=$((i + 1)); done
if [ "$RC" -eq 3 ]; then ok "the suite's own exit status survives the sweep (3)"; else bad "exit status was $RC, want 3"; fi
if ! pgrep -f "$MARK-sleeper" >/dev/null 2>&1; then ok "a process the suite left running in its group is dead when the suite ends"; else bad "the leaked sleeper survived"; fi
if grep -q "$MARK-sleeper" "$T/leak"; then ok "the leak is recorded in RUN_ALL_LEAK_FILE (so the sweep can name the suite)"; else bad "leak file: $(cat "$T/leak")"; fi
: > "$T/leak"
timeout_run 60 bash -c 'exit 0'; RC=$?
if [ "$RC" -eq 0 ] && [ ! -s "$T/leak" ]; then ok "a suite that leaves nothing behind: exit 0, nothing recorded"; else bad "clean suite rc=$RC leak=$(cat "$T/leak")"; fi
timeout_run 1 bash -c 'sleep 30'; RC=$?
if [ "$RC" -eq 124 ]; then ok "a timeout is still exit 124"; else bad "timeout exit $RC, want 124"; fi
unset RUN_ALL_LEAK_FILE

echo "-- 3. the end-of-sweep guard --"
FAKE="$T/fake"; TMPR="$T/tmp"; mkdir -p "$FAKE/sentinels" "$TMPR/repo/.git" "$T/work"
cat > "$FAKE/sentinels/hmd-ui.py" <<'PYEOF'
import socket, sys, time
port = int(sys.argv[sys.argv.index("--port") + 1])
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", port)); s.listen(5)
time.sleep(600)
PYEOF
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
( python3 "$FAKE/sentinels/hmd-ui.py" --repo "$TMPR/repo" --port "$PORT" --no-open >/dev/null 2>&1 & )
i=0; while ! { : <>"/dev/tcp/127.0.0.1/$PORT"; } 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
UI_PID="$(lsof -nP -iTCP:"$PORT" -sTCP:LISTEN -Fp 2>/dev/null | sed -n 's/^p\([0-9][0-9]*\)$/\1/p' | head -1)"
RUN=("$T/a.test.sh" "$T/b.test.sh"); TO_RUN=2; WORK="$T/work"; printf '123 456 sleep 300\n' > "$WORK/1.leaked"
OUT="$(HMD_UI_PROCS_SCRIPT_ROOT="$FAKE" HMD_UI_PROCS_TMP_ROOTS="$TMPR" hmd_test_orphan_guard "$REPO" "$WORK")"
if printf '%s' "$OUT" | grep -q "b.test.sh" && ! printf '%s' "$OUT" | grep -q "a.test.sh"; then ok "the guard names the suite whose process group held a leak, and only that one"; else bad "guard output: $OUT"; fi
if printf '%s' "$OUT" | grep -q "reaped ui pid=$UI_PID" && ! kill -0 "$UI_PID" 2>/dev/null; then ok "an hmd ui still running on a temp repo at the end of the sweep is reaped and reported"; else bad "ui survived the guard: $OUT"; fi
HMD_UI_PROCS_SCRIPT_ROOT="$FAKE" HMD_UI_PROCS_TMP_ROOTS="$TMPR" hmd_test_orphan_guard "$REPO" "$WORK" >/dev/null
if [ "$ORPHAN_SURVIVORS" = 0 ]; then ok "ORPHAN_SURVIVORS is 0 once everything is gone"; else bad "ORPHAN_SURVIVORS=$ORPHAN_SURVIVORS"; fi
rm -f "$WORK/1.leaked"
OUT="$(HMD_UI_PROCS_SCRIPT_ROOT="$FAKE" HMD_UI_PROCS_TMP_ROOTS="$TMPR" hmd_test_orphan_guard "$REPO" "$WORK")"
if [ -z "$OUT" ]; then ok "a clean sweep prints nothing at all (output byte-identical to before the guard)"; else bad "clean sweep printed: $OUT"; fi

echo "-- 4. wiring in run-all.sh --"
# Both launch lines of run_one, whole: each hands the suite RUN_ALL_LEAK_FILE (timeout_run appends what the suite left in its process group to it, so the sweep can name the suite) beside the
# stand-in home the sweep also gives every suite (HMD_TEST_CANONICAL_HOME, 1007f975); the first line is the one that also sets the suite's own TMPDIR.
for needle in '--wait-quiet)' 'hmd_test_wait_quiet' 'hmd_test_orphan_guard' 'RUN_ALL_LEAK_FILE="$WORK/$idx.leaked" HMD_TEST_CANONICAL_HOME="$seam" TMPDIR="$stmp" timeout_run "$budget" bash "$suite"' 'RUN_ALL_LEAK_FILE="$WORK/$idx.leaked" HMD_TEST_CANONICAL_HOME="$seam" timeout_run "$budget" bash "$suite"' 'ORPHAN_SURVIVORS'; do
  if grep -qF -- "$needle" "$RUNALL"; then ok "run-all.sh carries: $needle"; else bad "run-all.sh is missing: $needle"; fi
done
if bash -n "$RUNALL" 2>/dev/null; then ok "run-all.sh still parses"; else bad "run-all.sh no longer parses"; fi

echo "-- 5. every suite gets its own TMPDIR: measured once the suite is gone, then removed (hmd_test_tmp_begin / hmd_test_suite_tmp_settle) --"
# 2026-10-13: free space dropped 1.6 GB while agents ran suites; a suite's mktemp leftovers now land in a private dir the runner empties.
unset HMD_TEST_STRICT_TMP HMD_TEST_TMP_LEAK_MAX_MB HMD_TEST_TMP_WATCH
mkdir -p "$T/rt" "$T/work"; TMP_ROOT=""
TMPDIR="$T/rt" hmd_test_tmp_begin "$T/work"
if [ -n "${TMP_ROOT:-}" ] && [ -d "${TMP_ROOT:-/nonexistent}" ] && [ "$(dirname "${TMP_ROOT:-/}")" = "$T/rt" ]; then ok "one run-level temp root is made under the runner's TMPDIR"; else bad "temp root: '${TMP_ROOT:-}'"; fi
mkdir -p "${TMP_ROOT:-$T/rt/none}/s0" "${TMP_ROOT:-$T/rt/none}/s1" "${TMP_ROOT:-$T/rt/none}/s2"
: > "$T/leak-clean"; : > "$T/leak-leaky"; : > "$T/leak-bg"
TMPDIR="$TMP_ROOT/s0" timeout_run 60 bash -c 'd="$(mktemp -d)" || exit 1; echo x > "$d/f"; rm -rf "$d"; exit 0'
hmd_test_suite_tmp_settle "$TMP_ROOT/s0" "$T/leak-clean"
if [ ! -e "$TMP_ROOT/s0" ] && [ ! -s "$T/leak-clean" ]; then ok "a suite that removes what it makes: nothing recorded, its TMPDIR is gone"; else bad "clean suite: left=$(cat "$T/leak-clean")"; fi
TMPDIR="$TMP_ROOT/s1" timeout_run 60 bash -c 'd="$(mktemp -d)" || exit 1; dd if=/dev/zero of="$d/blob" bs=1048576 count=3 2>/dev/null; mkdir -p "$d/ro/sub"; : > "$d/ro/sub/f"; chmod 555 "$d/ro/sub" "$d/ro"; exit 0'
hmd_test_suite_tmp_settle "$TMP_ROOT/s1" "$T/leak-leaky"
IFS=$'\t' read -r LB LE LS < "$T/leak-leaky"
if [ "${LB:-0}" -ge 3145728 ] && [ "${LE:-0}" = 1 ] && [ -n "${LS:-}" ]; then ok "a leaky suite's mktemp landed in ITS dir: ${LB} bytes in ${LE} top-level entry (${LS})"; else bad "leaky record: '$(cat "$T/leak-leaky")'"; fi
if [ ! -e "$TMP_ROOT/s1" ]; then ok "the leftover is removed -- a read-only (chmod 555) subtree included"; else bad "leaky dir survived: $(ls -A "$TMP_ROOT/s1")"; fi
cat > "$T/bg-suite.sh" <<'BGEOF'
( exec -a "$BG_MARK-writer" bash -c 'while :; do echo x >> "$TMPDIR/bg.log"; sleep 0.05; done' ) &
sleep 0.3
exit 0
BGEOF
BG_MARK="$MARK" TMPDIR="$TMP_ROOT/s2" timeout_run 60 bash "$T/bg-suite.sh"
if pgrep -f "$MARK-writer" >/dev/null 2>&1; then bad "the suite's background writer outlived timeout_run -- the settle would race it"; else ok "the process group is reaped FIRST (timeout_run returns only after it), so nothing still writes when the dir is measured"; fi
hmd_test_suite_tmp_settle "$TMP_ROOT/s2" "$T/leak-bg"; sleep 0.3
if [ ! -e "$TMP_ROOT/s2" ] && [ -s "$T/leak-bg" ]; then ok "what the reaped writer left (bg.log) is recorded, the dir is removed, and nothing re-populates it"; else bad "bg dir: exists=$([ -e "$TMP_ROOT/s2" ] && echo yes || echo no) record='$(cat "$T/leak-bg")'"; fi
mkdir -p "$T/not-mine/x"; : > "$T/leak-x"
hmd_test_suite_tmp_settle "$T/not-mine" "$T/leak-x"
if [ -d "$T/not-mine/x" ] && [ ! -s "$T/leak-x" ]; then ok "settle only ever touches a directory inside this run's temp root (a stray path is left alone)"; else bad "settle removed or recorded a path outside the root"; fi

echo "-- 6. end-of-sweep tmp guard: limit, strict mode, outside-TMPDIR attribution, other tools' temp dirs are not a suite's --"
GW="$T/gwork"; mkdir -p "$GW" "$T/watch"
# shellcheck disable=SC2034  # RUN is an input read by test/lib/run-all-guards.sh (orphan guard)
RUN=("$T/a.test.sh" "$T/b.test.sh" "$T/c.test.sh")
# shellcheck disable=SC2034  # TO_RUN is an input read by test/lib/run-all-guards.sh (orphan and tmp guards)
TO_RUN=3
printf '5242880\t1\tfat-dir\n' > "$GW/0.tmpleak"; printf '1024\t2\tx,y\n' > "$GW/1.tmpleak"
hmd_test_tmp_guard "$GW" >/dev/null
if [ "${TMP_FINDINGS:-x}" = 0 ] && [ "${TMP_LEAK_SUITES:-x}" = 2 ] && [ "${TMP_LEAK_BYTES:-x}" = 5243904 ] && grep -q 'TMP LEFTOVERS (2)' "$GW/tmp-section.txt" && ! grep -q 'TMP LEAK' "$GW/tmp-section.txt"; then ok "default limit (50 MB): a 5 MB and a 1 KB leftover are warnings, neither fails the run"; else bad "default policy: findings=${TMP_FINDINGS:-} suites=${TMP_LEAK_SUITES:-} bytes=${TMP_LEAK_BYTES:-} section=$(cat "$GW/tmp-section.txt")"; fi
HMD_TEST_TMP_LEAK_MAX_MB=1 hmd_test_tmp_guard "$GW" >/dev/null
if [ "${TMP_FINDINGS:-x}" = 1 ] && grep -q 'TMP LEAK (1)' "$GW/tmp-section.txt" && grep -q 'a.test.sh' "$GW/tmp-section.txt" && grep -q 'TMP LEFTOVERS (1)' "$GW/tmp-section.txt"; then ok "over HMD_TEST_TMP_LEAK_MAX_MB (5 MB > 1 MB): that suite is the one finding and is named; the 1 KB one stays a warning"; else bad "limit policy: findings=${TMP_FINDINGS:-} section=$(cat "$GW/tmp-section.txt")"; fi
HMD_TEST_STRICT_TMP=1 hmd_test_tmp_guard "$GW" >/dev/null
if [ "${TMP_FINDINGS:-x}" = 2 ] && grep -q 'TMP LEAK (2)' "$GW/tmp-section.txt"; then ok "HMD_TEST_STRICT_TMP=1: any leftover at all fails, even 1 KB"; else bad "strict policy: findings=${TMP_FINDINGS:-} section=$(cat "$GW/tmp-section.txt")"; fi
rm -f "$GW"/*.tmpleak
hmd_test_tmp_guard "$GW" >/dev/null
if [ "${TMP_FINDINGS:-x}" = 0 ] && [ "${TMP_LEAK_SUITES:-x}" = 0 ] && grep -q '^tmp dirs: *clean' "$GW/tmp-summary.txt" && [ ! -s "$GW/tmp-section.txt" ]; then ok "no leftovers: the summary says clean, there is no section, nothing fails"; else bad "clean policy: findings=${TMP_FINDINGS:-} summary=$(cat "$GW/tmp-summary.txt")"; fi
HMD_TEST_TMP_WATCH="$T/watch" TMPDIR="$T/rt" hmd_test_tmp_begin "$GW"
mkdir "$T/watch/hit-dir"; echo x > "$T/watch/hit-file"; mkdir "$T/watch/old-foreign"; touch -t 200001010000 "$T/watch/old-foreign"
NOW="$(date +%s)"; echo "$((NOW - 5))" > "$GW/0.t0"; echo "$((NOW + 5))" > "$GW/0.t1"; echo "$((NOW - 500))" > "$GW/1.t0"; echo "$((NOW - 400))" > "$GW/1.t1"
HMD_TEST_TMP_WATCH="$T/watch" hmd_test_tmp_guard "$GW" >/dev/null
HITS="$(awk -F'\t' '$1 ~ /hit-/ && $4 == "a.test.sh"' "$GW/tmp-outside.tsv" | wc -l | tr -d ' ')"
if [ "$HITS" = 2 ] && ! grep -q 'old-foreign' "$GW/tmp-outside.tsv" && ! grep -q 'b.test.sh' "$GW/tmp-outside.tsv" && [ "${TMP_OUTSIDE_COUNT:-x}" = 2 ]; then ok "new entries outside TMPDIR are attributed to the suite running when they were written (mtime window); one no suite was running for is not"; else bad "outside attribution: hits=$HITS count=${TMP_OUTSIDE_COUNT:-} tsv=$(cat "$GW/tmp-outside.tsv")"; fi
if [ "${TMP_FINDINGS:-x}" = 0 ] && grep -q 'TMP OUTSIDE TMPDIR (2)' "$GW/tmp-section.txt" && grep -q '^tmp outside: *2 new' "$GW/tmp-summary.txt"; then ok "outside-TMPDIR entries are a loud warning by default (cannot be proved the suite's), not a failure"; else bad "outside default: findings=${TMP_FINDINGS:-} section=$(cat "$GW/tmp-section.txt")"; fi
HMD_TEST_STRICT_TMP=1 HMD_TEST_TMP_WATCH="$T/watch" hmd_test_tmp_guard "$GW" >/dev/null
if [ "${TMP_FINDINGS:-x}" = 2 ]; then ok "HMD_TEST_STRICT_TMP=1 turns the attributed outside entries into findings"; else bad "outside strict: findings=${TMP_FINDINGS:-}"; fi
# 2026-10-14: a pip-unpack-sized leak written OUTSIDE any TMPDIR (a child started with `env -i` drops TMPDIR) only warned. Over the limit it now fails, and the scan is never capped silently.
mkdir "$T/watch/pip-unpack-big"; dd if=/dev/zero of="$T/watch/pip-unpack-big/x.whl" bs=1048576 count=2 2>/dev/null
NOW="$(date +%s)"; echo "$((NOW - 5))" > "$GW/0.t0"; echo "$((NOW + 600))" > "$GW/0.t1"
HMD_TEST_TMP_LEAK_MAX_MB=1 HMD_TEST_TMP_WATCH="$T/watch" hmd_test_tmp_guard "$GW" >/dev/null
if [ "${TMP_FINDINGS:-x}" = 1 ] && grep -q 'TMP LEAK OUTSIDE TMPDIR (1)' "$GW/tmp-section.txt" && grep -q 'pip-unpack-big' "$GW/tmp-section.txt" && awk -F'\t' '$1 ~ /pip-unpack-big/ && $2 >= 2097152' "$GW/tmp-outside.tsv" | grep -q .; then ok "an outside entry over HMD_TEST_TMP_LEAK_MAX_MB (a 2 MB pip-unpack-big against a 1 MB limit) is the one finding, named, with its size in tmp_outside; the small outside entries stay warnings"; else bad "outside big: findings=${TMP_FINDINGS:-} section=$(cat "$GW/tmp-section.txt") tsv=$(cat "$GW/tmp-outside.tsv")"; fi
HMD_TEST_TMP_WATCH="$T/watch" hmd_test_tmp_guard "$GW" >/dev/null
if [ "${TMP_FINDINGS:-x}" = 0 ] && ! grep -q 'TMP LEAK OUTSIDE' "$GW/tmp-section.txt"; then ok "under the default 50 MB limit the same 2 MB outside entry is only a warning"; else bad "outside big, default limit: findings=${TMP_FINDINGS:-} section=$(cat "$GW/tmp-section.txt")"; fi
HMD_TEST_TMP_OUTSIDE_MAX=1 HMD_TEST_TMP_WATCH="$T/watch" hmd_test_tmp_guard "$GW" >/dev/null
if grep -q 'NOT FULLY CHECKED' "$GW/tmp-section.txt" && grep -q 'NOT examined' "$GW/tmp-summary.txt"; then ok "more new entries than HMD_TEST_TMP_OUTSIDE_MAX: the rest are counted and named in the section and the summary, never dropped silently"; else bad "outside cap: section=$(cat "$GW/tmp-section.txt") summary=$(cat "$GW/tmp-summary.txt")"; fi
# 2026-11-12: `XcodeDistPipeline.~~~8aQbMc`, 143.6 MB, made by an Xcode distribution build of ANOTHER project running on the same machine, was attributed by mtime window to the suites running when it was
# written and failed the sweep as TMP LEAK OUTSIDE TMPDIR. A name only another tool makes is never a suite's (hmd_test_tmp_foreign_name): listed as TMP FOREIGN, never a finding, strict or not; the names hmd's
# own suites produce stay findings at the same size. Fresh work and watch dirs, so the entries (and findings) above do not count here; every suite's window is open for the whole block.
GF="$T/gwork-fgn"; mkdir -p "$GF" "$T/watch-fgn"
HMD_TEST_TMP_WATCH="$T/watch-fgn" hmd_test_tmp_snapshot "$GF/tmp-outside-before.txt"
NOW="$(date +%s)"; echo "$((NOW - 5))" > "$GF/0.t0"; echo "$((NOW + 600))" > "$GF/0.t1"
mkdir "$T/watch-fgn/XcodeDistPipeline.~~~8aQbMc"; dd if=/dev/zero of="$T/watch-fgn/XcodeDistPipeline.~~~8aQbMc/payload.bin" bs=1048576 count=51 2>/dev/null
HMD_TEST_TMP_WATCH="$T/watch-fgn" hmd_test_tmp_guard "$GF" >/dev/null
if [ "${TMP_FINDINGS:-x}" = 0 ] && grep -q 'TMP FOREIGN (1)' "$GF/tmp-section.txt" && grep -q 'XcodeDistPipeline\.~~~8aQbMc' "$GF/tmp-section.txt" && ! grep -q 'TMP LEAK' "$GF/tmp-section.txt" && [ ! -s "$GF/tmp-outside.tsv" ] && grep -q 'another tool' "$GF/tmp-summary.txt"; then ok "a 51 MB XcodeDistPipeline.~~~8aQbMc written while a suite was running (default 50 MB limit): no finding, listed as TMP FOREIGN, not attributed to the suite (not in tmp_outside), and the summary line says so"; else bad "foreign Xcode dir: findings=${TMP_FINDINGS:-} section=$(cat "$GF/tmp-section.txt") outside=$(cat "$GF/tmp-outside.tsv") summary=$(cat "$GF/tmp-summary.txt")"; fi
mkdir "$T/watch-fgn/hmd-agents.leak1"; dd if=/dev/zero of="$T/watch-fgn/hmd-agents.leak1/blob" bs=1048576 count=51 2>/dev/null
HMD_TEST_TMP_WATCH="$T/watch-fgn" hmd_test_tmp_guard "$GF" >/dev/null
if [ "${TMP_FINDINGS:-x}" = 1 ] && grep -q 'TMP LEAK OUTSIDE TMPDIR (1)' "$GF/tmp-section.txt" && grep -qF "/hmd-agents.leak1"$'\t' "$GF/tmp-outside.tsv" && ! grep -q 'XcodeDistPipeline' "$GF/tmp-outside.tsv" && grep -q 'TMP FOREIGN (1)' "$GF/tmp-section.txt"; then ok "a 51 MB hmd-agents.leak1 beside it is still the one finding (TMP LEAK OUTSIDE TMPDIR, attributed, in tmp_outside); the Xcode dir stays foreign"; else bad "hmd-like dir beside the foreign one: findings=${TMP_FINDINGS:-} section=$(cat "$GF/tmp-section.txt") outside=$(cat "$GF/tmp-outside.tsv")"; fi
HMD_TEST_STRICT_TMP=1 HMD_TEST_TMP_WATCH="$T/watch-fgn" hmd_test_tmp_guard "$GF" >/dev/null
if [ "${TMP_FINDINGS:-x}" = 1 ]; then ok "HMD_TEST_STRICT_TMP=1 does not turn the foreign dir into a finding either: still one (hmd-agents.leak1), not two"; else bad "foreign dir under strict: findings=${TMP_FINDINGS:-} section=$(cat "$GF/tmp-section.txt")"; fi
GP="$T/gwork-pat"; mkdir -p "$GP" "$T/watch-pat"
HMD_TEST_TMP_WATCH="$T/watch-pat" hmd_test_tmp_snapshot "$GP/tmp-outside-before.txt"
echo "$((NOW - 5))" > "$GP/0.t0"; echo "$((NOW + 600))" > "$GP/0.t1"
FGN_NAMES=('XcodeDistPipeline.~~~hBisL4' 'cms~~~xAeW4l' 'MyApp_2026-11-12_00-05-48.770.xcdistributionlogs' 'ResultBundle_2026-12-11_00-06-0035.xcresult' 'com.apple.nsurlsessiond')
OWN_NAMES=('hmd-agents.1234' 'heimdall-x1' 'tmp.AbCd1234' 'pip-unpack-ab12' 'hmd-com.apple.leak')
for n in "${FGN_NAMES[@]}" "${OWN_NAMES[@]}"; do mkdir "$T/watch-pat/$n"; dd if=/dev/zero of="$T/watch-pat/$n/blob" bs=1048576 count=2 2>/dev/null; done
HMD_TEST_TMP_LEAK_MAX_MB=1 HMD_TEST_TMP_WATCH="$T/watch-pat" hmd_test_tmp_guard "$GP" >/dev/null
FGN_OK=1; for n in "${FGN_NAMES[@]}"; do grep -qF "/$n"$'\t' "$GP/tmp-foreign.tsv" && ! grep -qF "/$n"$'\t' "$GP/tmp-outside.tsv" || FGN_OK=0; done
OWN_OK=1; for n in "${OWN_NAMES[@]}"; do grep -qF "/$n"$'\t' "$GP/tmp-outside.tsv" && ! grep -qF "/$n"$'\t' "$GP/tmp-foreign.tsv" || OWN_OK=0; done
if [ "$FGN_OK" = 1 ] && grep -q 'TMP FOREIGN (5)' "$GP/tmp-section.txt"; then ok "every name on the foreign list (XcodeDistPipeline.*, cms~~~*, *.xcdistributionlogs, ResultBundle_*.xcresult, com.apple.*) over the limit is listed as foreign and never attributed to a suite"; else bad "foreign names: ok=$FGN_OK section=$(cat "$GP/tmp-section.txt") foreign=$(cat "$GP/tmp-foreign.tsv" 2>&1) outside=$(cat "$GP/tmp-outside.tsv")"; fi
if [ "$OWN_OK" = 1 ] && [ "${TMP_FINDINGS:-x}" = 5 ] && grep -q 'TMP LEAK OUTSIDE TMPDIR (5)' "$GP/tmp-section.txt"; then ok "the names hmd's own suites produce (hmd-*, heimdall-*, tmp.*, pip-unpack-*) and one that merely CONTAINS a foreign name (hmd-com.apple.leak) stay findings at the same size: the list is anchored and never swallows a suite's leak"; else bad "own names: ok=$OWN_OK findings=${TMP_FINDINGS:-} section=$(cat "$GP/tmp-section.txt")"; fi

echo "-- 7. through the REAL run-all.sh (fixture repo): own TMPDIR per suite, receipt, summary line, exit status --"
FX="$T/fx"; mkdir -p "$FX/test/lib" "$FX/bin/lib" "$T/hh" "$T/watch2"
# The fixture sweeps' TMPDIR (ERT, made at the top) must leave a unix socket path room under its own hr.XXXX/s<N> (13 bytes at most here), WHATEVER TMPDIR this suite runs under.
# Asserted outright so that hanging it under $T again turns a plain run red, not only a run inside a sweep, where $T is ~90 bytes deep and the fixture sweeps are refused (exit 6).
ERT_ROOM=$((103 - ${#ERT} - 13))
if [ -d "$ERT" ] && [ "$ERT_ROOM" -ge 60 ]; then ok "the fixture sweeps' TMPDIR is a short private dir ($ERT, ${#ERT} bytes): $ERT_ROOM bytes stay free for a unix socket path under it, however deep this suite's own TMPDIR is"; else bad "fixture TMPDIR '$ERT' (${#ERT} bytes) leaves $ERT_ROOM bytes for a unix socket path, under the 60-byte target: the fixture sweeps are refused inside a sweep"; fi
cp "$RUNALL" "$FX/test/run-all.sh"; cp "$LIB" "$FX/test/lib/run-all-guards.sh"; cp "$REPO/bin/lib/hook-owned-path.sh" "$FX/bin/lib/hook-owned-path.sh"
git -C "$FX" init -q >/dev/null 2>&1; git -C "$FX" add -A >/dev/null 2>&1
git -C "$FX" -c user.email=t@example.com -c user.name=t -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -q --no-verify -m fixture >/dev/null 2>&1
fx_run() { # [K=V ...] -- one fixture sweep, output in $T/fx.out; exit status is the sweep's
  ( cd "$FX" && env -u HMD_TEST_STRICT_TMP -u HMD_TEST_TMP_LEAK_MAX_MB -u HMD_TEST_TMP_WATCH -u HMD_TEST_SOCK_HEADROOM TMPDIR="$ERT" HEIMDALL_HOME="$T/hh" HMD_TEST_MIN_FREE_GB=0 "$@" bash "$FX/test/run-all.sh" --min 1 --jobs 2 --no-retry > "$T/fx.out" 2>&1 )
}
cat > "$FX/test/clean.test.sh" <<'EOF'
d="$(mktemp -d)"; trap 'rm -rf "$d"' EXIT; echo x > "$d/f"
case "$TMPDIR" in */hr.*/s[0-9]*) echo "clean: 1 passed, 0 failed." ;; *) echo "clean: 0 passed, 1 failed. (TMPDIR=$TMPDIR)"; exit 1 ;; esac
EOF
cat > "$FX/test/leaky.test.sh" <<'EOF'
d="$(mktemp -d)"; dd if=/dev/zero of="$d/blob" bs=1048576 count=3 2>/dev/null
mkdir -p "$d/ro/sub"; : > "$d/ro/sub/f"; chmod 555 "$d/ro/sub" "$d/ro"
echo "leaky: 1 passed, 0 failed."
EOF
sed "s#@MARK@#$MARK#g" > "$FX/test/outside.test.sh" <<'EOF'
printf 'x' > "/tmp/@MARK@-hardcoded.dat"
echo "outside: 1 passed, 0 failed."
EOF
fx_run; RC=$?
RCPT="$T/hh/receipts/last-sweep.json"
if [ "$RC" -eq 0 ] && grep -q 'RUN GREEN' "$T/fx.out"; then ok "default limit: a 3 MB leftover and an outside write are reported, the sweep stays green (and clean.test.sh saw its own TMPDIR)"; else bad "default sweep rc=$RC: $(tail -25 "$T/fx.out")"; fi
if grep -qE '^tmp dirs: +1 suite\(s\) left [0-9.]+ MB in their own TMPDIR \(removed\); 0 over the 50 MB limit' "$T/fx.out" && grep -qE '^  leaky\.test\.sh +[0-9.]+ MB in 1 entry' "$T/fx.out"; then ok "the summary line and the leftover table name the leaky suite (and only it)"; else bad "summary: $(grep -E 'tmp |leaky' "$T/fx.out")"; fi
if jq -e '.tmp_leaks | length == 1 and .[0].suite == "leaky.test.sh" and .[0].bytes >= 3145728 and .[0].entries >= 1' "$RCPT" >/dev/null 2>&1; then ok "receipt tmp_leaks = [{suite: leaky.test.sh, bytes >= 3 MB, entries >= 1}]"; else bad "receipt tmp_leaks: $(jq -c .tmp_leaks "$RCPT" 2>&1)"; fi
if grep -q "$MARK-hardcoded" "$T/fx.out" && jq -e --arg m "$MARK-hardcoded" '.tmp_outside | map(select((.path | contains($m)) and (.suites | index("outside.test.sh")))) | length == 1' "$RCPT" >/dev/null 2>&1; then ok "a hard-coded /tmp write is caught, attributed to outside.test.sh, printed and in the receipt (tmp_outside)"; else bad "outside: $(grep -E 'outside|hardcoded' "$T/fx.out") receipt=$(jq -c .tmp_outside "$RCPT" 2>&1)"; fi
if jq -e '.tmp_dirs["clean.test.sh"] == "s0" and .tmp_dirs["leaky.test.sh"] == "s1" and .tmp_dirs["outside.test.sh"] == "s2" and (.tmp_root | test("/hr\\.[A-Za-z0-9]+$"))' "$RCPT" >/dev/null 2>&1; then ok "the receipt keeps the name -> dir map (clean=s0, leaky=s1, outside=s2) and the run root (hr.XXXX), so a path in a log traces back to its suite"; else bad "receipt map: $(jq -c '{tmp_root, tmp_dirs}' "$RCPT" 2>&1)"; fi
if jq -e '.tmp_sock | (.headroom | type) == "number" and .target == 60 and .need == 0 and .dir != ""' "$RCPT" >/dev/null 2>&1; then ok "the receipt records the socket headroom, the 60-byte target and the need (0: the fixture binds no unix socket)"; else bad "receipt tmp_sock: $(jq -c .tmp_sock "$RCPT" 2>&1)"; fi
if [ -z "$(ls -A "$ERT")" ]; then ok "after the sweep nothing is left under the runner's TMPDIR: every suite's dir and the temp root are gone"; else bad "left under TMPDIR: $(ls -A "$ERT")"; fi
rm -f "$FX/test/outside.test.sh"
fx_run HMD_TEST_TMP_LEAK_MAX_MB=1; RC=$?
if [ "$RC" -eq 1 ] && grep -q 'TMP LEAK (1)' "$T/fx.out" && grep -q 'RUN RED' "$T/fx.out" && jq -e '.exit_code == 1' "$RCPT" >/dev/null 2>&1; then ok "a leftover over HMD_TEST_TMP_LEAK_MAX_MB fails the sweep (exit 1, RUN RED, receipt exit_code 1)"; else bad "limit sweep rc=$RC: $(tail -20 "$T/fx.out")"; fi
rm -f "$FX"/test/*.test.sh
printf 'mktemp -d >/dev/null\necho "tiny: 1 passed, 0 failed."\n' > "$FX/test/tiny.test.sh"
fx_run HMD_TEST_STRICT_TMP=1 HMD_TEST_TMP_WATCH="$T/watch2"; RC=$?
if [ "$RC" -eq 1 ] && grep -q 'TMP LEAK (1)' "$T/fx.out"; then ok "HMD_TEST_STRICT_TMP=1: an empty leftover directory alone fails the sweep"; else bad "strict sweep rc=$RC: $(tail -20 "$T/fx.out")"; fi
rm -f "$FX"/test/*.test.sh
printf 'd="$(mktemp -d)"; trap '"'"'rm -rf "$d"'"'"' EXIT\necho "tidy: 1 passed, 0 failed."\n' > "$FX/test/tidy.test.sh"
fx_run HMD_TEST_STRICT_TMP=1 HMD_TEST_TMP_WATCH="$T/watch2"; RC=$?
if [ "$RC" -eq 0 ] && grep -qE '^tmp dirs: +clean' "$T/fx.out" && grep -qE '^tmp outside: +none' "$T/fx.out" && jq -e '.tmp_leaks == [] and .tmp_outside == []' "$RCPT" >/dev/null 2>&1; then ok "a tidy suite passes even strict: summary says clean/none, receipt arrays are empty"; else bad "tidy sweep rc=$RC: $(tail -20 "$T/fx.out")"; fi

# Harness-neutral env: a sweep started inside a Claude Code / codex / grok / agy session must not leak that session's markers into the suites (agy-harness and agy-quota-continue each had to unset them locally).
# The five a RESTARTED session carries (_hmd_sv_relaunch in bin/lib/hmd_supervise.sh exports them) are in the list too: the last, HEIMDALL_NO_INTRO=1, switches the TTY narration off, and a sweep that inherited it went red on four suites that assert on that narration (2026-12-05).
rm -f "$FX"/test/*.test.sh
cat > "$FX/test/envscrub.test.sh" <<'EOF'
leaked=""
for v in CLAUDECODE CLAUDE_CODE_CHILD_SESSION CLAUDE_CODE_ENTRYPOINT HMD_SUPERVISED HMD_SUPERVISED_BACKEND HMD_LAUNCHER_PID CODEX_CI GROK_CLI ANTIGRAVITY_AGENT HMD_RELAUNCHED HMD_RESUME_SESSION_ID HMD_RESTART_COUNT HMD_RESTARTED_FROM HEIMDALL_NO_INTRO; do
  [ -n "$(printenv "$v")" ] && leaked="$leaked $v"
done
if [ -z "$leaked" ]; then echo "envscrub: 1 passed, 0 failed."; else echo "envscrub: 0 passed, 1 failed. (leaked:$leaked)"; exit 1; fi
EOF
fx_run CLAUDECODE=1 CLAUDE_CODE_CHILD_SESSION=1 CLAUDE_CODE_ENTRYPOINT=cli HMD_SUPERVISED=1 HMD_SUPERVISED_BACKEND=claude HMD_LAUNCHER_PID=1 CODEX_CI=1 GROK_CLI=1 ANTIGRAVITY_AGENT=1 HMD_RELAUNCHED=1 HMD_RESUME_SESSION_ID=fixture-sid HMD_RESTART_COUNT=1 HMD_RESTARTED_FROM=fixture HEIMDALL_NO_INTRO=1; RC=$?
if [ "$RC" -eq 0 ] && grep -q 'RUN GREEN' "$T/fx.out"; then ok "run-all.sh scrubs harness env vars (CLAUDECODE, CODEX_CI, GROK_CLI, ANTIGRAVITY_AGENT, HMD_SUPERVISED*, the HMD_RESTART*/HMD_RESUME_SESSION_ID/HMD_RELAUNCHED/HEIMDALL_NO_INTRO group a restarted session carries...) before any suite: the suite saw them all unset"; else bad "harness env leaked into a suite, rc=$RC: $(grep -E 'leaked|envscrub' "$T/fx.out")"; fi
rm -f "$FX"/test/*.test.sh
printf 'd="$(mktemp -d)"; trap '"'"'rm -rf "$d"'"'"' EXIT\necho "tidy: 1 passed, 0 failed."\n' > "$FX/test/tidy.test.sh"  # section 8 sweeps this fixture again

echo "-- 8. disk-space preflight: a sweep on a nearly full volume is REFUSED before anything exists (HMD_TEST_MIN_FREE_GB, default 5) --"
mkdir -p "$T/dfshim"
cat > "$T/dfshim/df" <<'DFEOF'
#!/bin/sh
# Fake `df -Pk PATH`. PATH == $SHIM_DF_LOW_PATH has $SHIM_DF_LOW_KB free; every other path has $SHIM_DF_FREE_KB (default 500 GB). SHIM_DF_FAIL=1: df fails.
[ "${SHIM_DF_FAIL:-0}" = 1 ] && exit 1
last=""; for a in "$@"; do last="$a"; done
free="${SHIM_DF_FREE_KB:-524288000}"
[ "$last" = "${SHIM_DF_LOW_PATH:-}" ] && free="${SHIM_DF_LOW_KB:-1048576}"
mnt="${SHIM_DF_MOUNT:-/fake$(printf '%s' "$last" | tr -c 'A-Za-z0-9' _)}"
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/fake 999999999 1 %s 1%% %s\n' "$free" "$mnt"
DFEOF
chmod +x "$T/dfshim/df"
# HMD_MIN_FREE_PCT=0 below: this section proves the GB floor in isolation. The guards lib also loads the shared percent floor (bin/lib/hmd_disk_floor.sh, 2.4.8) in a real
# checkout, and this fake df reports a 953 GB volume, on which every low-free case here is a tiny percent too -- that floor is proved in test/disk-floor.test.sh.
dfpf() { # [K=V ...] -- hmd_test_disk_preflight under the fake df: prints its output, its status goes to $T/dfpf.rc
  # shellcheck disable=SC2163  # kv is a NAME=VALUE string by design; export "$kv" must export it as-is
  ( export PATH="$T/dfshim:$PATH" TMPDIR="$T/rt" HMD_MIN_FREE_PCT=0; for kv in "$@"; do export "$kv"; done; hmd_test_disk_preflight "$REPO" 2>&1; echo $? > "$T/dfpf.rc" )
}
OUT="$(dfpf)"
if [ "$(cat "$T/dfpf.rc")" = 0 ] && [ -z "$OUT" ]; then ok "500 GB free: the preflight is silent and passes"; else bad "plenty free: rc=$(cat "$T/dfpf.rc") out=$OUT"; fi
OUT="$(dfpf SHIM_DF_LOW_PATH="$T/rt" SHIM_DF_LOW_KB=1048576)"
if [ "$(cat "$T/dfpf.rc")" = 1 ] && printf '%s' "$OUT" | grep -q 'refusing to start' && printf '%s' "$OUT" | grep -qF "TMPDIR=$T/rt" && printf '%s' "$OUT" | grep -q '1.0 GB' && printf '%s' "$OUT" | grep -q 'at least 5 GB' && printf '%s' "$OUT" | grep -q 'HMD_TEST_MIN_FREE_GB' && printf '%s' "$OUT" | grep -q 'no receipt was written' && ! printf '%s' "$OUT" | grep -qF 'the repo '; then ok "TMPDIR's volume at 1 GB of a 5 GB minimum: refused; the message names TMPDIR, the 1.0 GB, the 5 GB, the knob -- and not the repo"; else bad "low TMPDIR: rc=$(cat "$T/dfpf.rc") out=$OUT"; fi
OUT="$(dfpf SHIM_DF_LOW_PATH="$REPO" SHIM_DF_LOW_KB=1048576)"
if [ "$(cat "$T/dfpf.rc")" = 1 ] && printf '%s' "$OUT" | grep -qF "the repo $REPO" && ! printf '%s' "$OUT" | grep -qF 'TMPDIR='; then ok "the repo's volume low while TMPDIR's is fine: refused, and it is the repo that is named"; else bad "low repo: rc=$(cat "$T/dfpf.rc") out=$OUT"; fi
OUT="$(dfpf SHIM_DF_FREE_KB=2097152 SHIM_DF_MOUNT=/vol)"
if [ "$(cat "$T/dfpf.rc")" = 1 ] && [ "$(printf '%s\n' "$OUT" | grep -c 'refusing to start')" = 1 ] && printf '%s' "$OUT" | grep -qF 'and the repo '; then ok "one volume holding TMPDIR and the repo (2 GB free): refused once, with both named"; else bad "same volume: rc=$(cat "$T/dfpf.rc") out=$OUT"; fi
OUT="$(dfpf SHIM_DF_FREE_KB=2097152 HMD_TEST_MIN_FREE_GB=1)"
if [ "$(cat "$T/dfpf.rc")" = 0 ] && [ -z "$OUT" ]; then ok "HMD_TEST_MIN_FREE_GB=1 with 2 GB free: passes"; else bad "min 1: rc=$(cat "$T/dfpf.rc") out=$OUT"; fi
OUT="$(dfpf SHIM_DF_FREE_KB=2097152 HMD_TEST_MIN_FREE_GB=3)"
if [ "$(cat "$T/dfpf.rc")" = 1 ] && printf '%s' "$OUT" | grep -q 'at least 3 GB'; then ok "HMD_TEST_MIN_FREE_GB=3 with 2 GB free: refused, and the message says 3 GB"; else bad "min 3: rc=$(cat "$T/dfpf.rc") out=$OUT"; fi
OUT="$(dfpf SHIM_DF_FREE_KB=1024 HMD_TEST_MIN_FREE_GB=0)"
if [ "$(cat "$T/dfpf.rc")" = 0 ] && [ -z "$OUT" ]; then ok "HMD_TEST_MIN_FREE_GB=0 turns the check off (1 MB free passes)"; else bad "min 0: rc=$(cat "$T/dfpf.rc") out=$OUT"; fi
OUT="$(dfpf SHIM_DF_FAIL=1)"
if [ "$(cat "$T/dfpf.rc")" = 0 ] && printf '%s' "$OUT" | grep -q 'could not read the free space'; then ok "a df that cannot answer skips the check with a notice (a preflight never blocks a sweep on a broken df)"; else bad "df fails: rc=$(cat "$T/dfpf.rc") out=$OUT"; fi
fx_run PATH="$T/dfshim:$PATH" SHIM_DF_LOW_PATH="$ERT" SHIM_DF_LOW_KB=1048576 HMD_TEST_MIN_FREE_GB=5 HEIMDALL_HOME="$T/hh-refused"; RC=$?
if [ "$RC" -eq 5 ] && grep -q 'refusing to start' "$T/fx.out" && grep -q '1.0 GB' "$T/fx.out" && ! grep -q '^progress' "$T/fx.out" && [ ! -e "$T/hh-refused" ] && [ -z "$(ls -A "$ERT")" ]; then ok "through the real run-all.sh: exit 5, no suite ran, and nothing exists afterwards -- no HEIMDALL_HOME (so no lock, marker or receipt), no temp root"; else bad "refused sweep rc=$RC hh=$([ -e "$T/hh-refused" ] && echo present || echo absent) ert=$(ls -A "$ERT"): $(tail -12 "$T/fx.out")"; fi
fx_run PATH="$T/dfshim:$PATH" HMD_TEST_MIN_FREE_GB=5; RC=$?
if [ "$RC" -eq 0 ] && grep -q 'RUN GREEN' "$T/fx.out"; then ok "the same sweep with 500 GB free runs normally"; else bad "control sweep rc=$RC: $(tail -12 "$T/fx.out")"; fi

echo "-- 9. unix socket paths: short names, a computed need, a loud shortfall, and no sweep that is certain to fail (HMD_TEST_SOCK_HEADROOM) --"
RB="$(basename "${TMP_ROOT:-x}")"
if [ "${#RB}" -le 9 ] && [ "${RB#hr.}" != "$RB" ]; then ok "the run root is named $RB (hr.XXXX-short), not a descriptive name that eats socket path"; else bad "run root name: '$RB'"; fi
NEED_LINE="$(hmd_test_sock_need "$REPO")"
if [ "${NEED_LINE%% *}" -ge 23 ] 2>/dev/null && [ "${NEED_LINE#* }" != "-" ]; then ok "the real suites are scanned: the longest unix socket path they build needs ${NEED_LINE%% *} bytes under their temp dir (${NEED_LINE#* })"; else bad "need scan of the repo: '$NEED_LINE'"; fi
mkdir -p "$T/sockrepo/test" "$T/nosockrepo/test"
REL='a/b/c/abcdefghijklmnopqrstuvwxyz0123.sock'
printf '#!/usr/bin/env bash\n# binds a unix socket\npython3 -c "import socket; socket.socket(socket.AF_UNIX)" "$D/%s"\n' "$REL" > "$T/sockrepo/test/x.test.sh"
printf '#!/usr/bin/env bash\necho "no unix sockets here: $D/plain.sock"\n' > "$T/nosockrepo/test/y.test.sh"
if [ "$(hmd_test_sock_need "$T/sockrepo")" = "$(( ${#REL} + 14 )) x.test.sh" ] && [ "$(hmd_test_sock_need "$T/nosockrepo")" = "0 -" ]; then ok "the need is computed from the suites: AF_UNIX + the longest \$VAR/..sock path + the 14 bytes of its own mktemp dir; a .sock name in a suite with no AF_UNIX is ignored"; else bad "need arithmetic: '$(hmd_test_sock_need "$T/sockrepo")' / '$(hmd_test_sock_need "$T/nosockrepo")'"; fi
T50="$(printf '/%049d' 0)"; T85="$(printf '/%084d' 0)"
TMPDIR="/aa" hmd_test_sock_preflight "$REPO" 300 > "$T/sock.out" 2>&1; RC=$?
if [ "$RC" -eq 0 ] && [ ! -s "$T/sock.out" ] && [ "$SOCK_HEADROOM" -eq $((103 - ${#SOCK_DIR})) ] && [ "$SOCK_HEADROOM" -ge 60 ]; then ok "a short TMPDIR leaves $SOCK_HEADROOM bytes under the widest per-suite dir ($SOCK_DIR): silent, passes"; else bad "short TMPDIR: rc=$RC headroom=$SOCK_HEADROOM $(cat "$T/sock.out")"; fi
TMPDIR="$T50" hmd_test_sock_preflight "$REPO" 300 > "$T/sock.out" 2>&1; RC=$?
if [ "$RC" -eq 0 ] && [ "$SOCK_HEADROOM" -eq 40 ] && grep -q 'sock paths: only 40 bytes' "$T/sock.out" && grep -q 'target 60' "$T/sock.out"; then ok "a 50-byte TMPDIR leaves 40 bytes (under the 60 target, over the ${SOCK_NEED} the suites need): a loud warning, the sweep still starts"; else bad "tight TMPDIR: rc=$RC headroom=$SOCK_HEADROOM $(cat "$T/sock.out")"; fi
HMD_TEST_SOCK_HEADROOM=30 TMPDIR="$T50" hmd_test_sock_preflight "$REPO" 300 > "$T/sock.out" 2>&1; RC=$?
if [ "$RC" -eq 0 ] && [ ! -s "$T/sock.out" ] && [ "$SOCK_TARGET" = 30 ]; then ok "HMD_TEST_SOCK_HEADROOM=30 moves the target: the same 40 bytes are now fine and silent"; else bad "target 30: rc=$RC target=$SOCK_TARGET $(cat "$T/sock.out")"; fi
TMPDIR="$T85" hmd_test_sock_preflight "$REPO" 300 > "$T/sock.out" 2>&1; RC=$?
if [ "$RC" -eq 1 ] && [ "$SOCK_HEADROOM" -lt "$SOCK_NEED" ] && grep -q 'refusing to start' "$T/sock.out" && grep -q "needs $SOCK_NEED" "$T/sock.out" && grep -q 'no receipt was written' "$T/sock.out"; then ok "an 85-byte TMPDIR leaves $SOCK_HEADROOM bytes, less than the $SOCK_NEED a suite needs: refused, naming the need"; else bad "deep TMPDIR: rc=$RC headroom=$SOCK_HEADROOM need=$SOCK_NEED $(cat "$T/sock.out")"; fi
rm -f "$FX"/test/*.test.sh
printf '#!/usr/bin/env bash\n# AF_UNIX binder with an absurdly long socket name\nsock="$D/%s.sock"\n' "$(printf '%0100d' 0 | tr 0 x)" > "$FX/test/sock.test.sh"
fx_run HEIMDALL_HOME="$T/hh-refused"; RC=$?
if [ "$RC" -eq 6 ] && grep -q 'refusing to start' "$T/fx.out" && grep -q 'sock.test.sh builds one' "$T/fx.out" && ! grep -q '^progress' "$T/fx.out" && [ ! -e "$T/hh-refused" ] && [ -z "$(ls -A "$ERT")" ]; then ok "through the real run-all.sh: a suite whose socket path cannot fit any TMPDIR -> exit 6 before anything exists (no HEIMDALL_HOME, no temp root)"; else bad "socket refusal rc=$RC hh=$([ -e "$T/hh-refused" ] && echo present || echo absent) ert=$(ls -A "$ERT"): $(tail -12 "$T/fx.out")"; fi
rm -f "$FX"/test/*.test.sh

echo "-- 10. wiring in run-all.sh --"
for needle in 'TMPDIR="$stmp" timeout_run' 'hmd_test_suite_tmp_settle' 'hmd_test_tmp_begin' 'hmd_test_tmp_guard' 'TMP_FINDINGS' 'tmp_leaks' 'hmd_test_disk_preflight' 'hmd_test_sock_preflight' 'tmp_dirs' 'tmp_sock' 'exit 5' 'exit 6'; do
  if grep -qF -- "$needle" "$RUNALL"; then ok "run-all.sh carries: $needle"; else bad "run-all.sh is missing: $needle"; fi
done
if bash -n "$RUNALL" 2>/dev/null; then ok "run-all.sh still parses"; else bad "run-all.sh no longer parses"; fi

echo "-- 11. this suite leaves nothing running --"
LEFT="$(pgrep -f "$MARK|$T/fake/" 2>/dev/null | tr '\n' ' ')"
if [ -z "${LEFT// /}" ]; then ok "no process of this suite is left running"; else bad "still running: $LEFT"; fi

printf '\nrun-all-guards: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
