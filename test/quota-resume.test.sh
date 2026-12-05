#!/usr/bin/env bash
# test/quota-resume.test.sh — hermetic tests for bin/lib/quota_stop.py and
# bin/heimdall-quota-resume: classifying a QUOTA-EXHAUSTION agent termination
# vs. a genuine failure, resolving the wall-clock reset to an absolute epoch,
# recording lossless git state, and the silent-unless-ready resume-hint.
#
# Every falsifier in this file runs the REAL code path with one parameter
# changed (never a mocked/neutered copy) and asserts the WRONG behavior
# appears — proving the safety mechanism is load-bearing, not decorative.
# Network/control-plane access: none. HOME/HEIMDALL_HOME are always isolated
# under a mktemp -d workdir.

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
PY_BIN="$(command -v python3 2>/dev/null || command -v python 2>/dev/null || true)"
CLI="$ROOT/bin/heimdall-quota-resume"
LIB="$ROOT/bin/lib/quota_stop.py"
HOOKS="$ROOT/hooks/hooks.json"

PASS=0
FAIL=0
ok()  { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }

command -v jq >/dev/null 2>&1 || { echo "FATAL: jq required"; exit 1; }
[ -n "$PY_BIN" ] || { echo "FATAL: python3 required"; exit 1; }
[ -f "$LIB" ] || { echo "FATAL: $LIB missing"; exit 1; }
[ -x "$CLI" ] || { echo "FATAL: $CLI missing or not executable"; exit 1; }
[ -f "$HOOKS" ] || { echo "FATAL: $HOOKS missing"; exit 1; }

WORK="$(mktemp -d -t "quota-resume-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK"

# Ground truth epoch for a wall-clock local time, computed directly via
# datetime+zoneinfo (NOT via quota_stop.py's resolve_reset_epoch) — an
# independent check of the arithmetic under test, not a self-check.
epoch_for() { # <year> <month> <day> <hour24> <minute> <tz>
  "$PY_BIN" -c "
from zoneinfo import ZoneInfo
from datetime import datetime
dt = datetime($1, $2, $3, $4, $5, 0, tzinfo=ZoneInfo('$6'))
print(int(dt.timestamp()))
"
}

REAL_MSG_1="Agent terminated early due to an API error: You've hit your session limit · resets 12:40pm (Asia/Calcutta)"
REAL_MSG_2="Agent terminated early due to an API error: You've hit your usage limit · resets 5:40pm (Asia/Calcutta)"

echo "== section 1: classify() =="

out="$(printf '%s' "$REAL_MSG_1" | "$PY_BIN" "$LIB" classify)"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "quota" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_local')" = "12:40pm" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_tz')" = "Asia/Calcutta" ] \
  && ok "real msg 1 (session limit) classifies quota, exit 0" \
  || bad "real msg 1 classify — got rc=$rc out=$out"

out="$(printf '%s' "$REAL_MSG_2" | "$PY_BIN" "$LIB" classify)"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "quota" ] \
  && ok "real msg 2 (usage limit) classifies quota, exit 0" \
  || bad "real msg 2 classify — got rc=$rc out=$out"

# DEFECT (2026-09-06): the REAL text Claude Code emits omits minutes entirely
# when the reset lands on the hour — "resets 2pm", never "resets 2:00pm".
# REAL_MSG_3 is the VERBATIM production string; this must never again pass on
# a fabricated/rounded shape. REAL_MSG_4 is the same real shape WITH minutes,
# proving the fix adds a case rather than replacing one (no regression).
REAL_MSG_3="You've hit your session limit · resets 2pm (Asia/Calcutta)"
REAL_MSG_4="You've hit your session limit · resets 2:30pm (Asia/Calcutta)"

out="$(printf '%s' "$REAL_MSG_3" | "$PY_BIN" "$LIB" classify)"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "quota" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_local')" = "2pm" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_tz')" = "Asia/Calcutta" ] \
  && ok "REAL PRODUCTION STRING real msg 3 (hour-only reset, no :MM) classifies quota, exit 0" \
  || bad "real msg 3 (hour-only) classify — got rc=$rc out=$out"

out="$(printf '%s' "$REAL_MSG_4" | "$PY_BIN" "$LIB" classify)"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "quota" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_local')" = "2:30pm" ] \
  && ok "real msg 4 (minutes-present reset) still classifies quota, exit 0 (no regression)" \
  || bad "real msg 4 (minutes-present) classify — got rc=$rc out=$out"

