#!/usr/bin/env bash
# test/agy-statusline-cache.test.sh — agy's statusLine command is never killed.
#
# WHY: agy re-runs the registered statusLine command every updateIntervalMs and SIGKILLs it at timeoutMs ("⚠ Statusline
# error: command failed: signal: killed"). hmd registered timeoutMs 3000 and the vendor-locked renderer, bin/heimdall-statusline,
# which bin/heimdall-statusline-agy wraps, takes 1.5-5 s under load. So the wrapper answers from a per-workspace cache and
# refreshes it in a detached render (stale-while-revalidate); the registrar's timeoutMs 10000 is only the backstop.
#
# HOW: the real wrapper is copied beside a FAKE bin/heimdall-statusline that logs one line per render, can be held on a release
# file, and prints what it was given. Every claim is a count of renders or the state of a file, never a stopwatch: a render that is
# held and never released IS the slow render, and "the tick did not wait for it" is "the tick returned".
#   1  cold: no cache -> one render, printed; the cache is 0600 in a 0700 dir under HEIMDALL_HOME; nothing lands in HOME
#   2  warm: the cached line comes back while the refresh it starts is still running
#   3  single-flight: ticks during a refresh start no second render; the lock is freed after it; the next tick refreshes again
#   4  the key is workspace + COLUMNS + args: no line is shared between them
#   5  cold is bounded: a render held past the cap -> the fallback line; the render finishes later and the next tick shows it
#   6  stale locks: a SIGKILLed refresher (dead pid) is recovered; a live pid older than the TTL is recovered; a hung render is capped
#   7  a cache older than HMD_AGY_SL_MAX_STALE_S is not served
#   8  the stdin payload is never written to disk; every file is 0600
#   9  the refresh sees the normalised quota (rate_limits.five_hour), as a foreground render does
#  10  the detached refresh does not hold the caller's stdout/stderr pipe (a pipe reader still gets EOF while it runs)
#  11  HMD_AGY_SL_SYNC=1 renders in the foreground every time, no cache
#  12  a cache dir that cannot be made degrades to the foreground render
#  13  old cache entries, stale temp files and old lock dirs are swept; a young entry is kept
#  14  the registrar: timeoutMs 10000; a hmd-owned 3000 entry is upgraded; a foreign statusLine is left alone; `render` stays foreground
#
# Hermetic: HOME, HEIMDALL_HOME, the agy settings file and every workspace are temp dirs; no real ~/.heimdall, ~/.claude or
# ~/.gemini is read or written. AGY_SL_WRAPPER / AGY_SL_REGISTRAR name another copy of the two files under test (a mutant).
set -u

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
WRAPPER_SRC="${AGY_SL_WRAPPER:-$REPO/bin/heimdall-statusline-agy}"
REG="${AGY_SL_REGISTRAR:-$REPO/bin/heimdall-statusline-register-agy}"

# An opt-out exported by the calling session would turn the registrar's `register` into `skipped`; the wrapper's knobs are
# set per tick below (the ticks run under env -i), but the registrar and `render` calls inherit this shell.
unset HEIMDALL_NO_STATUSLINE_REGISTER HEIMDALL_NO_AGY_STATUSLINE_REGISTER HMD_AGY_SL_SYNC HMD_AGY_SL_COLD_CAP_MS \
  HMD_AGY_SL_MAX_STALE_S HMD_AGY_SL_REFRESH_CAP_S HMD_AGY_SL_LOCK_TTL_S 2>/dev/null || true

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf "  \033[32mPASS\033[0m %s\n" "$1"; }
bad() { FAIL=$((FAIL+1)); printf "  \033[31mFAIL\033[0m %s\n" "$1"; [ -n "${2:-}" ] && printf "        %s\n" "$2" >&2; }

for tool in python3 perl jq; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "SKIP: $tool unavailable"
    echo "agy-statusline-cache: 0 passed, 0 failed (SKIPPED — $tool unavailable)"
    exit 0
  }
done