# FALSIFIER: anchor phrase present, reset clause absent — must NOT classify
# quota. Proves the reset-clause requirement is load-bearing, not vestigial.
out="$(printf '%s' "You've hit your session limit for this billing period." | "$PY_BIN" "$LIB" classify)"; rc=$?
[ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "unknown" ] \
  && [ "$(printf '%s' "$out" | jq -r '.anchor_matched')" = "true" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_clause_matched')" = "false" ] \
  && ok "FALSIFIER: anchor-only (no reset clause) -> unknown, exit 1 (reset-clause requirement is load-bearing)" \
  || bad "FALSIFIER anchor-only — got rc=$rc out=$out"

# FALSIFIER: reset clause present, anchor phrase absent — must NOT classify
# quota. Proves the anchor requirement is load-bearing, not vestigial.
out="$(printf '%s' "Nightly job finished; next run resets 5:40pm (Asia/Calcutta)." | "$PY_BIN" "$LIB" classify)"; rc=$?
[ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "unknown" ] \
  && [ "$(printf '%s' "$out" | jq -r '.anchor_matched')" = "false" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_clause_matched')" = "true" ] \
  && ok "FALSIFIER: reset-clause-only (no anchor) -> unknown, exit 1 (anchor requirement is load-bearing)" \
  || bad "FALSIFIER reset-clause-only — got rc=$rc out=$out"

# False-positive guard: a generic, unrelated HTTP rate-limit message must
# never be mistaken for a Claude quota stop.
out="$(printf '%s' "HTTP 429 Too Many Requests: rate limit exceeded, retry after 30 seconds" | "$PY_BIN" "$LIB" classify)"; rc=$?
[ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "unknown" ] \
  && ok "unrelated generic rate-limit text classifies unknown (no false positive)" \
  || bad "generic rate-limit text — got rc=$rc out=$out"

out="$(printf '%s' "" | "$PY_BIN" "$LIB" classify)"; rc=$?
[ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "unknown" ] \
  && ok "empty text classifies unknown, exit 1, no crash" \
  || bad "empty text classify — got rc=$rc out=$out"

echo "== section 2: resolve_reset_epoch() =="

# 2a: target later today -> resolves today, no roll.
NOW_2A="$(epoch_for 2026 1 15 17 0 Asia/Calcutta)"
EXPECT_2A="$(epoch_for 2026 1 15 17 40 Asia/Calcutta)"
out="$("$PY_BIN" "$LIB" resolve --hour 5 --minute 40 --ampm pm --tz Asia/Calcutta --now "$NOW_2A")"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.reset_epoch')" = "$EXPECT_2A" ] \
  && [ "$(printf '%s' "$out" | jq -r '.rolled_to_tomorrow')" = "false" ] \
  && ok "2a: target later today resolves today, rolled=false" \
  || bad "2a — expected epoch=$EXPECT_2A got out=$out"

# 2b: target already passed today (well beyond default skew) -> rolls to tomorrow.
NOW_2B="$(epoch_for 2026 1 15 18 0 Asia/Calcutta)"
EXPECT_2B="$(epoch_for 2026 1 16 17 40 Asia/Calcutta)"
out="$("$PY_BIN" "$LIB" resolve --hour 5 --minute 40 --ampm pm --tz Asia/Calcutta --now "$NOW_2B")"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.reset_epoch')" = "$EXPECT_2B" ] \
  && [ "$(printf '%s' "$out" | jq -r '.rolled_to_tomorrow')" = "true" ] \
  && ok "2b: target already passed today rolls to tomorrow" \
  || bad "2b — expected epoch=$EXPECT_2B got out=$out"

# 2c FALSIFIER: now = target + 1 second. skew=0 (naive) wrongly rolls a whole
# day out on 1s of clock noise; skew=120 (real default) correctly does not.
# Same real `resolve` subcommand, same input, only --skew differs — proves
# the tolerance parameter is load-bearing, not decorative.
TARGET_2C="$(epoch_for 2026 1 15 17 40 Asia/Calcutta)"
NOW_2C=$((TARGET_2C + 1))
out_naive="$("$PY_BIN" "$LIB" resolve --hour 5 --minute 40 --ampm pm --tz Asia/Calcutta --now "$NOW_2C" --skew 0)"
out_real="$("$PY_BIN" "$LIB" resolve --hour 5 --minute 40 --ampm pm --tz Asia/Calcutta --now "$NOW_2C" --skew 120)"
[ "$(printf '%s' "$out_naive" | jq -r '.rolled_to_tomorrow')" = "true" ] \
  && [ "$(printf '%s' "$out_real" | jq -r '.rolled_to_tomorrow')" = "false" ] \
  && ok "FALSIFIER: skew=0 wrongly rolls on 1s noise; skew=120 (default) does not — tolerance is load-bearing" \
  || bad "FALSIFIER skew — naive=$out_naive real=$out_real"

# 2d: unknown timezone fails closed, non-empty error, never guesses.
out="$("$PY_BIN" "$LIB" resolve --hour 5 --minute 40 --ampm pm --tz Not/ARealZone --now "$NOW_2A")"; rc=$?
err="$(printf '%s' "$out" | jq -r '.error')"
[ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.ok')" = "false" ] && [ -n "$err" ] && [ "$err" != "null" ] \
  && ok "2d: unknown timezone fails closed with a non-empty error" \
  || bad "2d — got rc=$rc out=$out"

# 2e: out-of-range hour (13 on a 12-hour clock) fails closed — trust-boundary
# validation, not silently reinterpreted via modulo into a different hour.
out="$("$PY_BIN" "$LIB" resolve --hour 13 --minute 40 --ampm pm --tz Asia/Calcutta --now "$NOW_2A")"; rc=$?
[ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.ok')" = "false" ] \
  && ok "2e: out-of-range hour (13) fails closed (trust-boundary validation)" \
  || bad "2e — got rc=$rc out=$out"

# 2f: DST correctness. America/New_York springs forward 2025-03-09 02:00->03:00.
# now=01:00 EST (before transition, UTC-5); target=04:00 same calendar day,
# which falls AFTER the transition (EDT, UTC-4). If the code used a fixed
# offset for the whole day instead of re-deriving it from the target's own
# date, this would land an hour off. epoch_for() constructs the target
# datetime directly (independent of resolve_reset_epoch's replace()+roll
# logic) so this is a real cross-check, not the code checking itself.
NOW_2F="$(epoch_for 2025 3 9 1 0 America/New_York)"
EXPECT_2F="$(epoch_for 2025 3 9 4 0 America/New_York)"
out="$("$PY_BIN" "$LIB" resolve --hour 4 --minute 0 --ampm am --tz America/New_York --now "$NOW_2F")"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.reset_epoch')" = "$EXPECT_2F" ] \
  && [ "$(printf '%s' "$out" | jq -r '.rolled_to_tomorrow')" = "false" ] \
  && ok "2f: DST spring-forward transition resolves to the correct UTC instant" \
  || bad "2f — expected epoch=$EXPECT_2F got out=$out"

echo "== section 3: detect() pipeline =="

out="$(printf '%s' "$REAL_MSG_1" | "$PY_BIN" "$LIB" detect --now "$NOW_2A")"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "quota" ] \
  && [ "$(printf '%s' "$out" | jq -r '.resolved')" = "true" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_epoch')" != "null" ] \
  && ok "detect(): quota text + frozen now resolves in one call" \
  || bad "detect quota — got rc=$rc out=$out"

out="$(printf '%s' "totally unrelated text" | "$PY_BIN" "$LIB" detect --now "$NOW_2A")"; rc=$?
[ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "unknown" ] \
  && [ "$(printf '%s' "$out" | jq -r '.resolved')" = "false" ] \
  && ok "detect(): unrelated text classifies unknown, no resolution attempted" \
  || bad "detect unrelated — got rc=$rc out=$out"

echo "== section 4: record =="

REPO="$WORK/repo"
mkdir -p "$REPO"
git -C "$REPO" init -q -b main >/dev/null 2>&1
git -C "$REPO" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git -C "$REPO" checkout -q -b work
printf 'a\n' > "$REPO/a.txt"
git -C "$REPO" add a.txt
git -C "$REPO" -c user.email=t@t -c user.name=t commit -q -m "work commit"
printf 'b\n' > "$REPO/b.txt"  # left uncommitted

HH1="$WORK/.heimdall-home-1"
# shellcheck disable=SC2034  # stdout captured to keep the log quiet
rec_out="$(HEIMDALL_HOME="$HH1" HEIMDALL_QUOTA_NOW_EPOCH="$NOW_2A" "$CLI" record --repo "$REPO" --text "$REAL_MSG_1")"; rc=$?
state1="$REPO/.planning/QUOTA-STOP.json"
[ "$rc" = 0 ] && [ -f "$state1" ] \
  && [ "$(jq -r '.branch' "$state1")" = "work" ] \
  && [ "$(jq -r '.uncommitted_count' "$state1")" = "1" ] \
  && [ "$(jq -r '.commits_ahead_of_main' "$state1")" = "1" ] \
  && [ "$(jq -r '.reset_tz' "$state1")" = "Asia/Calcutta" ] \
  && [ "$(jq -r '.status' "$state1")" = "waiting" ] \
  && [ -s "$HH1/quota-stop.ndjson" ] \
  && ok "record: quota text captures branch/uncommitted/ahead-of-main + audit log" \
  || bad "record quota text — rc=$rc state=$(cat "$state1" 2>/dev/null) hh=$(ls "$HH1" 2>/dev/null)"

# Critical negative-space test: record REFUSES non-quota text and writes
# NOTHING. This is what eliminates the infinite-retry risk on a genuine
# failure — the absence of a file is the safety property, not a message.
REPO2="$WORK/repo2"
mkdir -p "$REPO2"
git -C "$REPO2" init -q -b main >/dev/null 2>&1
git -C "$REPO2" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
rec_out2="$(HEIMDALL_HOME="$WORK/.heimdall-home-2" "$CLI" record --repo "$REPO2" --text "some unrelated tool crashed with a stack trace" 2>&1)"; rc2=$?
state2="$REPO2/.planning/QUOTA-STOP.json"
[ "$rc2" != 0 ] && [ ! -f "$state2" ] \
  && ok "record REFUSES non-quota text: nonzero exit AND no QUOTA-STOP.json written" \
  || bad "record non-quota text should refuse — rc=$rc2 state_exists=$([ -f "$state2" ] && echo yes || echo no) out=$rec_out2"

# record on quota text with a syntactically valid but non-existent timezone:
# classifies quota (both signals present) but resolution fails — state IS
# written (this is a genuine quota stop, just an unresolvable one) with
# resolved=false, and record still exits 0 (there is a real record to act on,
# just not an automatically-computed ready time).
REPO3="$WORK/repo3"
mkdir -p "$REPO3"
git -C "$REPO3" init -q -b main >/dev/null 2>&1
git -C "$REPO3" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
BADTZ_MSG="Agent terminated early due to an API error: You've hit your session limit · resets 5:40pm (Not/ARealZone)"
# shellcheck disable=SC2034  # stdout captured to keep the log quiet
rec_out3="$(HEIMDALL_HOME="$WORK/.heimdall-home-3" "$CLI" record --repo "$REPO3" --text "$BADTZ_MSG" 2>&1)"; rc3=$?
state3="$REPO3/.planning/QUOTA-STOP.json"
[ "$rc3" = 0 ] && [ -f "$state3" ] \
  && [ "$(jq -r '.resolved' "$state3")" = "false" ] \
  && [ "$(jq -r '.status' "$state3")" = "waiting" ] \
  && [ "$(jq -r '.resolve_error' "$state3")" != "null" ] \
  && ok "record: quota+unresolvable-tz still writes a waiting record with resolved=false" \
  || bad "record unresolvable tz — rc=$rc3 state=$(cat "$state3" 2>/dev/null)"

echo "== section 5: status =="

# no record at all
REPO4="$WORK/repo4"
mkdir -p "$REPO4"
git -C "$REPO4" init -q -b main >/dev/null 2>&1
st_out="$("$CLI" status --repo "$REPO4")"; rc=$?
[ "$rc" = 0 ] && printf '%s' "$st_out" | grep -qi "no quota stop" \
  && ok "status: no record -> informational message, exit 0" \
  || bad "status no-record — rc=$rc out=$st_out"

# WAITING: reuse repo1's record (frozen now == the moment of recording, well
# before the resolved reset instant).
st_wait="$(HEIMDALL_QUOTA_NOW_EPOCH="$NOW_2A" "$CLI" status --repo "$REPO")"; rc=$?
[ "$rc" = 0 ] && printf '%s' "$st_wait" | grep -qi "WAITING" \
  && ok "status: before reset time -> WAITING" \
  || bad "status waiting — rc=$rc out=$st_wait"

# READY: build a fresh record whose reset resolves later TODAY (repo5), then
# query status with now frozen just after that reset instant.
REPO5="$WORK/repo5"
mkdir -p "$REPO5"
git -C "$REPO5" init -q -b main >/dev/null 2>&1
git -C "$REPO5" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
HEIMDALL_HOME="$WORK/.heimdall-home-5" HEIMDALL_QUOTA_NOW_EPOCH="$NOW_2A" "$CLI" record --repo "$REPO5" --text "$REAL_MSG_1" >/dev/null 2>&1
RESET_EPOCH_5="$(jq -r '.reset_epoch' "$REPO5/.planning/QUOTA-STOP.json")"
NOW_AFTER_5=$((RESET_EPOCH_5 + 60))
st_ready="$(HEIMDALL_QUOTA_NOW_EPOCH="$NOW_AFTER_5" "$CLI" status --repo "$REPO5")"; rc=$?
[ "$rc" = 0 ] && printf '%s' "$st_ready" | grep -qi "READY" \
  && ok "status: at/after reset time -> READY" \
  || bad "status ready — rc=$rc out=$st_ready"

echo "== section 6: resume-hint (silent-unless-ready contract) =="

hint_waiting="$(HEIMDALL_QUOTA_NOW_EPOCH="$NOW_2A" "$CLI" resume-hint --repo "$REPO")"
[ -z "$hint_waiting" ] \
  && ok "resume-hint: silent while WAITING (no nagging)" \
  || bad "resume-hint should be silent while waiting — got: $hint_waiting"

hint_none="$("$CLI" resume-hint --repo "$REPO4")"
[ -z "$hint_none" ] \
  && ok "resume-hint: silent when no record exists" \
  || bad "resume-hint should be silent with no record — got: $hint_none"

hint_ready="$(HEIMDALL_QUOTA_NOW_EPOCH="$NOW_AFTER_5" "$CLI" resume-hint --repo "$REPO5")"
[ -n "$hint_ready" ] && printf '%s' "$hint_ready" | grep -qi "quota" \
  && ok "resume-hint: speaks up once READY, mentions quota" \
  || bad "resume-hint should speak up when ready — got: $hint_ready"

# The one deliberate exception: an unresolvable reset time is surfaced even
# though its status is technically still "waiting" forever — because silence
# would mean this record is never surfaced by any mechanism again.
hint_unresolved="$("$CLI" resume-hint --repo "$REPO3")"
[ -n "$hint_unresolved" ] && printf '%s' "$hint_unresolved" | grep -qi "manually" \
  && ok "resume-hint: the one exception — speaks up for an unresolvable reset time too" \
  || bad "resume-hint should surface unresolvable case — got: $hint_unresolved"

echo "== section 7: clear =="

cl_out="$("$CLI" clear --repo "$REPO5")"; rc=$?
[ "$rc" = 0 ] && [ "$(jq -r '.status' "$REPO5/.planning/QUOTA-STOP.json")" = "cleared" ] \
  && ok "clear: marks the record cleared" \
  || bad "clear — rc=$rc out=$cl_out"

st_after_clear="$("$CLI" status --repo "$REPO5")"
printf '%s' "$st_after_clear" | grep -qi "no active quota stop" \
  && ok "status after clear: reports no active quota stop" \
  || bad "status after clear — got: $st_after_clear"

hint_after_clear="$(HEIMDALL_QUOTA_NOW_EPOCH="$NOW_AFTER_5" "$CLI" resume-hint --repo "$REPO5")"
[ -z "$hint_after_clear" ] \
  && ok "resume-hint after clear: silent again" \
  || bad "resume-hint after clear should be silent — got: $hint_after_clear"

cl_noop="$("$CLI" clear --repo "$REPO4")"; rc=$?
[ "$rc" = 0 ] \
  && ok "clear on a repo with no record: safe exit-0 no-op" \
  || bad "clear no-op — rc=$rc out=$cl_noop"

echo "== section 8: hooks.json wiring =="

WIRED_CMD="$(jq -r '[.hooks.SessionStart[]?.hooks[]?.command? // empty | select(test("heimdall-quota-resume"))][0] // empty' "$HOOKS" 2>/dev/null)"
if [ -z "$WIRED_CMD" ]; then
  bad "hooks.json SessionStart wires heimdall-quota-resume (not found yet)"
else
  ok "hooks.json SessionStart wires heimdall-quota-resume"

  TMPPROJ="$WORK/wiretest-project"
  mkdir -p "$TMPPROJ"
  git -C "$TMPPROJ" init -q -b main >/dev/null 2>&1
  git -C "$TMPPROJ" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init

  HH_WIRE="$WORK/.heimdall-home-wire"
  HEIMDALL_HOME="$HH_WIRE" HEIMDALL_QUOTA_NOW_EPOCH="$NOW_2A" \
    "$CLI" record --repo "$TMPPROJ" --text "$REAL_MSG_1" >/dev/null 2>&1
  WIRE_RESET_EPOCH="$(jq -r '.reset_epoch' "$TMPPROJ/.planning/QUOTA-STOP.json")"
  WIRE_NOW_AFTER=$((WIRE_RESET_EPOCH + 60))

  wire_out="$(CLAUDE_PLUGIN_ROOT="$ROOT" CLAUDE_PROJECT_DIR="$TMPPROJ" \
              HEIMDALL_HOME="$HH_WIRE" HEIMDALL_QUOTA_NOW_EPOCH="$WIRE_NOW_AFTER" \
              bash -c "$WIRED_CMD" 2>&1)"
  printf '%s' "$wire_out" | grep -qi "quota" \
    && ok "wired SessionStart command, executed verbatim, surfaces the ready hint" \
    || bad "wired command produced no quota hint — got: $wire_out"
fi

echo "== section 9: duration resets (Antigravity / Gemini) =="

AGY_MSG_1="RESOURCE_EXHAUSTED (code 429): Individual quota reached. Please try again later. Resets in 165h37m40s."
AGY_MSG_2="RESOURCE_EXHAUSTED (code 429): You have exhausted your capacity on this model. Resets in 2h44m."
AGY_MSG_3="Your quota will reset after 1h20m5s"
AGY_MSG_ZERO="RESOURCE_EXHAUSTED (code 429): quota reached. Resets in 0s."

out="$(printf '%s' "$AGY_MSG_1" | "$PY_BIN" "$LIB" detect --now "$NOW_2A")"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "quota" ] \
  && [ "$(printf '%s' "$out" | jq -r '.resolved')" = "true" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_local')" = "in 165h37m40s" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_tz')" = "UTC" ] \
  && [ "$(printf '%s' "$out" | jq -r '.rolled_to_tomorrow')" = "false" ] \
  && [ "$(printf '%s' "$out" | jq -r '.resets_in_secs')" = "596260" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_epoch')" = "$((NOW_2A + 596260))" ] \
  && ok "duration reset 165h37m40s classifies quota and resolves epoch" \
  || bad "duration reset 165h37m40s — rc=$rc out=$out"

out="$(printf '%s' "$AGY_MSG_2" | "$PY_BIN" "$LIB" detect --now "$NOW_2A")"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "quota" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_local')" = "in 2h44m" ] \
  && [ "$(printf '%s' "$out" | jq -r '.resets_in_secs')" = "9840" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_epoch')" = "$((NOW_2A + 9840))" ] \
  && ok "duration reset 2h44m classifies quota and resolves epoch" \
  || bad "duration reset 2h44m — rc=$rc out=$out"

out="$(printf '%s' "$AGY_MSG_3" | "$PY_BIN" "$LIB" detect --now "$NOW_2A")"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "quota" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_local')" = "in 1h20m5s" ] \
  && [ "$(printf '%s' "$out" | jq -r '.resets_in_secs')" = "4805" ] \
  && ok "duration reset 'quota will reset after 1h20m5s' classifies quota" \
  || bad "duration reset 1h20m5s — rc=$rc out=$out"

out="$(printf '%s' "$AGY_MSG_ZERO" | "$PY_BIN" "$LIB" detect --now "$NOW_2A")"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "quota" ] \
  && [ "$(printf '%s' "$out" | jq -r '.resets_in_secs')" = "0" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_epoch')" = "$NOW_2A" ] \
  && ok "duration reset 0s classifies quota with resets_in_secs=0" \
  || bad "duration reset 0s — rc=$rc out=$out"

# FALSIFIERS for duration reset: both anchor AND non-empty duration required
out="$(printf '%s' "RESOURCE_EXHAUSTED (code 429): Individual quota reached." | "$PY_BIN" "$LIB" classify)"; rc=$?
[ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "unknown" ] \
  && [ "$(printf '%s' "$out" | jq -r '.anchor_matched')" = "true" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_clause_matched')" = "false" ] \
  && ok "FALSIFIER: agy anchor without duration -> unknown" \
  || bad "FALSIFIER agy anchor-only — rc=$rc out=$out"

out="$(printf '%s' "Background cache sync resets in 2h44m." | "$PY_BIN" "$LIB" classify)"; rc=$?
[ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "unknown" ] \
  && [ "$(printf '%s' "$out" | jq -r '.anchor_matched')" = "false" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_clause_matched')" = "true" ] \
  && ok "FALSIFIER: duration clause without quota anchor -> unknown" \
  || bad "FALSIFIER duration-only — rc=$rc out=$out"

out="$(printf '%s' "RESOURCE_EXHAUSTED: retry after 30 seconds" | "$PY_BIN" "$LIB" classify)"; rc=$?
[ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "unknown" ] \
  && ok "FALSIFIER: generic 'retry after 30 seconds' even with RESOURCE_EXHAUSTED -> unknown" \
  || bad "FALSIFIER retry-after-30s — rc=$rc out=$out"

out="$(printf '%s' "RESOURCE_EXHAUSTED: quota reached. Resets in ." | "$PY_BIN" "$LIB" classify)"; rc=$?
[ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "unknown" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_clause_matched')" = "false" ] \
  && ok "FALSIFIER: empty duration after 'Resets in' -> unknown" \
  || bad "FALSIFIER empty-duration — rc=$rc out=$out"

echo "== section 10: rate-limits fallback =="

RL_FILE="$WORK/rate-limits.json"
RL_RESET=$((NOW_2A + 600))
jq -n --argjson ra "$RL_RESET" --argjson obs "$NOW_2A" \
  '{observed_at:$obs, five_hour:{used_percentage:99.5, resets_at:$ra}}' > "$RL_FILE"

out="$("$PY_BIN" "$LIB" rate-limits --file "$RL_FILE" --now "$NOW_2A")"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "quota" ] \
  && [ "$(printf '%s' "$out" | jq -r '.resolved')" = "true" ] \
  && [ "$(printf '%s' "$out" | jq -r '.reset_epoch')" = "$RL_RESET" ] \
  && ok "rate-limits: five_hour >= 99.0 and resets_at > now -> quota, resolved" \
  || bad "rate-limits valid — rc=$rc out=$out"

RL_LOW="$WORK/rate-limits-low.json"
jq -n --argjson ra "$RL_RESET" --argjson obs "$NOW_2A" \
  '{observed_at:$obs, five_hour:{used_percentage:98.9, resets_at:$ra}}' > "$RL_LOW"
out="$("$PY_BIN" "$LIB" rate-limits --file "$RL_LOW" --now "$NOW_2A")"; rc=$?
[ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "unknown" ] \
  && ok "rate-limits: used_percentage < 99.0 -> unknown" \
  || bad "rate-limits low — rc=$rc out=$out"

out="$("$PY_BIN" "$LIB" rate-limits --file "$RL_FILE" --now "$((RL_RESET + 1))")"; rc=$?
[ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "unknown" ] \
  && ok "rate-limits: expired resets_at <= now -> unknown" \
  || bad "rate-limits expired — rc=$rc out=$out"

REPO_RL="$WORK/repo-rl"
mkdir -p "$REPO_RL"
git -C "$REPO_RL" init -q -b main >/dev/null 2>&1
git -C "$REPO_RL" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
HH_RL="$WORK/.heimdall-home-rl"
rec_rl="$(HEIMDALL_HOME="$HH_RL" HEIMDALL_QUOTA_NOW_EPOCH="$NOW_2A" \
  "$CLI" record --repo "$REPO_RL" --from-rate-limits "$RL_FILE" --session "sess-rl-1" --backend "agy" < /dev/null 2>&1)"; rc=$?
state_rl="$REPO_RL/.planning/QUOTA-STOP.json"
[ "$rc" = 0 ] && [ -f "$state_rl" ] \
  && [ "$(jq -r '.reset_epoch' "$state_rl")" = "$RL_RESET" ] \
  && [ "$(jq -r '.session_id' "$state_rl")" = "sess-rl-1" ] \
  && [ "$(jq -r '.backend' "$state_rl")" = "agy" ] \
  && [ "$(jq -r '.stopped_epoch' "$state_rl")" = "$NOW_2A" ] \
  && ok "record --from-rate-limits writes QUOTA-STOP.json with session_id/backend/stopped_epoch" \
  || bad "record --from-rate-limits — rc=$rc out=$rec_rl state=$(cat "$state_rl" 2>/dev/null)"

echo "== section 11: subagent snapshot, idempotency, quota-waits pointer, claim-wake, clear =="

REPO_AGY="$WORK/repo-agy"
mkdir -p "$REPO_AGY"
git -C "$REPO_AGY" init -q -b main >/dev/null 2>&1
git -C "$REPO_AGY" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git -C "$REPO_AGY" checkout -q -b feat/agy-quota
printf 'work\n' > "$REPO_AGY/work.txt"
git -C "$REPO_AGY" add work.txt
git -C "$REPO_AGY" -c user.email=t@t -c user.name=t commit -q -m "feat work"

HH_AGY="$WORK/.heimdall-home-agy"
mkdir -p "$HH_AGY/agy-subagents"
REPO_AGY_REAL="$("$PY_BIN" -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$REPO_AGY")"
jq -n --arg repo "$REPO_AGY_REAL" '{id:"sub-1", subagent_conversation_id:"conv-sub-1", role:"coder", description:"task 1", session_id:"sess-agy-1", repo:$repo, status:"active"}' > "$HH_AGY/agy-subagents/sub-1.json"
jq -n --arg repo "$REPO_AGY_REAL" '{id:"sub-done", subagent_conversation_id:"conv-sub-done", role:"coder", description:"done", session_id:"sess-agy-1", repo:$repo, status:"completed"}' > "$HH_AGY/agy-subagents/sub-done.json"
jq -n '{id:"sub-other", subagent_conversation_id:"conv-other", role:"coder", description:"other", session_id:"sess-other", repo:"/tmp/nonexistent-other-repo", status:"active"}' > "$HH_AGY/agy-subagents/sub-other.json"

HEIMDALL_HOME="$HH_AGY" HEIMDALL_QUOTA_NOW_EPOCH="$NOW_2A" \
  "$CLI" record --repo "$REPO_AGY" --text "$AGY_MSG_2" --session "sess-agy-1" --backend "agy" >/dev/null 2>&1; rc=$?
state_agy="$REPO_AGY/.planning/QUOTA-STOP.json"
EXPECTED_AGY_RESET=$((NOW_2A + 9840))
ptr_count="$(ls -1 "$HH_AGY/quota-waits"/*.json 2>/dev/null | wc -l | tr -d ' ')"
ptr_file="$(ls -1 "$HH_AGY/quota-waits"/*.json 2>/dev/null | head -1 || true)"
ptr_mode="$("$PY_BIN" -c 'import os,stat,sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$ptr_file" 2>/dev/null || true)"
dir_mode="$("$PY_BIN" -c 'import os,stat,sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$HH_AGY/quota-waits" 2>/dev/null || true)"

[ "$rc" = 0 ] && [ -f "$state_agy" ] \
  && [ "$(jq -r '.session_id' "$state_agy")" = "sess-agy-1" ] \
  && [ "$(jq -r '.backend' "$state_agy")" = "agy" ] \
  && [ "$(jq -r '.stopped_epoch' "$state_agy")" = "$NOW_2A" ] \
  && [ "$(jq -r '.reset_epoch' "$state_agy")" = "$EXPECTED_AGY_RESET" ] \
  && [ "$(jq -r '.subagents | length' "$state_agy")" = "1" ] \
  && [ "$(jq -r '.subagents[0].id' "$state_agy")" = "sub-1" ] \
  && [ "$ptr_count" = "1" ] && [ "$ptr_mode" = "0o600" ] && [ "$dir_mode" = "0o700" ] \
  && ok "record captures matching active agy subagent, session/backend, and 0600 quota-waits pointer in 0700 dir" \
  || bad "record agy subagent/pointer — rc=$rc ptr_count=$ptr_count ptr_mode=$ptr_mode dir_mode=$dir_mode state=$(cat "$state_agy" 2>/dev/null)"

# Idempotency: re-record within 60s of original reset_epoch with a new subagent and different --session
jq -n --arg repo "$REPO_AGY_REAL" '{id:"sub-2", subagent_conversation_id:"conv-sub-2", role:"reviewer", description:"task 2", session_id:"sess-agy-1", repo:$repo, status:"interrupted"}' > "$HH_AGY/agy-subagents/sub-2.json"
NOW_IDEMP=$((NOW_2A + 20))
AGY_MSG_2_DRIFT="RESOURCE_EXHAUSTED (code 429): You have exhausted your capacity on this model. Resets in 2h44m."
HEIMDALL_HOME="$HH_AGY" HEIMDALL_QUOTA_NOW_EPOCH="$NOW_IDEMP" \
  "$CLI" record --repo "$REPO_AGY" --text "$AGY_MSG_2_DRIFT" --session "sess-agy-overwrite" --backend "agy" >/dev/null 2>&1; rc=$?
[ "$rc" = 0 ] \
  && [ "$(jq -r '.session_id' "$state_agy")" = "sess-agy-1" ] \
  && [ "$(jq -r '.stopped_epoch' "$state_agy")" = "$NOW_2A" ] \
  && [ "$(jq -r '.updated_at != null' "$state_agy")" = "true" ] \
  && [ "$(jq -r '.subagents | length' "$state_agy")" = "2" ] \
  && ok "record idempotency preserves original session_id + stopped_epoch, sets updated_at, and merges subagents" \
  || bad "record idempotency — rc=$rc state=$(cat "$state_agy" 2>/dev/null)"

# claim-wake: before reset + grace -> not_ready
cw_early="$(HEIMDALL_HOME="$HH_AGY" "$CLI" claim-wake --repo "$REPO_AGY" --now "$((EXPECTED_AGY_RESET + 5))" --grace 10 --json)"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$cw_early" | jq -r '.should_wake')" = "false" ] \
  && [ "$(printf '%s' "$cw_early" | jq -r '.reason')" = "not_ready" ] \
  && [ "$(jq -r '.status' "$state_agy")" = "waiting" ] \
  && ok "claim-wake before reset+grace returns should_wake=false (not_ready)" \
  || bad "claim-wake early — rc=$rc out=$cw_early"

# claim-wake: max_wait guard
cw_max="$(HEIMDALL_HOME="$HH_AGY" "$CLI" claim-wake --repo "$REPO_AGY" --now "$((EXPECTED_AGY_RESET + 20))" --grace 10 --max-wait 100 --json)"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$cw_max" | jq -r '.should_wake')" = "false" ] \
  && [ "$(printf '%s' "$cw_max" | jq -r '.reason')" = "exceeds_max_wait" ] \
  && [ "$(jq -r '.status' "$state_agy")" = "waiting" ] \
  && ok "claim-wake enforces max-wait guard (exceeds_max_wait)" \
  || bad "claim-wake max-wait — rc=$rc out=$cw_max"

# claim-wake: a STALE record (reset passed longer ago than max-wait: a copy committed to a repo, or one left long ago) is never
# claimed, and stays waiting. The wait itself (9840s) is inside max-wait 10000, so only the staleness bound can refuse it.
cw_stale="$(HEIMDALL_HOME="$HH_AGY" "$CLI" claim-wake --repo "$REPO_AGY" --now "$((EXPECTED_AGY_RESET + 10001))" --grace 10 --max-wait 10000 --json)"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$cw_stale" | jq -r '.should_wake')" = "false" ] \
  && [ "$(printf '%s' "$cw_stale" | jq -r '.reason')" = "stale" ] \
  && [ "$(jq -r '.status' "$state_agy")" = "waiting" ] \
  && ok "claim-wake refuses a stale record (now - reset > max-wait): should_wake=false, reason stale, still waiting" \
  || bad "claim-wake stale — rc=$rc out=$cw_stale"

# ...but AT max-wait past the reset the window is still open (claimed on a copy, so the record the concurrency check needs stays waiting)
REPO_BND="$WORK/repo-bnd"
mkdir -p "$REPO_BND/.planning"
cp "$state_agy" "$REPO_BND/.planning/QUOTA-STOP.json"
cw_bnd="$(HEIMDALL_HOME="$HH_AGY" "$CLI" claim-wake --repo "$REPO_BND" --now "$((EXPECTED_AGY_RESET + 10000))" --grace 10 --max-wait 10000 --json)"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$cw_bnd" | jq -r '.should_wake')" = "true" ] \
  && [ "$(jq -r '.status' "$REPO_BND/.planning/QUOTA-STOP.json")" = "auto_woken" ] \
  && ok "claim-wake still claims at exactly max-wait past the reset (the window closes only after it)" \
  || bad "claim-wake at the last second of the window — rc=$rc out=$cw_bnd"

# claim-wake: atomic concurrency check (two parallel callers -> exactly one wins)
CW_OUT1="$WORK/cw1.json"
CW_OUT2="$WORK/cw2.json"
HEIMDALL_HOME="$HH_AGY" "$CLI" claim-wake --repo "$REPO_AGY" --now "$((EXPECTED_AGY_RESET + 20))" --grace 10 --max-wait 21600 --json > "$CW_OUT1" &
PID1=$!
HEIMDALL_HOME="$HH_AGY" "$CLI" claim-wake --repo "$REPO_AGY" --now "$((EXPECTED_AGY_RESET + 20))" --grace 10 --max-wait 21600 --json > "$CW_OUT2" &
PID2=$!
wait "$PID1" "$PID2"
W1="$(jq -r '.should_wake' "$CW_OUT1" 2>/dev/null)"
W2="$(jq -r '.should_wake' "$CW_OUT2" 2>/dev/null)"
WIN_JSON=""
if [ "$W1" = "true" ] && [ "$W2" = "false" ]; then WIN_JSON="$(cat "$CW_OUT1")"; fi
if [ "$W2" = "true" ] && [ "$W1" = "false" ]; then WIN_JSON="$(cat "$CW_OUT2")"; fi
ptr_after_cw="$(ls -1 "$HH_AGY/quota-waits"/*.json 2>/dev/null | wc -l | tr -d ' ')"

[ -n "$WIN_JSON" ] \
  && [ "$(printf '%s' "$WIN_JSON" | jq -r '.session_id')" = "sess-agy-1" ] \
  && [ "$(printf '%s' "$WIN_JSON" | jq -r '.backend')" = "agy" ] \
  && [ "$(printf '%s' "$WIN_JSON" | jq -r '.subagents | length')" = "2" ] \
  && [ "$(jq -r '.status' "$state_agy")" = "auto_woken" ] \
  && [ "$ptr_after_cw" = "0" ] \
  && ok "claim-wake atomically transitions waiting -> auto_woken once under concurrent calls and removes pointer" \
  || bad "claim-wake atomic — w1=$W1 w2=$W2 ptr=$ptr_after_cw state=$(cat "$state_agy" 2>/dev/null)"

# resume-hint while auto_woken surfaces clearly; silent after clear
hint_aw="$(HEIMDALL_HOME="$HH_AGY" "$CLI" resume-hint --repo "$REPO_AGY")"
[ -n "$hint_aw" ] && printf '%s' "$hint_aw" | grep -qi "auto-woken" \
  && ok "resume-hint surfaces auto_woken state clearly" \
  || bad "resume-hint auto_woken — got: $hint_aw"

HEIMDALL_HOME="$HH_AGY" "$CLI" clear --repo "$REPO_AGY" >/dev/null
hint_aw_after_clear="$(HEIMDALL_HOME="$HH_AGY" "$CLI" resume-hint --repo "$REPO_AGY")"
[ "$(jq -r '.status' "$state_agy")" = "cleared" ] && ! printf '%s' "$hint_aw_after_clear" | grep -qiE "QUOTA (STOP|WINDOW)|auto-woken" \
  && ok "clear marks auto_woken record cleared and suppresses quota resume-hint" \
  || bad "clear after auto_woken — hint=$hint_aw_after_clear"
rm -f "$HH_AGY/agy-subagents/"*.json
hint_aw_cleared="$(HEIMDALL_HOME="$HH_AGY" "$CLI" resume-hint --repo "$REPO_AGY")"
[ -z "$hint_aw_cleared" ] \
  && ok "resume-hint goes completely silent once cleared and interrupted subagents are closed" \
  || bad "resume-hint not silent after clearing subagents — hint=$hint_aw_cleared"

# clear also removes quota-waits pointer on a waiting record
ptr_rl_before="$(ls -1 "$HH_RL/quota-waits"/*.json 2>/dev/null | wc -l | tr -d ' ')"
HEIMDALL_HOME="$HH_RL" "$CLI" clear --repo "$REPO_RL" >/dev/null
ptr_rl_after="$(ls -1 "$HH_RL/quota-waits"/*.json 2>/dev/null | wc -l | tr -d ' ')"
[ "$ptr_rl_before" = "1" ] && [ "$ptr_rl_after" = "0" ] \
  && ok "clear removes quota-waits pointer cleanly" \
  || bad "clear pointer cleanup — before=$ptr_rl_before after=$ptr_rl_after"

echo "== section 12: symlink safety, rate-limits hardening, and non-blocking claim-wake =="

# 12a. detect_rate_limits refuses symlinked file and symlinked parent dir
RL_SYM_TARGET="$WORK/rl-target.json"
jq -n --argjson ra "$RL_RESET" --argjson obs "$NOW_2A" \
  '{observed_at:$obs, five_hour:{used_percentage:99.9, resets_at:$ra}}' > "$RL_SYM_TARGET"
RL_SYM_LINK="$WORK/rl-symlink.json"
ln -s "$RL_SYM_TARGET" "$RL_SYM_LINK"
out="$("$PY_BIN" "$LIB" rate-limits --file "$RL_SYM_LINK" --now "$NOW_2A" 2>"$WORK/rl-sym.err")"; rc=$?
[ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "unknown" ] \
  && ok "detect_rate_limits refuses symlinked rate-limits.json" \
  || bad "detect_rate_limits trusted symlinked file — rc=$rc out=$out"
# A refusal is never silent: one stderr line names the path and the reason.
grep -qF "quota_stop.py: refused $RL_SYM_LINK: symlink_in_path" "$WORK/rl-sym.err" \
  && ok "12a: the refusal is LOGGED on stderr (path and reason), not swallowed" \
  || bad "12a: refusing a symlinked rate-limits.json logged nothing — stderr=$(cat "$WORK/rl-sym.err")"