T="$(mktemp -d "${TMPDIR:-/tmp}/hmd-agy-sl-cache.XXXXXX")"
RELEASE_ALL="$T/release-all"   # created at cleanup: lets every held fake render finish
PLUG="$T/plugin"               # a plugin root: the wrapper under test + the fake renderer
HH="$T/hh"                     # HEIMDALL_HOME (not created here: the wrapper makes it, so its modes are the wrapper's)
LOG="$T/render.log"            # one line per fake render
CDIR="$HH/agy-statusline-cache"

wait_for() { # <seconds> <command...>: poll every 50 ms until the command succeeds
  # The window is 3x what the caller names: a poll that succeeds returns at once, so the slack costs nothing on a quiet machine
  # and keeps a machine under a load average of 100+ (where a bare fork takes seconds) from failing a correct run.
  local n=$(( $1 * 60 )); shift
  while ! "$@" 2>/dev/null; do n=$((n-1)); [ "$n" -gt 0 ] || return 1; sleep 0.05; done
}
no_locks() { [ -z "$(find "$1" -name '*.lock' -type d 2>/dev/null)" ]; }
cleanup() {
  : > "$RELEASE_ALL" 2>/dev/null || true
  wait_for 10 no_locks "$T"
  rm -rf "$T" 2>/dev/null || true
}
trap cleanup EXIT

mkdir -p "$PLUG/bin/lib" "$T/home"
: > "$LOG"
cp "$WRAPPER_SRC" "$PLUG/bin/heimdall-statusline-agy"
cp "$REPO/bin/lib/hmd-python.sh" "$PLUG/bin/lib/hmd-python.sh"
cat > "$PLUG/bin/heimdall-statusline" <<'FAKE'
#!/usr/bin/env bash
# Fake bin/heimdall-statusline: one log line per render; held while FAKE_HOLD names a file that does not exist yet.
BLOB="$(cat)"
printf '%s\n' "$$" >> "$FAKE_LOG"
n="$(wc -l < "$FAKE_LOG" | tr -d ' ')"
if [ -n "${FAKE_HOLD:-}" ]; then
  i=0
  while [ ! -e "$FAKE_HOLD" ] && [ ! -e "$FAKE_RELEASE_ALL" ] && [ "$i" -lt 800 ]; do sleep 0.05; i=$((i+1)); done