RL_DIR_TARGET="$WORK/rl-dir-real"
mkdir -p "$RL_DIR_TARGET"
cp "$RL_SYM_TARGET" "$RL_DIR_TARGET/rate-limits.json"
ln -s "$RL_DIR_TARGET" "$WORK/rl-dir-sym"
out="$("$PY_BIN" "$LIB" rate-limits --file "$WORK/rl-dir-sym/rate-limits.json" --now "$NOW_2A" 2>/dev/null)"; rc=$?
[ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "unknown" ] \
  && ok "detect_rate_limits refuses symlinked parent directory" \
  || bad "detect_rate_limits trusted symlinked parent dir — rc=$rc out=$out"

# 12b. quota_stop.py helpers: safe_read_json, safe_write_json, locked_update_json
helper_res="$("$PY_BIN" - "$ROOT/bin/lib" "$WORK" <<'PY'
import json, os, sys
sys.path.insert(0, sys.argv[1])
import quota_stop

work = sys.argv[2]
for fn in ("safe_read_json", "safe_write_json", "locked_update_json"):
    if not hasattr(quota_stop, fn):
        print("MISSING:" + fn)
        sys.exit(0)

d = os.path.join(work, "qs-unit")
os.makedirs(d, exist_ok=True)
real_f = os.path.join(d, "real.json")
with open(real_f, "w") as fh:
    json.dump({"ok": 1}, fh)
sym_f = os.path.join(d, "sym.json")
os.symlink(real_f, sym_f)

obj, err = quota_stop.safe_read_json(sym_f)
assert obj is None and err, f"safe_read_json allowed symlink: {obj} {err}"

big_f = os.path.join(d, "big.json")
with open(big_f, "w") as fh:
    json.dump({"pad": "x" * 2048}, fh)
obj_b, err_b = quota_stop.safe_read_json(big_f, max_bytes=128)
assert obj_b is None and err_b, f"safe_read_json allowed oversize: {err_b}"

write_refused = False
try:
    quota_stop.safe_write_json(sym_f, {"pwn": 1})
except OSError:
    write_refused = True
assert write_refused, "safe_write_json overwrote symlink"
assert json.load(open(real_f)) == {"ok": 1}, "safe_write_json modified symlink target"

sym_lock = os.path.join(d, "sym.lock")
os.symlink(real_f, sym_lock)
lock_refused = False
try:
    quota_stop.locked_update_json(os.path.join(d, "state.json"), sym_lock, lambda cur: ({"x": 1}, True))
except OSError:
    lock_refused = True
assert lock_refused, "locked_update_json followed symlink lock"
assert json.load(open(real_f)) == {"ok": 1}, "locked_update_json modified lock symlink target"
print("OK")
PY
)"
[ "$helper_res" = "OK" ] \
  && ok "quota_stop.py exposes safe_read_json / safe_write_json / locked_update_json and refuses symlinks + oversize" \
  || bad "quota_stop.py helper check failed — got: $helper_res"

# 12c. Symlinked QUOTA-STOP.json refuses record, claim-wake, and clear without touching target
REPO_SYM1="$WORK/repo-sym-file"
mkdir -p "$REPO_SYM1/.planning"
git -C "$REPO_SYM1" init -q -b main >/dev/null 2>&1
git -C "$REPO_SYM1" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
VICTIM1="$WORK/victim-qstop.json"
jq -n --arg repo "$REPO_SYM1" --argjson rst "$((NOW_2A + 100))" --argjson det "$NOW_2A" \
  '{schema:"hmd-quota-stop@1", repo:$repo, resolved:true, reset_epoch:$rst, detected_epoch:$det, stopped_epoch:$det, status:"waiting", sentinel:"keep-me"}' > "$VICTIM1"
ln -s "$VICTIM1" "$REPO_SYM1/.planning/QUOTA-STOP.json"
VICTIM1_BEFORE="$(cat "$VICTIM1")"

HEIMDALL_HOME="$WORK/.hh-sym1" HEIMDALL_QUOTA_NOW_EPOCH="$NOW_2A" "$CLI" record --repo "$REPO_SYM1" --text "$REAL_MSG_2" >/dev/null 2>&1; rc_rec=$?
cw_sym1="$(HEIMDALL_HOME="$WORK/.hh-sym1" "$CLI" claim-wake --repo "$REPO_SYM1" --now "$((NOW_2A + 200))" --grace 10 --json 2>/dev/null)"; rc_cw=$?
HEIMDALL_HOME="$WORK/.hh-sym1" "$CLI" clear --repo "$REPO_SYM1" >/dev/null 2>&1; rc_clr=$?
[ "$rc_rec" != 0 ] && [ "$rc_clr" != 0 ] \
  && [ "$(printf '%s' "$cw_sym1" | jq -r '.should_wake')" = "false" ] \
  && [ -L "$REPO_SYM1/.planning/QUOTA-STOP.json" ] \
  && [ "$(cat "$VICTIM1")" = "$VICTIM1_BEFORE" ] \
  && ok "symlinked QUOTA-STOP.json causes record, claim-wake, and clear to refuse with target untouched" \
  || bad "symlinked QUOTA-STOP.json — rc_rec=$rc_rec rc_cw=$rc_cw cw=$cw_sym1 rc_clr=$rc_clr target=$(cat "$VICTIM1")"

# 12d. Symlinked QUOTA-STOP.lock refuses record, claim-wake, and clear without touching target
REPO_SYM2="$WORK/repo-sym-lock"
mkdir -p "$REPO_SYM2/.planning"
git -C "$REPO_SYM2" init -q -b main >/dev/null 2>&1
git -C "$REPO_SYM2" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
jq -n --arg repo "$REPO_SYM2" --argjson rst "$((NOW_2A + 100))" --argjson det "$NOW_2A" \
  '{schema:"hmd-quota-stop@1", repo:$repo, resolved:true, reset_epoch:$rst, detected_epoch:$det, stopped_epoch:$det, status:"waiting"}' > "$REPO_SYM2/.planning/QUOTA-STOP.json"
VICTIM2="$WORK/victim-lock.txt"
printf 'untouched-lock-target\n' > "$VICTIM2"
ln -s "$VICTIM2" "$REPO_SYM2/.planning/QUOTA-STOP.lock"

HEIMDALL_HOME="$WORK/.hh-sym2" HEIMDALL_QUOTA_NOW_EPOCH="$NOW_2A" "$CLI" record --repo "$REPO_SYM2" --text "$REAL_MSG_2" >/dev/null 2>&1; rc_rec=$?
cw_sym2="$(HEIMDALL_HOME="$WORK/.hh-sym2" "$CLI" claim-wake --repo "$REPO_SYM2" --now "$((NOW_2A + 200))" --grace 10 --json 2>/dev/null)"; rc_cw=$?
HEIMDALL_HOME="$WORK/.hh-sym2" "$CLI" clear --repo "$REPO_SYM2" >/dev/null 2>&1; rc_clr=$?
[ "$rc_rec" != 0 ] && [ "$rc_clr" != 0 ] \
  && [ "$(printf '%s' "$cw_sym2" | jq -r '.should_wake')" = "false" ] \
  && [ "$(jq -r '.status' "$REPO_SYM2/.planning/QUOTA-STOP.json")" = "waiting" ] \
  && [ "$(cat "$VICTIM2")" = "untouched-lock-target" ] \
  && ok "symlinked QUOTA-STOP.lock causes record, claim-wake, and clear to refuse with target untouched" \
  || bad "symlinked QUOTA-STOP.lock — rc_rec=$rc_rec cw=$cw_sym2 rc_clr=$rc_clr status=$(jq -r .status "$REPO_SYM2/.planning/QUOTA-STOP.json") victim=$(cat "$VICTIM2")"

# 12e. Symlinked .planning dir refuses record, claim-wake, and clear without touching target dir
REPO_SYM3="$WORK/repo-sym-dir"
mkdir -p "$REPO_SYM3"
git -C "$REPO_SYM3" init -q -b main >/dev/null 2>&1
git -C "$REPO_SYM3" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
VICTIM_DIR="$WORK/victim-planning"
mkdir -p "$VICTIM_DIR"
jq -n --arg repo "$REPO_SYM3" --argjson rst "$((NOW_2A + 100))" --argjson det "$NOW_2A" \
  '{schema:"hmd-quota-stop@1", repo:$repo, resolved:true, reset_epoch:$rst, detected_epoch:$det, stopped_epoch:$det, status:"waiting"}' > "$VICTIM_DIR/QUOTA-STOP.json"
VICTIM3_BEFORE="$(cat "$VICTIM_DIR/QUOTA-STOP.json")"
ln -s "$VICTIM_DIR" "$REPO_SYM3/.planning"

HEIMDALL_HOME="$WORK/.hh-sym3" HEIMDALL_QUOTA_NOW_EPOCH="$NOW_2A" "$CLI" record --repo "$REPO_SYM3" --text "$REAL_MSG_2" >/dev/null 2>&1; rc_rec=$?
cw_sym3="$(HEIMDALL_HOME="$WORK/.hh-sym3" "$CLI" claim-wake --repo "$REPO_SYM3" --now "$((NOW_2A + 200))" --grace 10 --json 2>/dev/null)"; rc_cw=$?
HEIMDALL_HOME="$WORK/.hh-sym3" "$CLI" clear --repo "$REPO_SYM3" >/dev/null 2>&1; rc_clr=$?
[ "$rc_rec" != 0 ] && [ "$rc_clr" != 0 ] \
  && [ "$(printf '%s' "$cw_sym3" | jq -r '.should_wake')" = "false" ] \
  && [ ! -e "$VICTIM_DIR/QUOTA-STOP.lock" ] \
  && [ "$(cat "$VICTIM_DIR/QUOTA-STOP.json")" = "$VICTIM3_BEFORE" ] \
  && ok "symlinked .planning dir causes record, claim-wake, and clear to refuse with target untouched" \
  || bad "symlinked .planning dir — rc_rec=$rc_rec cw=$cw_sym3 rc_clr=$rc_clr lock_exists=$([ -e "$VICTIM_DIR/QUOTA-STOP.lock" ] && echo yes || echo no)"

# 12f. claim-wake never invokes the watchdog (a blocking one cannot stall it) -- structural, no wall-clock budget.
# Control: `record` DOES honor HMD_WATCHDOG_BIN (FAST_WD leaves a marker), so the BLOCK_WD marker's absence
# after claim-wake is meaningful. BLOCK_WD would block forever if invoked; the generous timeout is only a
# ceiling that turns a regression into a failure instead of a hang.
REPO_SLOW="$WORK/repo-slow-wd"
mkdir -p "$REPO_SLOW"
git -C "$REPO_SLOW" init -q -b main >/dev/null 2>&1
git -C "$REPO_SLOW" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
HH_SLOW="$WORK/.hh-slow"
FAST_MARK="$WORK/fast-wd.invoked"
BLOCK_MARK="$WORK/block-wd.invoked"
FAST_WD="$WORK/fast-wd.sh"
cat > "$FAST_WD" <<EOF
#!/usr/bin/env bash
: > "$FAST_MARK"
exit 0
EOF
chmod +x "$FAST_WD"
BLOCK_WD="$WORK/block-wd.sh"
cat > "$BLOCK_WD" <<EOF
#!/usr/bin/env bash
: > "$BLOCK_MARK"
exec sleep 600
EOF
chmod +x "$BLOCK_WD"

HEIMDALL_HOME="$HH_SLOW" HEIMDALL_QUOTA_NOW_EPOCH="$NOW_2A" HMD_WATCHDOG_BIN="$FAST_WD" \
  "$CLI" record --repo "$REPO_SLOW" --text "$REAL_MSG_2" >/dev/null 2>&1
SLOW_RST="$(jq -r '.reset_epoch' "$REPO_SLOW/.planning/QUOTA-STOP.json")"
cw_slow="$(HEIMDALL_HOME="$HH_SLOW" HMD_WATCHDOG_BIN="$BLOCK_WD" timeout 120 \
  "$CLI" claim-wake --repo "$REPO_SLOW" --now "$((SLOW_RST + 20))" --grace 10 --json 2>/dev/null)"; rc_slow=$?
[ "$rc_slow" = 0 ] && [ "$(printf '%s' "$cw_slow" | jq -r '.should_wake')" = "true" ] \
  && [ "$(jq -r '.status' "$REPO_SLOW/.planning/QUOTA-STOP.json")" = "auto_woken" ] \
  && [ -e "$FAST_MARK" ] && [ ! -e "$BLOCK_MARK" ] \
  && ok "claim-wake completes without ever invoking HMD_WATCHDOG_BIN (record does, so a blocking watchdog cannot stall claim-wake)" \
  || bad "claim-wake invoked or blocked on the watchdog" "rc=$rc_slow fast=$([ -e "$FAST_MARK" ] && echo y || echo n) block=$([ -e "$BLOCK_MARK" ] && echo y || echo n) out=$cw_slow"

# 12g-12i. A repo reached through a SYMLINKED ANCESTOR (~/code -> /mnt/code, /Users -> /data/Users) is an ordinary layout, not an
# attack. The safe-IO layer used to refuse every symlinked ancestor except /tmp, /var and /etc, so `record` lost the quota stop
# (the Stop hook discards its stderr) and auto-continue never armed. The repo root above `.planning` is now resolved with
# realpath ONCE, at the entry of the layer; `.planning` itself and the leaf under it stay no-follow, so 12c/12d/12e keep refusing.
REAL_PARENT="$WORK/real-parent"
LINK_PARENT="$WORK/link-parent"
mkdir -p "$REAL_PARENT"
ln -s "$REAL_PARENT" "$LINK_PARENT"
for r12 in repo-ok repo-sym-planning; do
  mkdir -p "$REAL_PARENT/$r12"
  git -C "$REAL_PARENT/$r12" init -q -b main >/dev/null 2>&1
  git -C "$REAL_PARENT/$r12" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
done

HEIMDALL_HOME="$WORK/.hh-link" HEIMDALL_QUOTA_NOW_EPOCH="$NOW_2A" "$CLI" record --repo "$LINK_PARENT/repo-ok" --text "$REAL_MSG_2" >"$WORK/link-rec.out" 2>"$WORK/link-rec.err"; rc_rec=$?
QS_LINK="$REAL_PARENT/repo-ok/.planning/QUOTA-STOP.json"
[ "$rc_rec" = 0 ] && [ "$(jq -r '.status' "$QS_LINK" 2>/dev/null)" = "waiting" ] \
  && [ "$(jq -r '.reset_epoch' "$QS_LINK")" = "$((NOW_2A + 2400))" ] \
  && ok "12g: record --repo under a symlinked parent directory writes QUOTA-STOP.json (the repo root is resolved with realpath, not refused)" \
  || bad "12g: record under a symlinked ancestor lost the stop — rc=$rc_rec err=$(cat "$WORK/link-rec.err")"

LINK_RST="$(jq -r '.reset_epoch' "$QS_LINK" 2>/dev/null)"
cw_link="$(HEIMDALL_HOME="$WORK/.hh-link" "$CLI" claim-wake --repo "$LINK_PARENT/repo-ok" --now "$((LINK_RST + 20))" --grace 10 --json 2>/dev/null)"; rc_cw=$?
[ "$rc_cw" = 0 ] && [ "$(printf '%s' "$cw_link" | jq -r '.should_wake')" = "true" ] \
  && [ "$(jq -r '.status' "$QS_LINK" 2>/dev/null)" = "auto_woken" ] \
  && ok "12g: claim-wake under a symlinked parent claims the stop under the lock (auto_woken)" \
  || bad "12g: claim-wake under a symlinked ancestor — rc=$rc_cw out=$cw_link status=$(jq -r '.status' "$QS_LINK" 2>/dev/null)"
HEIMDALL_HOME="$WORK/.hh-link" "$CLI" clear --repo "$LINK_PARENT/repo-ok" >/dev/null 2>&1; rc_clr=$?
[ "$rc_clr" = 0 ] && [ "$(jq -r '.status' "$QS_LINK" 2>/dev/null)" = "cleared" ] \
  && ok "12g: clear under a symlinked parent updates the record under the lock (cleared)" \
  || bad "12g: clear under a symlinked ancestor — rc=$rc_clr status=$(jq -r '.status' "$QS_LINK" 2>/dev/null)"

# 12h. The relaxation stops at the repo root: a symlinked .planning below a symlinked root is STILL refused, nothing inside
# it is touched, and the refusal is on stderr.
VICTIM_H="$WORK/victim-planning-h"
mkdir -p "$VICTIM_H"
ln -s "$VICTIM_H" "$REAL_PARENT/repo-sym-planning/.planning"
HEIMDALL_HOME="$WORK/.hh-link2" HEIMDALL_QUOTA_NOW_EPOCH="$NOW_2A" "$CLI" record --repo "$LINK_PARENT/repo-sym-planning" --text "$REAL_MSG_2" >/dev/null 2>"$WORK/link-sym.err"; rc_rec=$?
[ "$rc_rec" != 0 ] && [ ! -e "$VICTIM_H/QUOTA-STOP.json" ] && [ ! -e "$VICTIM_H/QUOTA-STOP.lock" ] \
  && grep -qF "refused unsafe state path: symlink_in_path" "$WORK/link-sym.err" \
  && ok "12h: a symlinked .planning below a symlinked root is STILL refused (never followed), target untouched, refusal logged on stderr" \
  || bad "12h: symlinked .planning under a symlinked root — rc=$rc_rec victim=$(ls "$VICTIM_H") err=$(cat "$WORK/link-sym.err")"

# 12i. The same at the library: read/write work under a symlinked repo root, but only for `<repo>/.planning/<file>`; any other
# path keeps the full ancestor walk, and its refusal is logged.
helper_link="$("$PY_BIN" - "$ROOT/bin/lib" "$WORK" <<'PY'
import io
import json
import os
import sys
from contextlib import redirect_stderr

sys.path.insert(0, sys.argv[1])
import quota_stop

work = sys.argv[2]
real = os.path.join(work, "qs-link-real")
os.makedirs(os.path.join(real, "repo", ".planning"))
link = os.path.join(work, "qs-link")
os.symlink(real, link)

state = os.path.join(link, "repo", ".planning", "QUOTA-STOP.json")
quota_stop.safe_write_json(state, {"ok": 1})
obj, err = quota_stop.safe_read_json(state)
assert err is None and obj == {"ok": 1}, "read/write under a symlinked repo root: %r %r" % (obj, err)

elsewhere = os.path.join(link, "repo", "elsewhere.json")
with open(os.path.join(real, "repo", "elsewhere.json"), "w") as fh:
    json.dump({"x": 1}, fh)
buf = io.StringIO()
with redirect_stderr(buf):
    obj2, err2 = quota_stop.safe_read_json(elsewhere)
assert obj2 is None and err2 == "symlink_in_path", "a symlinked ancestor outside .planning must stay refused: %r %r" % (obj2, err2)
assert "refused" in buf.getvalue() and "symlink_in_path" in buf.getvalue(), "refusal not logged: %r" % buf.getvalue()
print("OK")
PY
)"
[ "$helper_link" = "OK" ] \
  && ok "12i: safe_read_json/safe_write_json accept <symlinked repo>/.planning/<file> and still refuse a symlinked ancestor of any other path (logged)" \
  || bad "12i: symlinked repo root at the library — got: $helper_link"

echo "== section 13: record --transcript trusts the RECORD, never the words in it =="

# The raw `grep` this flag used to run took the last LINE that merely CONTAINED limit words, so a tool output, a
# file's contents, the model's prose or a brief that QUOTES the message passed for hitting the limit (the flaw
# 88471ac4 fixed in hooks/heimdall-429-detect.sh). The rule is now quota_stop.py transcript-scan: only a record
# that is itself an API-failure carrier counts. The shapes are the real ones. agy (measured over 60 transcripts,
# 7511 records): a failed API call is its own step (type ERROR_MESSAGE, source SYSTEM, the message in a top-level
# string `error`); tool output is a GENERIC step with its text in `content`, and a failed tool puts ITS message
# in `error`; the model's words are PLANNER_RESPONSE, briefs SYSTEM_MESSAGE. Claude Code: a genuine stop is an
# assistant record flagged isApiErrorMessage (or a failed task-notification); a tool_result quoting the message
# is a `user` record.
T13="$WORK/t13"
mkdir -p "$T13"
AGY_API_ERR="API error (attempt 2): transport error (ResourceExhausted, HTTP 429): $AGY_MSG_2"
AGY_API_ERR_LATER="API error (attempt 3): transport error (ResourceExhausted, HTTP 429): $AGY_MSG_3"
AGY_API_503="API error (attempt 1): transport error (Unavailable, HTTP 503): No capacity available for model gemini-4-hydro"
AGY_API_NORESET="API error (attempt 2): transport error (ResourceExhausted, HTTP 429): RESOURCE_EXHAUSTED (code 429): Individual quota reached."

agy_step() { # <step_index> <type> <source> <status> <field> <text>: one real-shape agy step
  jq -cn --argjson i "$1" --arg t "$2" --arg s "$3" --arg st "$4" --arg f "$5" --arg x "$6" \
    '{step_index:$i, source:$s, type:$t, status:$st, created_at:"2026-12-04T10:00:00Z"} + {($f):$x}'
}
claude_quote_noise() { # <text>: the two Claude Code records that QUOTE a limit message without hitting one
  jq -cn --arg x "$1" '{type:"user", message:{role:"user", content:[{type:"tool_result", tool_use_id:"toolu_1", content:$x}]}, toolUseResult:{stdout:$x}}'
  jq -cn --arg x "$1" '{type:"assistant", message:{role:"assistant", content:[{type:"text", text:("The log says: " + $x)}]}}'
}
qr_record_transcript() { # <tag> <transcript>: record into a fresh repo; sets REPO_T and RC_T
  REPO_T="$WORK/repo13-$1"
  mkdir -p "$REPO_T"
  git -C "$REPO_T" init -q -b main >/dev/null 2>&1
  git -C "$REPO_T" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
  HEIMDALL_HOME="$WORK/.hh-13-$1" HEIMDALL_QUOTA_NOW_EPOCH="$NOW_2A" \
    "$CLI" record --repo "$REPO_T" --transcript "$2" >"$T13/$1.out" 2>"$T13/$1.err"; RC_T=$?
}

# 13a. Nothing but QUOTING: a tool output, a failed tool's own error, the model's prose, a brief, a typed turn
# and the Claude shapes. Not one is the API failing.
TR_QUOTED="$T13/quoted.jsonl"
{
  agy_step 1 USER_INPUT USER_EXPLICIT DONE content "read the quota doc and tell me what it says"
  agy_step 2 GENERIC MODEL DONE content "$AGY_API_ERR"
  agy_step 3 GENERIC MODEL ERROR error "$AGY_API_ERR"
  agy_step 4 PLANNER_RESPONSE MODEL DONE content "The doc says: $AGY_API_ERR"
  agy_step 5 SYSTEM_MESSAGE SYSTEM_SDK DONE content "The subagent coder-1 encountered an error and has either stopped or failed to start execution: $AGY_API_ERR"
  claude_quote_noise "$REAL_MSG_3"
} > "$TR_QUOTED"

# Armed trap: the OLD behaviour (the grep this flag ran) takes a quoting line off this very fixture and its text
# classifies as a quota stop, so a green result below is the record check refusing it, not a fixture that was
# never limit-shaped.
LEGACY_RE='hit your [a-zA-Z0-9 -]{0,24}limit|RESOURCE_EXHAUSTED|quota reached|exhausted your capacity|quota will reset'
legacy_line="$(grep -E "$LEGACY_RE" "$TR_QUOTED" | tail -1)"
printf '%s' "$legacy_line" | "$PY_BIN" "$LIB" classify >/dev/null; rc_armed=$?
[ -n "$legacy_line" ] && [ "$rc_armed" = 0 ] \
  && ok "armed trap: the legacy grep takes a quoting line off the 13a fixture and its text classifies quota" \
  || bad "armed trap: 13a fixture is not limit-shaped (rc=$rc_armed line=$legacy_line)"

qr_record_transcript 13a "$TR_QUOTED"
[ "$RC_T" != 0 ] && [ ! -e "$REPO_T/.planning/QUOTA-STOP.json" ] && grep -q "refusing to record" "$T13/13a.err" \
  && ok "13a: record --transcript REFUSES a transcript whose limit text sits only in tool output, a failed tool's error, prose, a brief and quoted Claude records" \
  || bad "13a: a quoted limit message was recorded as a stop — rc=$RC_T state=$(cat "$REPO_T/.planning/QUOTA-STOP.json" 2>/dev/null) err=$(cat "$T13/13a.err")"

# 13b. A genuine agy ERROR_MESSAGE still records; its OWN text is what is classified (not the raw JSON line),
# and a LATER step quoting a different limit does not displace it.
TR_AGY_GENUINE="$T13/agy-genuine.jsonl"
{
  cat "$TR_QUOTED"
  agy_step 6 ERROR_MESSAGE SYSTEM DONE error "$AGY_API_ERR"
  agy_step 7 GENERIC MODEL DONE content "$AGY_MSG_1"
} > "$TR_AGY_GENUINE"
qr_record_transcript 13b "$TR_AGY_GENUINE"
QS13B="$REPO_T/.planning/QUOTA-STOP.json"
[ "$RC_T" = 0 ] && [ "$(jq -r '.status' "$QS13B" 2>/dev/null)" = "waiting" ] \
  && [ "$(jq -r '.resolved' "$QS13B")" = "true" ] \
  && [ "$(jq -r '.reset_epoch' "$QS13B")" = "$((NOW_2A + 9840))" ] \
  && [ "$(jq -r '.raw_text' "$QS13B")" = "$AGY_API_ERR" ] \
  && ok "13b: a genuine agy ERROR_MESSAGE records from its own error text (reset +2h44m), not from a later step quoting another limit" \
  || bad "13b: genuine agy ERROR_MESSAGE — rc=$RC_T state=$(cat "$QS13B" 2>/dev/null) err=$(cat "$T13/13b.err")"

# 13c. Several genuine errors: the NEWEST one wins.
TR_LATEST="$T13/latest.jsonl"
{
  agy_step 1 ERROR_MESSAGE SYSTEM DONE error "$AGY_API_ERR"
  agy_step 2 PLANNER_RESPONSE MODEL DONE content "retrying"
  agy_step 3 ERROR_MESSAGE SYSTEM DONE error "$AGY_API_ERR_LATER"
} > "$TR_LATEST"
qr_record_transcript 13c "$TR_LATEST"
QS13C="$REPO_T/.planning/QUOTA-STOP.json"
[ "$RC_T" = 0 ] && [ "$(jq -r '.reset_epoch' "$QS13C" 2>/dev/null)" = "$((NOW_2A + 4805))" ] \
  && ok "13c: with several genuine agy errors the newest one is recorded (reset +1h20m5s)" \
  || bad "13c: newest genuine error not recorded — rc=$RC_T state=$(cat "$QS13C" 2>/dev/null)"

# 13d. Claude Code shapes: an isApiErrorMessage assistant record, and a failed task-notification (its <summary>,
# never its <result>), each behind a transcript full of quoting records.
TR_CLAUDE_API="$T13/claude-api.jsonl"
{
  claude_quote_noise "$REAL_MSG_3"
  jq -cn --arg x "$REAL_MSG_2" '{type:"assistant", isApiErrorMessage:true, error:"rate_limit", apiErrorStatus:429, message:{role:"assistant", content:[{type:"text", text:$x}]}}'
} > "$TR_CLAUDE_API"
qr_record_transcript 13d-api "$TR_CLAUDE_API"
QS13D="$REPO_T/.planning/QUOTA-STOP.json"
[ "$RC_T" = 0 ] && [ "$(jq -r '.raw_text' "$QS13D" 2>/dev/null)" = "$REAL_MSG_2" ] \
  && [ "$(jq -r '.reset_epoch' "$QS13D")" = "$(epoch_for 2026 1 15 17 40 Asia/Calcutta)" ] \
  && ok "13d: a Claude isApiErrorMessage assistant record records from its message text" \
  || bad "13d: isApiErrorMessage record — rc=$RC_T state=$(cat "$QS13D" 2>/dev/null) err=$(cat "$T13/13d-api.err")"

TR_CLAUDE_TASK="$T13/claude-task.jsonl"
{
  claude_quote_noise "$REAL_MSG_3"
  jq -cn --arg x "$REAL_MSG_2" '{type:"queue-operation", operation:"enqueue", content:("<task-notification>\n<task-id>a1</task-id>\n<status>failed</status>\n<summary>" + $x + "</summary>\n<result>You have not hit your usage limit yet. It resets 1pm (Asia/Calcutta)</result>\n</task-notification>")}'
} > "$TR_CLAUDE_TASK"
qr_record_transcript 13d-task "$TR_CLAUDE_TASK"
QS13DT="$REPO_T/.planning/QUOTA-STOP.json"
[ "$RC_T" = 0 ] && [ "$(jq -r '.raw_text' "$QS13DT" 2>/dev/null)" = "$REAL_MSG_2" ] \
  && ok "13d: a failed task-notification records from its <summary>, never its <result>" \
  || bad "13d: failed task-notification — rc=$RC_T state=$(cat "$QS13DT" 2>/dev/null) err=$(cat "$T13/13d-task.err")"