fi
ws="$(printf '%s' "$BLOB" | sed -n 's/.*"cwd":"\([^"]*\)".*/\1/p')"
five=no; case "$BLOB" in *'"five_hour"'*) five=yes ;; esac
printf 'RENDER-%s cols=%s args=%s ws=%s five=%s\n' "$n" "${COLUMNS:-}" "$*" "${ws##*/}" "$five"
FAKE
chmod +x "$PLUG/bin/heimdall-statusline-agy" "$PLUG/bin/heimdall-statusline"

EXTRA=""   # more JSON members for the next tick's payload, e.g. ,"quota":{...}
ARGS=""    # arguments for the next tick's wrapper call
tick() { # <workspace> [VAR=value ...]: one agy tick against the wrapper copy. stdout -> OUT, exit status -> RC, stderr -> ERR
  local ws="$T/$1"; shift
  mkdir -p "$ws"
  # shellcheck disable=SC2086  # ARGS is a word list on purpose
  # HMD_AGY_SL_COLD_CAP_MS is raised well above the 2000 default: the fake renders at once, so a cold tick returns as soon as the line
  # is published, and only a machine too loaded to start a refresher within it would turn a correct cold tick into the fallback line.
  # Case 5 names its own cap (a later assignment wins). The alarm only ends a wrapper that hangs.
  printf '{"cwd":"%s","antigravity":true,"modelName":"Gemini 4"%s}' "$ws" "$EXTRA" \
    | env -i PATH="$PATH" HOME="$T/home" HEIMDALL_HOME="$HH" FAKE_LOG="$LOG" FAKE_RELEASE_ALL="$RELEASE_ALL" COLUMNS=120 HMD_AGY_SL_COLD_CAP_MS=8000 "$@" \
        perl -e 'alarm 25; exec @ARGV' "$PLUG/bin/heimdall-statusline-agy" $ARGS >"$T/out" 2>"$T/err"
  RC=$?
  OUT="$(cat "$T/out")"; ERR="$(cat "$T/err")"
}
renders()    { wc -l < "$LOG" | tr -d ' '; }
renders_ge() { [ "$(renders)" -ge "$1" ]; }
cache_has()  { grep -q -- "$1" "$2"/*.out; }   # <pattern> <cache dir>: some cached line matches
bad_modes()  { find "$1" \( -type f ! -perm 600 \) -o \( -type d ! -perm 700 \) 2>/dev/null; }
aged()       { touch -t 200001010000 "$@"; }   # a mtime far beyond every TTL

echo "── 1. cold: no cache → one render, printed; 0600 cache in a 0700 dir under HEIMDALL_HOME ──"
tick ws-a
wait_for 10 no_locks "$HH"
FIRST="$OUT"
if [ "$RC" = 0 ] && [ "$OUT" = "RENDER-1 cols=120 args= ws=ws-a five=no" ] && [ -z "$ERR" ] && [ "$(renders)" = 1 ]; then
  ok "a cold tick renders once, prints that render, exits 0 and keeps stderr silent"
else
  bad "cold tick" "rc=$RC out=[$OUT] err=[$ERR] renders=$(renders)"
fi
CFILES="$(find "$CDIR" -type f 2>/dev/null)"
if [ -d "$CDIR" ] && [ "$(printf '%s\n' "$CFILES" | grep -c .)" = 1 ] && [ "$(cat "$CFILES" 2>/dev/null)" = "$FIRST" ] \
   && [ -z "$(bad_modes "$HH")" ] && [ -z "$(find "$T/home" -mindepth 1 2>/dev/null)" ]; then
  ok "the render is cached in \$HEIMDALL_HOME/agy-statusline-cache (files 0600, dirs 0700) and nothing else is written, HOME included"
else
  bad "cold tick left the wrong files" "files=[$CFILES] modes=[$(bad_modes "$HH")] home=[$(find "$T/home" -mindepth 1 2>/dev/null)]"
fi

echo "── 2. warm: the cached line returns while its refresh is still running ──"
tick ws-a FAKE_HOLD="$T/hold-a"
if [ "$RC" = 0 ] && [ "$OUT" = "$FIRST" ] && [ -z "$ERR" ]; then
  ok "a warm tick prints the cached render and returns although the refresh it started is held"
else
  bad "warm tick did not return the cache" "rc=$RC out=[$OUT] first=[$FIRST] err=[$ERR]"
fi
if wait_for 10 renders_ge 2 && [ -n "$(find "$CDIR" -name '*.lock' -type d)" ]; then
  ok "the refresh runs detached: a second render started and holds the lock"
else
  bad "the warm tick started no refresh" "renders=$(renders) locks=[$(find "$CDIR" -name '*.lock' -type d)]"
fi

echo "── 3. single-flight ──"
SAME=1
for _ in 1 2 3 4 5; do
  tick ws-a FAKE_HOLD="$T/hold-a"
  { [ "$RC" = 0 ] && [ "$OUT" = "$FIRST" ]; } || { SAME=0; break; }
done
if [ "$SAME" = 1 ] && [ "$(renders)" = 2 ]; then
  ok "five more ticks during the held refresh print the cache and start no second render (2 renders in all)"
else
  bad "ticks stacked renders or lost the cache" "same=$SAME renders=$(renders) last=[$OUT]"
fi
: > "$T/hold-a"
if wait_for 10 cache_has 'RENDER-2 ' "$CDIR" && wait_for 10 no_locks "$HH"; then
  tick ws-a
  if [ "$RC" = 0 ] && printf '%s' "$OUT" | grep -q '^RENDER-2 ' && wait_for 10 renders_ge 3; then
    ok "once the refresh ends the lock is freed: the next tick prints the new line and starts the next refresh (3 renders)"
  else
    bad "no refresh after the lock was freed" "rc=$RC out=[$OUT] renders=$(renders)"
  fi
else
  bad "the held refresh never published or never freed its lock" "cache=[$(cat "$CDIR"/*.out 2>/dev/null)] locks=[$(find "$CDIR" -name '*.lock' -type d)]"
fi
wait_for 10 no_locks "$HH"

echo "── 4. the key is workspace + COLUMNS + args ──"
tick ws-b
B_LINE="$OUT"
tick ws-a COLUMNS=80
W_LINE="$OUT"
ARGS="--no-color"; tick ws-a; A_LINE="$OUT"; ARGS=""
wait_for 10 no_locks "$HH"
tick ws-a
if printf '%s' "$B_LINE" | grep -q 'cols=120 args= ws=ws-b ' \
   && printf '%s' "$W_LINE" | grep -q 'cols=80 args= ws=ws-a ' \
   && printf '%s' "$A_LINE" | grep -q 'cols=120 args=--no-color ws=ws-a ' \
   && printf '%s' "$OUT" | grep -q 'cols=120 args= ws=ws-a '; then
  ok "another workspace, another COLUMNS and other arguments each get their own line; the first workspace's line is still its own"
else
  bad "a cached line bled across keys" "b=[$B_LINE] cols80=[$W_LINE] args=[$A_LINE] a=[$OUT]"
fi
wait_for 10 no_locks "$HH"

echo "── 5. cold is bounded ──"
N0="$(renders)"
tick ws-c HMD_AGY_SL_COLD_CAP_MS=300 FAKE_HOLD="$T/hold-c"
if [ "$RC" = 0 ] && [ "$OUT" = "[ heimdall ]" ] && [ -z "$ERR" ] && wait_for 10 renders_ge "$((N0+1))"; then
  ok "a render held past the cold cap gives up: the fallback line, exit 0, the render keeps going in the background"
else
  bad "the cold tick waited for the render or printed the wrong thing" "rc=$RC out=[$OUT] err=[$ERR] renders=$(renders) was=$N0"
fi
: > "$T/hold-c"
if wait_for 10 cache_has 'ws=ws-c ' "$CDIR"; then
  tick ws-c
  if [ "$RC" = 0 ] && printf '%s' "$OUT" | grep -q '^RENDER-[0-9]* cols=120 args= ws=ws-c '; then
    ok "the render that outlived the cap published its line: the next tick prints it"
  else
    bad "the next tick did not show the late render" "rc=$RC out=[$OUT]"
  fi
else
  bad "the late render was never published" "cache=[$(cat "$CDIR"/*.out 2>/dev/null)]"
fi
wait_for 10 no_locks "$HH"

echo "── 6. stale locks ──"
HH6="$T/hh6"; C6="$HH6/agy-statusline-cache"
tick ws-d HEIMDALL_HOME="$HH6"
wait_for 10 no_locks "$HH6"
N0="$(renders)"
tick ws-d HEIMDALL_HOME="$HH6" FAKE_HOLD="$T/hold-d"
wait_for 10 renders_ge "$((N0+1))"
LOCK6="$(find "$C6" -name '*.lock' -type d | head -1)"
PID6="$(cat "$LOCK6/pid" 2>/dev/null || true)"
if [ -n "$PID6" ] && kill -9 "$PID6" 2>/dev/null; then
  pid_dead() { ! kill -0 "$1" 2>/dev/null; }
  wait_for 5 pid_dead "$PID6"
  N1="$(renders)"
  tick ws-d HEIMDALL_HOME="$HH6"
  if [ "$RC" = 0 ] && wait_for 10 renders_ge "$((N1+1))" && wait_for 10 no_locks "$C6"; then
    ok "a lock whose refresher was SIGKILLed (dead pid, not yet old) is recovered: the next tick refreshes and frees it"
  else
    bad "a dead refresher's lock wedged the cache" "rc=$RC renders=$(renders) was=$N1 locks=[$(find "$C6" -name '*.lock' -type d)]"
  fi
else
  bad "no lock with the refresher's pid was found to kill" "lock=[$LOCK6] pid=[$PID6]"
fi
N0="$(renders)"
tick ws-d HEIMDALL_HOME="$HH6" FAKE_HOLD="$T/hold-d2"
wait_for 10 renders_ge "$((N0+1))"
LOCK6="$(find "$C6" -name '*.lock' -type d | head -1)"
if [ -n "$LOCK6" ]; then
  aged "$LOCK6"
  N1="$(renders)"
  tick ws-d HEIMDALL_HOME="$HH6"
  if [ "$RC" = 0 ] && wait_for 10 renders_ge "$((N1+1))"; then
    ok "a lock older than the TTL is recovered although its pid is alive (a recycled pid cannot wedge the cache)"
  else
    bad "an old lock with a live pid wedged the cache" "rc=$RC renders=$(renders) was=$N1"
  fi
else
  bad "the held refresh took no lock" "renders=$(renders)"
fi
wait_for 10 no_locks "$C6"
N0="$(renders)"
tick ws-d HEIMDALL_HOME="$HH6" HMD_AGY_SL_REFRESH_CAP_S=3 FAKE_HOLD="$T/hold-d3"
wait_for 10 renders_ge "$((N0+1))"
FPID="$(tail -1 "$LOG")"
fake_dead() { ! kill -0 "$FPID" 2>/dev/null; }
if wait_for 10 no_locks "$C6" && wait_for 5 fake_dead; then
  ok "a render that hangs is killed at HMD_AGY_SL_REFRESH_CAP_S and frees the lock (hung renders cannot pile up)"
else
  bad "a hung render outlived its cap" "fake pid $FPID alive=$(kill -0 "$FPID" 2>/dev/null && echo yes || echo no) locks=[$(find "$C6" -name '*.lock' -type d)]"
fi

echo "── 7. a cache past HMD_AGY_SL_MAX_STALE_S is not served ──"
HH7="$T/hh7"; C7="$HH7/agy-statusline-cache"
tick ws-e HEIMDALL_HOME="$HH7"
wait_for 10 no_locks "$C7"
OLD="$OUT"
aged "$C7"/*.out
tick ws-e HEIMDALL_HOME="$HH7" HMD_AGY_SL_MAX_STALE_S=60
if [ "$RC" = 0 ] && [ "$OUT" != "$OLD" ] && printf '%s' "$OUT" | grep -q '^RENDER-[0-9]* cols=120 args= ws=ws-e '; then
  ok "an entry older than the stale limit is not printed: the tick waits for a fresh render instead"
else
  bad "a too-old cache was served" "rc=$RC old=[$OLD] out=[$OUT]"
fi
wait_for 10 no_locks "$C7"

echo "── 8. no secrets on disk ──"
HH8="$T/hh8"
CANARY_FIELD="auth_""token"   # split so secret scanners don't flag this test-only canary
EXTRA=',"'"$CANARY_FIELD"'":"CANARY-9f2e7c41"'
tick ws-f HEIMDALL_HOME="$HH8"
wait_for 10 no_locks "$HH8"
tick ws-f HEIMDALL_HOME="$HH8"
wait_for 10 no_locks "$HH8"
EXTRA=""
if [ -z "$(grep -rl 'CANARY-9f2e7c41' "$HH8" "$T/home" 2>/dev/null)" ] && [ -n "$(find "$HH8" -type f)" ] && [ -z "$(bad_modes "$HH8")" ]; then
  ok "the stdin payload (a canary token in it) never reaches disk; every file under the heimdall home is 0600, every dir 0700"
else
  bad "the payload leaked or a mode is loose" "leak=[$(grep -rl 'CANARY-9f2e7c41' "$HH8" "$T/home" 2>/dev/null)] modes=[$(bad_modes "$HH8")]"
fi

echo "── 9. the refresh normalises the quota like a foreground render ──"
HH9="$T/hh9"
EXTRA=',"quota":{"remaining_percentage":72,"reset_time":"2099-01-01T00:00:00Z"}'
tick ws-q HEIMDALL_HOME="$HH9"
EXTRA=""
wait_for 10 no_locks "$HH9"
if [ "$RC" = 0 ] && printf '%s' "$OUT" | grep -q ' five=yes$'; then
  ok "the renderer behind the cache was handed rate_limits.five_hour built from the agy quota"
else
  bad "the refresh skipped the quota normalisation" "rc=$RC out=[$OUT]"
fi

echo "── 10. the detached refresh does not hold the caller's pipe ──"
rm -f "$T/hold-p"
T0=$SECONDS
printf '{"cwd":"%s","antigravity":true}' "$T/ws-a" \
  | env -i PATH="$PATH" HOME="$T/home" HEIMDALL_HOME="$HH" FAKE_LOG="$LOG" FAKE_RELEASE_ALL="$RELEASE_ALL" COLUMNS=120 FAKE_HOLD="$T/hold-p" \
      perl -e 'alarm 12; exec @ARGV' "$PLUG/bin/heimdall-statusline-agy" 2>&1 | cat > "$T/pipe-out"
DT=$((SECONDS - T0))
if [ "$DT" -lt 12 ] && printf '%s' "$(cat "$T/pipe-out")" | grep -q '^RENDER-'; then
  ok "a reader of the wrapper's stdout+stderr pipe gets EOF while the refresh (held for up to 40 s) still runs (${DT}s)"
else
  bad "the refresh kept the caller's pipe open" "elapsed=${DT}s out=[$(cat "$T/pipe-out")]"
fi
: > "$T/hold-p"
wait_for 10 no_locks "$HH"

echo "── 11. HMD_AGY_SL_SYNC=1 renders in the foreground, uncached ──"
HH11="$T/hh11"
tick ws-g HEIMDALL_HOME="$HH11" HMD_AGY_SL_SYNC=1; S1="$OUT"; R1="$RC"
tick ws-g HEIMDALL_HOME="$HH11" HMD_AGY_SL_SYNC=1; S2="$OUT"; R2="$RC"
if [ "$R1" = 0 ] && [ "$R2" = 0 ] && [ "$S1" != "$S2" ] && printf '%s%s' "$S1" "$S2" | grep -q 'RENDER-.*RENDER-' && [ ! -e "$HH11/agy-statusline-cache" ]; then
  ok "with HMD_AGY_SL_SYNC=1 every tick renders its own payload and no cache is made (what the launch HUD and the payload-exact tests need)"
else
  bad "the sync switch cached or reused a line" "s1=[$S1] s2=[$S2] rc=$R1/$R2 cache=$(ls "$HH11" 2>/dev/null)"
fi

echo "── 12. a cache dir that cannot be made degrades to the foreground render ──"
: > "$T/hh-file"
tick ws-u HEIMDALL_HOME="$T/hh-file"
if [ "$RC" = 0 ] && printf '%s' "$OUT" | grep -q '^RENDER-[0-9]* cols=120 args= ws=ws-u ' && [ -f "$T/hh-file" ]; then
  ok "with no usable cache dir the wrapper still renders (in the foreground) and exits 0"
else
  bad "an unusable cache dir broke the tick" "rc=$RC out=[$OUT] err=[$ERR]"
fi

echo "── 13. old entries are swept ──"
HH13="$T/hh13"; C13="$HH13/agy-statusline-cache"
mkdir -p "$C13/old-lock.lock" "$C13/old-dir.stale.7"
: > "$C13/old-key.out"; : > "$C13/old.tmp.77"; : > "$C13/young-key.out"; : > "$C13/old-lock.lock/pid"; : > "$C13/old-dir.stale.7/pid"
aged "$C13/old-key.out" "$C13/old.tmp.77" "$C13/old-lock.lock" "$C13/old-dir.stale.7"
tick ws-s HEIMDALL_HOME="$HH13"
swept() { [ ! -e "$C13/old-key.out" ] && [ ! -e "$C13/old.tmp.77" ] && [ ! -e "$C13/old-lock.lock" ] && [ ! -e "$C13/old-dir.stale.7" ]; }
if wait_for 10 swept && [ -e "$C13/young-key.out" ] && cache_has 'ws=ws-s ' "$C13"; then
  ok "a refresh sweeps an old cache entry, an old temp file and old lock/stale dirs, and keeps a young entry and its own"
else
  bad "the sweep missed or over-reached" "left=[$(ls "$C13")]"
fi

echo "── 14. the registrar: timeoutMs 10000, upgrade, foreign statusLine, render ──"
CFG="$T/agy-settings.json"
reg() { HOME="$T/home" HEIMDALL_AGY_CLI_CONFIG="$CFG" "$REG" "$@" 2>/dev/null; }
rm -f "$CFG"
R_NEW="$(reg register)"; R_AGAIN="$(reg register)"; R_STATUS="$(reg status)"
if [ "$R_NEW" = registered ] && [ "$R_AGAIN" = current ] && [ "$R_STATUS" = current ] \
   && jq -e '.statusLine.type == "command" and .statusLine.padding == 0 and .statusLine.updateIntervalMs == 3000 and .statusLine.timeoutMs == 10000 and (.statusLine.command | endswith("/bin/heimdall-statusline-agy"))' "$CFG" >/dev/null 2>&1; then
  ok "a fresh register writes timeoutMs 10000 (updateIntervalMs stays 3000); register is then current and status agrees"
else
  bad "fresh registration" "new=$R_NEW again=$R_AGAIN status=$R_STATUS cfg=$(cat "$CFG" 2>/dev/null)"
fi
jq -n --arg c "$REPO/bin/heimdall-statusline-agy" \
  '{colorScheme:"dark", statusLine:{type:"command", command:$c, padding:0, updateIntervalMs:3000, timeoutMs:3000}, trustedWorkspaces:["/tmp/w"]}' > "$CFG"
U_STATUS="$(reg status)"; U_REG="$(reg register)"; U_AGAIN="$(reg register)"
if [ "$U_STATUS" = would-register ] && [ "$U_REG" = registered ] && [ "$U_AGAIN" = current ] \
   && jq -e '.statusLine.timeoutMs == 10000 and .colorScheme == "dark" and .trustedWorkspaces[0] == "/tmp/w"' "$CFG" >/dev/null 2>&1; then
  ok "an hmd-owned entry still saying timeoutMs 3000 is reported would-register, upgraded to 10000 by register, siblings kept"
else
  bad "the 3000 entry was not upgraded" "status=$U_STATUS reg=$U_REG again=$U_AGAIN cfg=$(cat "$CFG" 2>/dev/null)"
fi
printf '{"colorScheme":"dark","statusLine":{"type":"command","command":"/usr/local/bin/custom-hud","timeoutMs":3000}}\n' > "$CFG"
F_BEFORE="$(cat "$CFG")"; F_REG="$(reg register)"; F_STATUS="$(reg status)"
if [ "$F_REG" = kept-custom ] && [ "$F_STATUS" = kept-custom ] && [ "$(cat "$CFG")" = "$F_BEFORE" ]; then
  ok "a user's own non-hmd statusLine (timeoutMs 3000 included) is neither upgraded nor touched"
else
  bad "a foreign statusLine was changed" "reg=$F_REG status=$F_STATUS cfg=$(cat "$CFG")"
fi
HH14="$T/hh14"
rend() { HOME="$T/home" HEIMDALL_HOME="$HH14" FAKE_LOG="$LOG" FAKE_RELEASE_ALL="$RELEASE_ALL" COLUMNS=100 "$REG" render --root "$PLUG" --cwd "$T/ws-r" --no-color 2>/dev/null; }
mkdir -p "$T/ws-r"
P1="$(rend)"; P2="$(rend)"
if printf '%s' "$P1" | grep -q '^RENDER-[0-9]* cols=100 args= ws=ws-r ' && [ "$P1" != "$P2" ] && printf '%s' "$P2" | grep -q '^RENDER-' && [ ! -e "$HH14/agy-statusline-cache" ]; then
  ok "\`register-agy render\` (the launch HUD) renders in the foreground every call: no cached, stale line"
else
  bad "the render subcommand went through the cache" "p1=[$P1] p2=[$P2] cache=$(ls "$HH14" 2>/dev/null)"
fi

echo
echo "agy-statusline-cache: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