# 13e. A genuine error that is NOT a quota stop (HTTP 503), and a genuine 429 with no reset clause, still refuse:
# the record gate adds to the classifier, it does not replace it.
TR_503="$T13/503.jsonl"
agy_step 1 ERROR_MESSAGE SYSTEM DONE error "$AGY_API_503" > "$TR_503"
qr_record_transcript 13e-503 "$TR_503"
rc_503="$RC_T"; state_503="$REPO_T/.planning/QUOTA-STOP.json"
TR_NORESET="$T13/noreset.jsonl"
agy_step 1 ERROR_MESSAGE SYSTEM DONE error "$AGY_API_NORESET" > "$TR_NORESET"
qr_record_transcript 13e-noreset "$TR_NORESET"
[ "$rc_503" != 0 ] && [ ! -e "$state_503" ] && [ "$RC_T" != 0 ] && [ ! -e "$REPO_T/.planning/QUOTA-STOP.json" ] \
  && ok "13e: a genuine non-quota error (HTTP 503) and a genuine 429 without a reset clause both still REFUSE" \
  || bad "13e: genuine-but-not-quota transcripts — rc_503=$rc_503 rc_noreset=$RC_T"

# 13f. The shared check at the CLI, record by record (what heimdall-agy-hook's Stop scan reuses): transcript-scan
# on a whole file, transcript-record on one line, each with its falsifier.
out="$("$PY_BIN" "$LIB" transcript-scan --file "$TR_QUOTED")"; rc=$?
[ "$rc" = 1 ] && [ -z "$out" ] \
  && ok "13f: transcript-scan on a file that only quotes the limit -> exit 1, nothing printed" \
  || bad "13f: transcript-scan on quoting-only file — rc=$rc out=$out"

out="$("$PY_BIN" "$LIB" transcript-scan --file "$TR_AGY_GENUINE")"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.genuine')" = "true" ] \
  && [ "$(printf '%s' "$out" | jq -r '.source')" = "agy-error" ] \
  && [ "$(printf '%s' "$out" | jq -r '.class')" = "quota" ] \
  && [ "$(printf '%s' "$out" | jq -r '.text')" = "$AGY_API_ERR" ] \
  && ok "13f: transcript-scan returns the newest genuine quota record (source agy-error, its own text)" \
  || bad "13f: transcript-scan on a genuine transcript — rc=$rc out=$out"

out="$("$PY_BIN" "$LIB" transcript-scan --file "$T13/does-not-exist.jsonl" 2>/dev/null)"; rc=$?
[ "$rc" = 1 ] && [ -z "$out" ] \
  && ok "13f: transcript-scan on an unreadable file -> exit 1, nothing printed (fails closed)" \
  || bad "13f: transcript-scan on a missing file — rc=$rc out=$out"

REC_AGY_ERR="$(agy_step 9 ERROR_MESSAGE SYSTEM DONE error "$AGY_API_ERR")"
out="$(printf '%s' "$REC_AGY_ERR" | "$PY_BIN" "$LIB" transcript-record)"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.source')" = "agy-error" ] \
  && [ "$(printf '%s' "$out" | jq -r '.text')" = "$AGY_API_ERR" ] \
  && ok "13f: transcript-record on an agy ERROR_MESSAGE step -> exit 0, source agy-error, the error text" \
  || bad "13f: transcript-record on ERROR_MESSAGE — rc=$rc out=$out"

for case_spec in \
  "GENERIC tool output|$(agy_step 9 GENERIC MODEL DONE content "$AGY_API_ERR")" \
  "GENERIC failed tool (its own string error)|$(agy_step 9 GENERIC MODEL ERROR error "$AGY_API_ERR")" \
  "PLANNER_RESPONSE prose|$(agy_step 9 PLANNER_RESPONSE MODEL DONE content "$AGY_API_ERR")" \
  "ERROR_MESSAGE whose text sits in content, not error|$(agy_step 9 ERROR_MESSAGE SYSTEM DONE content "$AGY_API_ERR")" \
  "ERROR_MESSAGE with an empty error|$(agy_step 9 ERROR_MESSAGE SYSTEM DONE error "")" \
  "object error that is neither 429 nor RESOURCE_EXHAUSTED|$(jq -cn --arg x "$AGY_MSG_2" '{created_at:"2026-12-04T10:00:00Z", error:{code:500, status:"INTERNAL", message:$x}}')"; do
  out="$(printf '%s' "${case_spec#*|}" | "$PY_BIN" "$LIB" transcript-record)"; rc=$?
  [ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.genuine')" = "false" ] && [ "$(printf '%s' "$out" | jq -r '.text')" = "" ] \
    && ok "13f FALSIFIER: ${case_spec%%|*} is not a stop record -> exit 1, genuine=false, no text" \
    || bad "13f FALSIFIER: ${case_spec%%|*} passed for a stop — rc=$rc out=$out"
done

REC_OBJ_ERR="$(jq -cn '{created_at:"2026-12-04T10:00:00Z", error:{code:429, status:"RESOURCE_EXHAUSTED", message:"You have exhausted your capacity on this model. Resets in 1h30m"}}')"
out="$(printf '%s' "$REC_OBJ_ERR" | "$PY_BIN" "$LIB" transcript-record)"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.source')" = "agy-error" ] \
  && [ "$(printf '%s' "$out" | jq -r '.text')" = "429 RESOURCE_EXHAUSTED You have exhausted your capacity on this model. Resets in 1h30m" ] \
  && ok "13f: transcript-record on a top-level error OBJECT (code 429 / RESOURCE_EXHAUSTED) -> exit 0, source agy-error" \
  || bad "13f: transcript-record on the object-error shape — rc=$rc out=$out"

echo "== section 14: Tier 1 reads RECORDS (transcript-stop), a recovered 429 is no stop, an error OBJECT needs its record type, rate-limits needs provenance =="

# transcript-stop is what hooks/heimdall-429-detect.sh Tier 1 asks: the newest FRESH rate-limit stop record of the primary
# transcript that nothing recovered from. Every fixture shape is the real one (Claude Code 2.1.x: a synthetic assistant record
# flagged isApiErrorMessage, a later assistant turn carries a real message.model; agy: ERROR_MESSAGE then PLANNER_RESPONSE).
T14="$WORK/t14"
mkdir -p "$T14"
E14="$(epoch_for 2026 12 4 10 0 UTC)"
NOW14=$((E14 + 10))
T14_0="2026-12-04T10:00:00Z"
T14_1="2026-12-04T10:00:05Z"
T14_2="2026-12-04T10:00:08Z"

c14_err() { # <ts> [agent]: a genuine Claude Code 429 record; [agent] makes it an inline subagent's (sidechain) record
  jq -cn --arg ts "$1" --arg a "${2:-}" --arg x "$REAL_MSG_2" \
    '{type:"assistant", timestamp:$ts, isSidechain:($a != ""), error:"rate_limit", apiErrorStatus:429, isApiErrorMessage:true, message:{model:"<synthetic>", role:"assistant", content:[{type:"text", text:$x}]}} + (if $a != "" then {agentId:$a} else {} end)'
}
c14_turn() { # <ts> [agent] [model]: an assistant turn ([model] "" = none); [agent] makes it an inline subagent's
  jq -cn --arg ts "$1" --arg a "${2:-}" --arg m "${3-claude-sonnet-5-5}" \
    '{type:"assistant", timestamp:$ts, isSidechain:($a != ""), message:({role:"assistant", content:[{type:"text", text:"carrying on"}]} + (if $m != "" then {model:$m} else {} end))} + (if $a != "" then {agentId:$a} else {} end)'
}
a14_err() { # <ts> <text>: an agy ERROR_MESSAGE step
  jq -cn --arg ts "$1" --arg x "$2" '{step_index:1, source:"SYSTEM", type:"ERROR_MESSAGE", status:"DONE", created_at:$ts, error:$x}'
}
a14_plan() { # <ts>: an agy PLANNER_RESPONSE step (the model answered)
  jq -cn --arg ts "$1" '{step_index:2, source:"MODEL", type:"PLANNER_RESPONSE", status:"DONE", created_at:$ts, content:"carrying on"}'
}
ts14() { # <file> [window]: transcript-stop at the pinned instant; sets OUT14 and RC14
  OUT14="$("$PY_BIN" "$LIB" transcript-stop --file "$1" --window "${2:-300}" --now "$NOW14" 2>/dev/null)"; RC14=$?
}
t14_stop() { # <label> <file>: the transcript ends in a stop
  ts14 "$2"
  [ "$RC14" = 0 ] && [ "$(printf '%s' "$OUT14" | jq -r '.genuine')" = "true" ] \
    && ok "14: $1 -> a stop (exit 0)" \
    || bad "14: $1 should be a stop — rc=$RC14 out=$OUT14"
}
t14_none() { # <label> <file> [window]: the transcript does NOT end in a stop
  ts14 "$2" "${3:-300}"
  [ "$RC14" = 1 ] && [ -z "$OUT14" ] \
    && ok "14: $1 -> not a stop (exit 1, nothing printed)" \
    || bad "14: $1 should NOT be a stop — rc=$RC14 out=$OUT14"
}

c14_err "$T14_0" > "$T14/stop.jsonl"
ts14 "$T14/stop.jsonl"
[ "$RC14" = 0 ] && [ "$(printf '%s' "$OUT14" | jq -r '.source')" = "api-error" ] \
  && [ "$(printf '%s' "$OUT14" | jq -r '.text')" = "$REAL_MSG_2" ] \
  && [ "$(printf '%s' "$OUT14" | jq -r '.class')" = "quota" ] \
  && [ "$(printf '%s' "$OUT14" | jq -r '.ts')" = "$T14_0" ] \
  && ok "14a: transcript-stop returns a fresh, unrecovered Claude 429 record: source api-error, its own message text, its timestamp" \
  || bad "14a: transcript-stop on a fresh 429 — rc=$RC14 out=$OUT14"

{ c14_err "$T14_0"; c14_turn "$T14_1"; } > "$T14/recovered.jsonl"
t14_none "14b: a real assistant turn of the SAME thread after the 429 (the session recovered)" "$T14/recovered.jsonl"

# 14c. FALSIFIERS of 14b: none of these is evidence that THIS thread went on working, so the 429 stays a stop.
{ c14_err "$T14_0"; c14_turn "$T14_1" agent-other; } > "$T14/other-thread.jsonl"
t14_stop "14c: a turn of ANOTHER thread (an inline subagent's sidechain record) after the 429 does not recover it" "$T14/other-thread.jsonl"
{ c14_err "$T14_0"; c14_turn "$T14_1" "" "<synthetic>"; } > "$T14/synthetic.jsonl"
t14_stop "14c: a <synthetic> assistant record after the 429 does not recover it" "$T14/synthetic.jsonl"
{ c14_err "$T14_0"; c14_turn "$T14_1" "" ""; } > "$T14/no-model.jsonl"
t14_stop "14c: an assistant record with no message.model after the 429 does not recover it" "$T14/no-model.jsonl"
{ c14_err "$T14_0"; jq -cn --arg ts "$T14_1" '{type:"user", timestamp:$ts, message:{role:"user", content:"carry on"}}'; } > "$T14/user-turn.jsonl"
t14_stop "14c: a user turn after the 429 does not recover it" "$T14/user-turn.jsonl"

# 14d. The NEWEST unrecovered stop wins; a subagent's death is recovered only by that same agent.
{ c14_err "$T14_0"; c14_turn "$T14_1"; c14_err "$T14_2"; } > "$T14/second.jsonl"
ts14 "$T14/second.jsonl"
[ "$RC14" = 0 ] && [ "$(printf '%s' "$OUT14" | jq -r '.ts')" = "$T14_2" ] \
  && ok "14d: a 429 AFTER the recovery is a stop again (the newest unrecovered record wins)" \
  || bad "14d: second 429 after a recovery — rc=$RC14 out=$OUT14"
{ c14_err "$T14_0" agent-a; c14_turn "$T14_1" agent-a; } > "$T14/sub-recovered.jsonl"
t14_none "14d: a subagent's 429 followed by a real turn of the SAME subagent" "$T14/sub-recovered.jsonl"
{ c14_err "$T14_0" agent-a; c14_turn "$T14_1"; } > "$T14/sub-dead.jsonl"
t14_stop "14d: a subagent's 429 followed only by a MAIN-thread turn (the subagent died)" "$T14/sub-dead.jsonl"

# 14e. Freshness and shape: the window bounds the age both ways, and only the rate-limit triple counts.
c14_err "2026-12-04T09:00:00Z" > "$T14/stale.jsonl"
t14_none "14e: a 429 older than the window" "$T14/stale.jsonl"
c14_err "2026-12-04T11:00:00Z" > "$T14/future.jsonl"
t14_none "14e: a 429 dated in the future" "$T14/future.jsonl"
jq -cn --arg ts "$T14_0" '{type:"assistant", timestamp:$ts, isApiErrorMessage:true, error:"server_error", apiErrorStatus:529, message:{model:"<synthetic>", role:"assistant", content:[{type:"text", text:"Overloaded"}]}}' > "$T14/529.jsonl"
t14_none "14e: a genuine API-error record that is a 529, not a rate limit" "$T14/529.jsonl"
c14_err "$T14_0" | jq -c 'del(.timestamp)' > "$T14/no-ts.jsonl"
t14_none "14e: a 429 record with no timestamp at all" "$T14/no-ts.jsonl"
c14_err "$T14_0" | jq -c --argjson ms "$((E14 * 1000))" '.timestamp = $ms' > "$T14/ms.jsonl"
t14_stop "14e: a 429 whose timestamp is epoch MILLISECONDS" "$T14/ms.jsonl"

# 14f. agy: the model answering after an ERROR_MESSAGE is a recovery (67 of 77 real agy errors were followed by one);
# a failed tool's own error, a website's status code and a 503 are no stop.
{ a14_err "$T14_0" "$AGY_API_ERR"; a14_plan "$T14_1"; } > "$T14/agy-recovered.jsonl"
t14_none "14f: an agy ERROR_MESSAGE followed by a PLANNER_RESPONSE" "$T14/agy-recovered.jsonl"
{ a14_plan "$T14_0"; a14_err "$T14_1" "$AGY_API_ERR"; } > "$T14/agy-stop.jsonl"
ts14 "$T14/agy-stop.jsonl"
[ "$RC14" = 0 ] && [ "$(printf '%s' "$OUT14" | jq -r '.source')" = "agy-error" ] && [ "$(printf '%s' "$OUT14" | jq -r '.text')" = "$AGY_API_ERR" ] \
  && ok "14f: a PLANNER_RESPONSE BEFORE the ERROR_MESSAGE is no recovery: the error is the stop (source agy-error, its own text)" \
  || bad "14f: agy ERROR_MESSAGE last — rc=$RC14 out=$OUT14"
a14_err "$T14_0" "$AGY_API_503" > "$T14/agy-503.jsonl"
t14_none "14f: an agy ERROR_MESSAGE that is an HTTP 503 (no capacity), not a rate limit" "$T14/agy-503.jsonl"
jq -cn --arg ts "$T14_0" '{type:"GENERIC", source:"MODEL", status:"ERROR", created_at:$ts, error:"fetch https://example.com failed: HTTP 429 Too Many Requests (quota reached)"}' > "$T14/generic-string.jsonl"
t14_none "14f: a GENERIC tool step whose own string error mentions 429 / quota reached" "$T14/generic-string.jsonl"
jq -cn --arg ts "$T14_0" '{type:"GENERIC", source:"MODEL", status:"DONE", created_at:$ts, statusCode:429, content:"a website said 429"}' > "$T14/generic-status.jsonl"
t14_none "14f: a GENERIC step carrying statusCode 429" "$T14/generic-status.jsonl"

# 14g. A failed task-notification is Tier 3's record (the orchestrator's prose scan), not Tier 1's.
jq -cn --arg ts "$T14_0" --arg x "$REAL_MSG_2" '{type:"queue-operation", operation:"enqueue", timestamp:$ts, content:("<task-notification>\n<task-id>a1</task-id>\n<status>failed</status>\n<summary>" + $x + "</summary>\n<result>r</result>\n</task-notification>")}' > "$T14/notification.jsonl"
t14_none "14g: a failed task-notification (Tier 3 owns it, so its reason and tier order stay)" "$T14/notification.jsonl"

# 14h. A cut-off first line (a tail read) is skipped; stdin works like --file (what the hook pipes).
{ printf 'partial {"type":"assistant","isApiErr\n'; c14_err "$T14_0"; } > "$T14/cut-off.jsonl"
t14_stop "14h: a transcript tail whose first line is cut off" "$T14/cut-off.jsonl"
out="$(c14_err "$T14_0" | "$PY_BIN" "$LIB" transcript-stop --window 300 --now "$NOW14")"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.text')" = "$REAL_MSG_2" ] \
  && ok "14h: transcript-stop reads the transcript from stdin when no --file is given" \
  || bad "14h: transcript-stop on stdin — rc=$rc out=$out"

# 14i. An error OBJECT (code 429 / RESOURCE_EXHAUSTED) is a stop record only on an untyped record or an ERROR_MESSAGE step: a
# GENERIC tool step hitting a WEBSITE's 429 is not the agent's quota (the old branch accepted ANY record type).
GEN_OBJ="$(jq -cn --arg ts "$T14_0" '{type:"GENERIC", source:"MODEL", status:"ERROR", created_at:$ts, error:{code:429, status:"RESOURCE_EXHAUSTED", message:"the website you fetched answered 429 Too Many Requests"}}')"
out="$(printf '%s' "$GEN_OBJ" | "$PY_BIN" "$LIB" transcript-record)"; rc=$?
[ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.genuine')" = "false" ] && [ "$(printf '%s' "$out" | jq -r '.text')" = "" ] \
  && ok "14i FALSIFIER: a GENERIC step with an error OBJECT carrying code 429 is not a stop record" \
  || bad "14i FALSIFIER: a tool step's error object passed for a stop — rc=$rc out=$out"
TYPED_OBJ="$(jq -cn --arg ts "$T14_0" '{type:"ERROR_MESSAGE", source:"SYSTEM", status:"DONE", created_at:$ts, error:{code:429, status:"RESOURCE_EXHAUSTED", message:"You have exhausted your capacity on this model. Resets in 1h30m"}}')"
out="$(printf '%s' "$TYPED_OBJ" | "$PY_BIN" "$LIB" transcript-record)"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.source')" = "agy-error" ] \
  && ok "14i: an ERROR_MESSAGE step with an error OBJECT (429 / RESOURCE_EXHAUSTED) is still a stop record" \
  || bad "14i: typed ERROR_MESSAGE with an error object — rc=$rc out=$out"

# 14j. rate-limits.json is the account-wide Claude statusline snapshot: it may enrich a stop of ITS OWN backend only. Claude
# accepts an unstamped file (the statusline's legacy shape) but never one stamped for another backend; agy needs its own
# stamp (an unstamped file is the Claude snapshot). Every top-level `source`/`backend` member must name the backend.
rl14() { # <name> <extra-json>: the section-10 snapshot (99.5% used, resets +600s) plus extra top-level members
  jq -n --argjson ra "$RL_RESET" --argjson obs "$NOW_2A" --argjson x "$2" \
    '{observed_at:$obs, five_hour:{used_percentage:99.5, resets_at:$ra}} + $x' > "$T14/rl-$1.json"
}
rl14_check() { # <label> <name> <backend> <want-exit>
  local out rc
  out="$("$PY_BIN" "$LIB" rate-limits --file "$T14/rl-$2.json" --now "$NOW_2A" --backend "$3" 2>/dev/null)"; rc=$?
  [ "$rc" = "$4" ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "$([ "$4" = 0 ] && echo quota || echo unknown)" ] \
    && ok "14j: $1 (--backend $3) -> exit $4" \
    || bad "14j: $1 (--backend $3) wanted exit $4 — rc=$rc out=$out"
}
rl14 unstamped '{}'
rl14 agy '{"source":"agy"}'
rl14 claude '{"source":"claude","backend":"claude"}'
rl14 disagree '{"source":"agy","backend":"claude"}'
rl14 spaced '{"source":" AGY "}'
rl14_check "an unstamped snapshot" unstamped claude 0
rl14_check "an unstamped snapshot is the Claude one, never agy's" unstamped agy 1
rl14_check "a snapshot stamped agy" agy agy 0
rl14_check "a snapshot stamped agy is not Claude's" agy claude 1
rl14_check "a snapshot stamped claude" claude claude 0
rl14_check "a snapshot stamped claude is not agy's" claude agy 1
rl14_check "stamps that disagree (every one must name the backend)" disagree agy 1
rl14_check "stamps that disagree" disagree claude 1
rl14_check "a stamp compared after strip and lower-casing" spaced agy 0
# The hook names the Claude backend `claude` (its fallback) or `claude-code` (HMD_BACKEND, the product's name): one backend.
rl14 cc '{"source":"claude-code"}'
rl14_check "an unstamped snapshot under the product's own backend name" unstamped claude-code 0
rl14_check "a snapshot stamped claude is claude-code's" claude claude-code 0
rl14_check "a snapshot stamped claude-code is Claude's" cc claude 0
rl14_check "a snapshot stamped agy is not claude-code's" agy claude-code 1
rl14_check "a snapshot stamped claude-code is not agy's" cc agy 1
out="$("$PY_BIN" "$LIB" rate-limits --file "$T14/rl-agy.json" --now "$NOW_2A" 2>/dev/null)"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.class')" = "quota" ] \
  && ok "14j: without --backend the snapshot is read as before (record --from-rate-limits keeps working)" \
  || bad "14j: rate-limits without --backend changed — rc=$rc out=$out"

# 14k. --by-text (the hook's Tier 3a): an API-error record that lacks the structural triple (the older message-only shape) is
# judged by what its own text says, under the SAME recovery rule; without the flag it is no stop.
c14_text_only() { # <ts>: an API-error record that carries only the message
  jq -cn --arg ts "$1" --arg x "$REAL_MSG_2" '{type:"assistant", timestamp:$ts, isApiErrorMessage:true, message:{role:"assistant", content:[{type:"text", text:$x}]}}'
}
ts14_text() { # <file>: transcript-stop --by-text at the pinned instant; sets OUT14 and RC14
  OUT14="$("$PY_BIN" "$LIB" transcript-stop --by-text --file "$1" --window 300 --now "$NOW14" 2>/dev/null)"; RC14=$?
}
c14_text_only "$T14_0" > "$T14/text-only.jsonl"
ts14_text "$T14/text-only.jsonl"
[ "$RC14" = 0 ] && [ "$(printf '%s' "$OUT14" | jq -r '.source')" = "api-error" ] && [ "$(printf '%s' "$OUT14" | jq -r '.text')" = "$REAL_MSG_2" ] \
  && ok "14k: --by-text takes an API-error record with no structural triple when its own text is a usage-limit message" \
  || bad "14k: --by-text on a message-only API-error record — rc=$RC14 out=$OUT14"
t14_none "14k FALSIFIER: without --by-text the same message-only record is no stop (the structural triple is missing)" "$T14/text-only.jsonl"
{ c14_text_only "$T14_0"; c14_turn "$T14_1"; } > "$T14/text-only-recovered.jsonl"
ts14_text "$T14/text-only-recovered.jsonl"
[ "$RC14" = 1 ] && [ -z "$OUT14" ] \
  && ok "14k: --by-text honours the recovery rule: a message-only record a later same-thread turn answered is no stop" \
  || bad "14k: --by-text ignored a later real turn — rc=$RC14 out=$OUT14"
jq -cn --arg ts "$T14_0" --arg x "$REAL_MSG_2" '{type:"user", timestamp:$ts, message:{role:"user", content:[{type:"tool_result", tool_use_id:"t1", content:$x}]}}' > "$T14/text-quoted.jsonl"
ts14_text "$T14/text-quoted.jsonl"
[ "$RC14" = 1 ] && [ -z "$OUT14" ] \
  && ok "14k FALSIFIER: --by-text still needs a stop RECORD: a tool_result quoting the message is no stop" \
  || bad "14k: --by-text took a quoting tool_result — rc=$RC14 out=$OUT14"

echo "== section 15: the recorded stop never rides along in a commit (.git/info/exclude) =="

# A client repo commits its .planning/. QUOTA-STOP.json and its .lock are one operator session's runtime state: record keeps both out
# of every blanket `git add` through the repo's LOCAL exclude (never the committed .gitignore). Idempotent, and fail-open.
Q14_HOME="$WORK/.heimdall-home-q14"
q14_repo() { # <dir>: a one-commit repo that commits its .planning/ the way a client repo does
  mkdir -p "$1/.planning"
  git -C "$1" init -q -b main >/dev/null 2>&1
  printf 'plan\n' > "$1/.planning/STATE.md"
  git -C "$1" add .planning/STATE.md
  git -C "$1" -c user.email=t@t -c user.name=t commit -q -m init
}
q14_record() { # <repo>
  HEIMDALL_HOME="$Q14_HOME" HEIMDALL_QUOTA_NOW_EPOCH="$NOW_2A" "$CLI" record --repo "$1" --text "$REAL_MSG_1" >/dev/null 2>&1
}
Q14_JSON='**/.planning/QUOTA-STOP.json'
Q14_LOCK='**/.planning/QUOTA-STOP.lock'

Q14A="$WORK/repo-q14a"
q14_repo "$Q14A"
q14_record "$Q14A"; rc=$?
git -C "$Q14A" add -A
[ "$rc" = 0 ] && [ -f "$Q14A/.planning/QUOTA-STOP.json" ] \
  && git -C "$Q14A" check-ignore -q .planning/QUOTA-STOP.json \
  && git -C "$Q14A" check-ignore -q .planning/QUOTA-STOP.lock \
  && ! git -C "$Q14A" diff --cached --name-only | grep -q 'QUOTA-STOP' \
  && [ ! -e "$Q14A/.gitignore" ] \
  && ok "15a: record excludes QUOTA-STOP.json and QUOTA-STOP.lock locally: git add -A stages neither, the committed .gitignore is never created" \
  || bad "15a: the recorded stop is not kept out of commits — rc=$rc exclude=$(cat "$Q14A/.git/info/exclude" 2>/dev/null) staged=$(git -C "$Q14A" diff --cached --name-only | tr '\n' ' ')"

# A refused record (text that is no quota stop) records nothing, so it adds nothing to the exclude either.
Q14R="$WORK/repo-q14r"
q14_repo "$Q14R"
HEIMDALL_HOME="$Q14_HOME" "$CLI" record --repo "$Q14R" --text "some unrelated tool crashed with a stack trace" >/dev/null 2>&1; rc=$?
[ "$rc" != 0 ] && ! grep -q 'QUOTA-STOP' "$Q14R/.git/info/exclude" 2>/dev/null \
  && ok "15b: a refused record (not a quota stop) leaves the exclude alone" \
  || bad "15b: a refused record touched the exclude — rc=$rc exclude=$(cat "$Q14R/.git/info/exclude" 2>/dev/null)"

# Idempotent, and an operator's own exclude lines survive: a last line with no trailing newline stays a line of its own.
Q14I="$WORK/repo-q14i"
q14_repo "$Q14I"
mkdir -p "$Q14I/.git/info"
printf '# mine\nsecret.env' > "$Q14I/.git/info/exclude"
q14_record "$Q14I"; q14_record "$Q14I"
[ "$(grep -cxF "$Q14_JSON" "$Q14I/.git/info/exclude")" = 1 ] && [ "$(grep -cxF "$Q14_LOCK" "$Q14I/.git/info/exclude")" = 1 ] \
  && grep -qxF '# mine' "$Q14I/.git/info/exclude" && grep -qxF 'secret.env' "$Q14I/.git/info/exclude" \
  && ok "15c: recording twice adds each line once, and an operator's own exclude lines (even one with no trailing newline) stay intact" \
  || bad "15c: exclude not idempotent or clobbered — $(cat "$Q14I/.git/info/exclude" 2>/dev/null)"

# A linked worktree (its .git is a FILE; info/exclude lives in the main repo's git dir, shared by every worktree). The main repo has
# never recorded a stop itself, so only a record made IN the worktree can have put the lines there.
Q14M="$WORK/repo-q14m"
Q14W="$WORK/wt-q14"
q14_repo "$Q14M"
git -C "$Q14M" worktree add -q -b wt-q14 "$Q14W" >/dev/null 2>&1
q14_record "$Q14W"; rc=$?
[ "$rc" = 0 ] && [ -f "$Q14W/.planning/QUOTA-STOP.json" ] \
  && grep -qxF "$Q14_JSON" "$Q14M/.git/info/exclude" \
  && git -C "$Q14W" check-ignore -q .planning/QUOTA-STOP.json \
  && git -C "$Q14W" check-ignore -q .planning/QUOTA-STOP.lock \
  && ok "15d: recording in a linked worktree excludes through the shared git dir" \
  || bad "15d: linked worktree not excluded — rc=$rc exclude=$(cat "$Q14M/.git/info/exclude" 2>/dev/null)"

# Fail-open: a directory that is no git repo still records; an exclude that is a LINK is never written through.
Q14P="$WORK/plain-q14"
mkdir -p "$Q14P"
q14_record "$Q14P"; rc=$?
[ "$rc" = 0 ] && [ "$(jq -r '.status' "$Q14P/.planning/QUOTA-STOP.json" 2>/dev/null)" = "waiting" ] \
  && ok "15e: record in a directory that is no git repo still records (the exclude is best-effort)" \
  || bad "15e: record failed without a git repo — rc=$rc"
Q14L="$WORK/repo-q14l"
q14_repo "$Q14L"
mkdir -p "$Q14L/.git/info"
printf 'victim\n' > "$WORK/q14-victim"
rm -f "$Q14L/.git/info/exclude"
ln -s "$WORK/q14-victim" "$Q14L/.git/info/exclude"
q14_record "$Q14L"; rc=$?
[ "$rc" = 0 ] && [ -f "$Q14L/.planning/QUOTA-STOP.json" ] && [ "$(cat "$WORK/q14-victim")" = "victim" ] \
  && ok "15f: an exclude that is a symlink is never written through, and the stop is still recorded" \
  || bad "15f: record followed the exclude link or failed — rc=$rc victim=$(cat "$WORK/q14-victim")"

echo "== section 16: claim-wake policy: max-wait 0 is no wait, a git-tracked record is untrusted, an unresolved stop wakes only as a bounded probe =="
# Three rules every autonomous waker (bin/heimdall-agy-sidecar, bin/heimdall-inbox-wake) gets through this one atomic claim:
#   max-wait    the bound of the wake window [reset + grace, reset + max-wait]. 0 (or less) is "no wait", never "unbounded", and a number
#               that is not one is refused, never read as no bound.
#   tracked     a QUOTA-STOP.json git tracks is the repository's text, not a session's: it never wakes anything (the index is left alone),
#               and when git cannot say, it is not trusted either. A directory that is no git work tree has nothing committed to distrust.
#   unresolved  a stop that names no reset is woken only when the caller opts in (--unresolved-backoff / --unresolved-attempts): once the
#               back-off after the stop has passed and the stop is not stale, at most N times per episode. The count lives outside the
#               record (a failed probe is recorded as a NEW stop, which replaces the whole file), so it survives that; a count it cannot
#               read is a refusal, never a fresh start.
Q16_NOW=1796170000
Q16_HH="$WORK/.hh-q16"
q16_repo() { # <dir>: a one-commit git repo with a .planning/
  mkdir -p "$1/.planning"
  git -C "$1" init -q -b main >/dev/null 2>&1
  git -C "$1" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
}
q16_stop() { # <dir> <resolved true|false> [stopped epoch]: a waiting agy stop; a resolved one resets 600s after the stop, an unresolved one names no reset
  local at="${3:-$Q16_NOW}"
  jq -n --arg repo "$1" --argjson at "$at" --argjson res "$2" \
    '{schema:"hmd-quota-stop@1", repo:$repo, backend:"agy", session_id:"sess-q16", status:"waiting", stopped_epoch:$at, detected_epoch:$at,
      resolved:$res, reset_epoch:(if $res then $at + 600 else null end)}' > "$1/.planning/QUOTA-STOP.json"
}
q16_claim() { # <dir> <now epoch> [claim-wake args...]: the claim-wake JSON, grace 10
  local dir="$1" now="$2"; shift 2
  HEIMDALL_HOME="$Q16_HH" "$CLI" claim-wake --repo "$dir" --now "$now" --grace 10 --json "$@" 2>/dev/null
}
q16_status() { jq -r '.status' "$1/.planning/QUOTA-STOP.json" 2>/dev/null; }

# 16a. max-wait: 0, a negative and junk are refused; the same record is claimed under a real bound.
Q16A="$WORK/repo-q16a"; q16_repo "$Q16A"; q16_stop "$Q16A" true
for mw in 0 -5 abc; do
  out="$(q16_claim "$Q16A" "$((Q16_NOW + 700))" --max-wait "$mw")"
  [ "$(printf '%s' "$out" | jq -r '.should_wake')" = "false" ] && [ "$(q16_status "$Q16A")" = "waiting" ] \
    && ok "16a: claim-wake --max-wait $mw wakes nothing (0 is no wait, never unbounded; junk is no bound either) and the record stays waiting" \
    || bad "16a: --max-wait $mw did not refuse — out=$out status=$(q16_status "$Q16A")"
done
out="$(q16_claim "$Q16A" "$((Q16_NOW + 90000))" --max-wait 0)"
[ "$(printf '%s' "$out" | jq -r '.reason')" = "no_wait" ] \
  && ok "16a: --max-wait 0 refuses with the reason no_wait, however long ago the reset passed (the old reading was: unbounded, wake)" \
  || bad "16a: --max-wait 0 long after the reset — out=$out"
out="$(q16_claim "$Q16A" "$((Q16_NOW + 700))" --max-wait 21600)"
[ "$(printf '%s' "$out" | jq -r '.should_wake')" = "true" ] && [ "$(q16_status "$Q16A")" = "auto_woken" ] \
  && ok "16a: ...while that very record is claimed under --max-wait 21600 (so the refusals above are the max-wait rule and nothing else)" \
  || bad "16a: control claim under a real bound failed — out=$out status=$(q16_status "$Q16A")"

# 16b. tracked: a record git tracks never wakes (the index is left as it is); neither does one git cannot vouch for.
Q16B="$WORK/repo-q16b"; q16_repo "$Q16B"; q16_stop "$Q16B" true
git -C "$Q16B" add -f .planning/QUOTA-STOP.json
git -C "$Q16B" -c user.email=t@t -c user.name=t commit -q -m "oops: the stop got committed"
out="$(q16_claim "$Q16B" "$((Q16_NOW + 700))")"
[ "$(printf '%s' "$out" | jq -r '.should_wake')" = "false" ] && [ "$(printf '%s' "$out" | jq -r '.reason')" = "tracked" ] \
  && [ "$(q16_status "$Q16B")" = "waiting" ] \
  && ok "16b: claim-wake never wakes from a record git tracks (reason tracked), and leaves the record waiting" \
  || bad "16b: a tracked record was claimed or not refused as tracked — out=$out status=$(q16_status "$Q16B")"
git -C "$Q16B" ls-files --error-unmatch .planning/QUOTA-STOP.json >/dev/null 2>&1 \
  && ok "16b: ...and the repository's own index is untouched (no git rm --cached in the user's repo)" \
  || bad "16b: the tracked record left the index"
Q16B2="$WORK/repo-q16b2"; q16_repo "$Q16B2"
printf 'x\n' > "$Q16B2/.planning/Quota-Stop.json"
git -C "$Q16B2" add -f .planning/Quota-Stop.json
git -C "$Q16B2" -c user.email=t@t -c user.name=t commit -q -m "tracked under another spelling"
q16_stop "$Q16B2" true
out="$(q16_claim "$Q16B2" "$((Q16_NOW + 700))")"
[ "$(printf '%s' "$out" | jq -r '.reason')" = "tracked" ] \
  && ok "16b: a record whose name git tracks only under another letter case is tracked too (a case-folding file system opens the same file)" \
  || bad "16b: the other spelling slipped past the tracked check — out=$out"
Q16FG="$WORK/q16-fakegit"; mkdir -p "$Q16FG"
printf '#!/bin/sh\necho "fatal: boom" >&2\nexit 128\n' > "$Q16FG/git"; chmod +x "$Q16FG/git"
Q16B3="$WORK/repo-q16b3"; q16_repo "$Q16B3"; q16_stop "$Q16B3" true
out="$(export PATH="$Q16FG:$PATH"; q16_claim "$Q16B3" "$((Q16_NOW + 700))")"
[ "$(printf '%s' "$out" | jq -r '.should_wake')" = "false" ] && [ "$(q16_status "$Q16B3")" = "waiting" ] \
  && ok "16b: when git errors the record is not trusted (fail closed): no wake" \
  || bad "16b: a git error did not fail closed — out=$out status=$(q16_status "$Q16B3")"
out="$(q16_claim "$Q16B3" "$((Q16_NOW + 700))")"
[ "$(printf '%s' "$out" | jq -r '.should_wake')" = "true" ] \
  && ok "16b: ...and the same untracked record is claimed with a working git (the refusals above are the tracked rule)" \
  || bad "16b: control claim of an untracked record failed — out=$out"
Q16B4="$WORK/plain-q16b4"; mkdir -p "$Q16B4/.planning"; q16_stop "$Q16B4" true
out="$(q16_claim "$Q16B4" "$((Q16_NOW + 700))")"
[ "$(printf '%s' "$out" | jq -r '.should_wake')" = "true" ] \
  && ok "16b: a record in a directory that is no git work tree cannot be tracked, and is claimed as before" \
  || bad "16b: a record outside any git work tree was refused — out=$out"

# 16c. unresolved: the caller's opt-in, the back-off, the staleness bound, the cap that outlives a re-record, the episode, the off switch.
Q16U="$WORK/repo-q16u"; q16_repo "$Q16U"; q16_stop "$Q16U" false
PROBE=(--unresolved-backoff 1800 --unresolved-attempts 3)
out="$(q16_claim "$Q16U" "$((Q16_NOW + 1800))")"
[ "$(printf '%s' "$out" | jq -r '.reason')" = "unresolved" ] && [ "$(q16_status "$Q16U")" = "waiting" ] \
  && ok "16c: a caller that did not opt in still never claims an unresolved stop (reason unresolved)" \
  || bad "16c: an unresolved stop was claimed without an opt-in — out=$out"
out="$(q16_claim "$Q16U" "$((Q16_NOW + 1799))" "${PROBE[@]}")"
[ "$(printf '%s' "$out" | jq -r '.should_wake')" = "false" ] && [ "$(printf '%s' "$out" | jq -r '.reason')" = "not_ready" ] \
  && ok "16c: an unresolved stop is not woken before the back-off after the stop (not_ready)" \
  || bad "16c: woken before the back-off — out=$out"
out="$(q16_claim "$Q16U" "$((Q16_NOW + 1800))" "${PROBE[@]}")"
[ "$(printf '%s' "$out" | jq -r '.should_wake')" = "true" ] && [ "$(printf '%s' "$out" | jq -r '.unresolved')" = "true" ] \
  && [ "$(printf '%s' "$out" | jq -r '.attempt')" = "1" ] && [ "$(q16_status "$Q16U")" = "auto_woken" ] \
  && ok "16c: once the back-off has passed the stop is claimed as probe 1 (auto_woken)" \
  || bad "16c: the first probe was not claimed — out=$out status=$(q16_status "$Q16U")"
Q16_T=$((Q16_NOW + 1800))
for n in 2 3 4; do
  # the probe failed, so the hook records a NEW unresolved stop: it replaces the whole record, and the count must survive that
  q16_stop "$Q16U" false "$((Q16_T + 10))"
  Q16_T=$((Q16_T + 10 + 1800))
  out="$(q16_claim "$Q16U" "$Q16_T" "${PROBE[@]}")"
  if [ "$n" -lt 4 ]; then
    [ "$(printf '%s' "$out" | jq -r '.should_wake')" = "true" ] && [ "$(printf '%s' "$out" | jq -r '.attempt')" = "$n" ] \
      && ok "16c: probe $n of 3 is claimed after a re-recorded stop (the count outlives the record)" \
      || bad "16c: probe $n was not claimed — out=$out"
  else
    [ "$(printf '%s' "$out" | jq -r '.should_wake')" = "false" ] && [ "$(printf '%s' "$out" | jq -r '.reason')" = "attempts_exhausted" ] \
      && [ "$(q16_status "$Q16U")" = "waiting" ] \
      && ok "16c: the 4th probe is refused (attempts_exhausted): a stop that keeps failing is left for a human, the record stays waiting" \
      || bad "16c: the cap did not hold — out=$out status=$(q16_status "$Q16U")"
  fi
done
q16_stop "$Q16U" false "$((Q16_T + 24000))"
out="$(q16_claim "$Q16U" "$((Q16_T + 24000 + 1800))" "${PROBE[@]}")"
[ "$(printf '%s' "$out" | jq -r '.should_wake')" = "true" ] && [ "$(printf '%s' "$out" | jq -r '.attempt')" = "1" ] \
  && ok "16c: a stop long after the last probe (past max-wait + back-off) starts a new episode with a fresh count" \
  || bad "16c: the count never expired — out=$out"
Q16S="$WORK/repo-q16s"; q16_repo "$Q16S"; q16_stop "$Q16S" false
out="$(q16_claim "$Q16S" "$((Q16_NOW + 21601))" "${PROBE[@]}")"
[ "$(printf '%s' "$out" | jq -r '.reason')" = "stale" ] && [ "$(q16_status "$Q16S")" = "waiting" ] \
  && ok "16c: an unresolved stop older than max-wait is stale and never woken" \
  || bad "16c: a stale unresolved stop was not refused as stale — out=$out"
out="$(q16_claim "$Q16S" "$((Q16_NOW + 21600))" "${PROBE[@]}")"
[ "$(printf '%s' "$out" | jq -r '.should_wake')" = "true" ] \
  && ok "16c: ...but at exactly max-wait past the stop the window is still open (it closes only after it)" \
  || bad "16c: the last second of the unresolved window was refused — out=$out"
Q16Z="$WORK/repo-q16z"; q16_repo "$Q16Z"; q16_stop "$Q16Z" false
out="$(q16_claim "$Q16Z" "$((Q16_NOW + 1800))" --unresolved-backoff 1800 --unresolved-attempts 0)"
[ "$(printf '%s' "$out" | jq -r '.reason')" = "unresolved" ] \
  && ok "16c: --unresolved-attempts 0 is the off switch (the old rule: an unresolved stop is never woken)" \
  || bad "16c: attempts 0 still woke an unresolved stop — out=$out"
Q16_HH="$WORK/.hh-q16t"
for tamper in garbage symlink; do
  Q16K="$WORK/repo-q16k-$tamper"; q16_repo "$Q16K"; q16_stop "$Q16K" false
  out="$(q16_claim "$Q16K" "$((Q16_NOW + 1800))" "${PROBE[@]}")"
  LEDGER="$(ls "$Q16_HH"/quota-unresolved/*.json 2>/dev/null | head -1)"
  rm -f "$LEDGER"
  if [ "$tamper" = garbage ]; then printf 'not json' > "$LEDGER"; else printf '{"attempts":0,"last_epoch":0}' > "$WORK/q16-ledger-target"; ln -s "$WORK/q16-ledger-target" "$LEDGER"; fi
  q16_stop "$Q16K" false "$((Q16_NOW + 10))"
  out="$(q16_claim "$Q16K" "$((Q16_NOW + 10 + 1800))" "${PROBE[@]}")"
  [ "$(printf '%s' "$out" | jq -r '.should_wake')" = "false" ] && [ "$(q16_status "$Q16K")" = "waiting" ] \
    && ok "16c: a count that cannot be read ($tamper) is a refusal, never a fresh start" \
    || bad "16c: a tampered count ($tamper) reset the cap — out=$out"
  rm -rf "$Q16_HH"
done

echo
echo "quota-resume.test.sh: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
