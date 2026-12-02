#!/usr/bin/env bash
# test/quota-auto-continue.test.sh — hermetic end-to-end integration test for
# Layer 2 quota auto-continue:
#   heimdall-inbox-wake (asyncRewake / tmux) -> QUOTA-STOP.json ("auto_woken")
#   -> heimdall-inbox-deliver prompt -> heimdall-agent-resume reinitiate-plan
#   -> QUOTA-STOP.json ("resumed") + additionalContext delivered ONCE.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
WAKE="$REPO/bin/heimdall-inbox-wake"
DELIVER="$REPO/bin/heimdall-inbox-deliver"
RESUME="$REPO/bin/heimdall-agent-resume"

PASS=0; FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

command -v jq >/dev/null 2>&1 || { echo "FATAL: jq required"; exit 1; }
for b in "$WAKE" "$DELIVER" "$RESUME"; do
  [ -x "$b" ] || { echo "FATAL: $b missing or not executable"; exit 1; }
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hmd-quota-ac.XXXXXX")"
TMPS=""
cleanup() { for p in $TMPS; do kill "$p" 2>/dev/null || true; done; rm -rf "$WORK"; }
trap cleanup EXIT

export CLAUDE_CODE_ENTRYPOINT=cli
unset HMD_AGENT_TYPE HMD_JUDGMENT HMD_INBOX_WAKE TMUX TMUX_PANE
export HMD_INBOX_WAKE_POLL_S=0.1

D="$WORK/repo"
HMD_HOME="$WORK/hmdhome"
mkdir -p "$D/.planning" "$D/.heimdall/ui/wake" "$HMD_HOME/agy-subagents" "$WORK/sessions"
chmod 700 "$D/.heimdall/ui" "$D/.heimdall/ui/wake"
git -C "$D" init -q -b main >/dev/null 2>&1
git -C "$D" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git -C "$D" checkout -q -b feat/quota-e2e >/dev/null 2>&1

sleep 300 & CP=$!; TMPS="$TMPS $CP"
printf '{"pid":%s,"status":"idle"}' "$CP" > "$WORK/sessions/$CP.json"
printf '{"pid":%s,"tty":"/nonexistent-tty","tmux_pane":"","tmux_socket":""}' "$CP" > "$D/.heimdall/ui/wake/$CP.json"
chmod 600 "$D/.heimdall/ui/wake/$CP.json"

D_REAL="$(cd "$D" && pwd -P)"
jq -n --arg repo "$D_REAL" \
  '{id:"agy-e2e-1", subagent_conversation_id:"99999999-aaaa-bbbb-cccc-dddddddddddd",
    role:"coder", description:"Finish quota auto-continue", prompt:"Resume work", repo:$repo, status:"interrupted_quota"}' \
  > "$HMD_HOME/agy-subagents/agy-e2e-1.json"

# 1. deliver prompt produces ZERO bytes when QUOTA-STOP.json is absent or waiting
OUT_ABSENT="$(printf '{"session_id":"s1","cwd":"%s"}' "$D" | HEIMDALL_HOME="$HMD_HOME" "$DELIVER" prompt --repo "$D" 2>/dev/null)"
[ -z "$OUT_ABSENT" ] \
  && ok "deliver prompt emits zero bytes when QUOTA-STOP.json is absent" \
  || bad "deliver prompt emitted output on absent QUOTA-STOP.json: $OUT_ABSENT"

NOW=2000000000
jq -n --arg repo "$D" --argjson det "$((NOW - 100))" --argjson rst "$NOW" \
  '{schema:"hmd-quota-stop@1", repo:$repo, branch:"feat/quota-e2e", head_sha:"0123456",
    detected_epoch:$det, resolved:true, reset_epoch:$rst, reset_local:"5pm", reset_tz:"UTC",
    commits_ahead_of_main:1, uncommitted_count:0, uncommitted_files:[],
    status:"waiting"}' > "$D/.planning/QUOTA-STOP.json"

OUT_WAITING="$(printf '{"session_id":"s1","cwd":"%s"}' "$D" | HEIMDALL_HOME="$HMD_HOME" "$DELIVER" prompt --repo "$D" 2>/dev/null)"
[ -z "$OUT_WAITING" ] \
  && ok "deliver prompt emits zero bytes while QUOTA-STOP.json status is waiting" \
  || bad "deliver prompt fired prematurely on waiting status: $OUT_WAITING"

# 2. Concurrent watchers race at reset_epoch + grace -> exactly ONE wakes (exit 2)
R1_OUT="$WORK/w1.out"; R2_OUT="$WORK/w2.out"
( HEIMDALL_HOME="$HMD_HOME" HEIMDALL_QUOTA_NOW_EPOCH="$((NOW + 15))" HMD_QUOTA_WAKE_GRACE_S=10 HMD_CLAUDE_SESSIONS_DIR="$WORK/sessions" HMD_INBOX_WAKE_MAX_S=2 "$WAKE" watch --repo "$D" --pid "$CP" >"$R1_OUT" 2>&1; echo $? > "$WORK/w1.rc" ) &
P1=$!
sleep 300 & CP2=$!; TMPS="$TMPS $CP2"
printf '{"pid":%s,"status":"idle"}' "$CP2" > "$WORK/sessions/$CP2.json"
printf '{"pid":%s,"tty":"/nonexistent-tty","tmux_pane":"","tmux_socket":""}' "$CP2" > "$D/.heimdall/ui/wake/$CP2.json"
chmod 600 "$D/.heimdall/ui/wake/$CP2.json"
( HEIMDALL_HOME="$HMD_HOME" HEIMDALL_QUOTA_NOW_EPOCH="$((NOW + 15))" HMD_QUOTA_WAKE_GRACE_S=10 HMD_CLAUDE_SESSIONS_DIR="$WORK/sessions" HMD_INBOX_WAKE_MAX_S=2 "$WAKE" watch --repo "$D" --pid "$CP2" >"$R2_OUT" 2>&1; echo $? > "$WORK/w2.rc" ) &
P2=$!
wait "$P1" 2>/dev/null; wait "$P2" 2>/dev/null
RC1="$(cat "$WORK/w1.rc")"; RC2="$(cat "$WORK/w2.rc")"
if { [ "$RC1" = "2" ] && [ "$RC2" = "0" ]; } || { [ "$RC1" = "0" ] && [ "$RC2" = "2" ]; }; then
  ok "concurrent watchers race -> exactly ONE wakes (rc1=$RC1 rc2=$RC2)"
else
  bad "concurrent watchers both woke or neither woke (rc1=$RC1 rc2=$RC2)"
fi
[ "$(jq -r .status "$D/.planning/QUOTA-STOP.json")" = "auto_woken" ] \
  && ok "QUOTA-STOP.json transitioned to auto_woken" \
  || bad "expected auto_woken, got $(jq -r .status "$D/.planning/QUOTA-STOP.json")"

# 3. deliver prompt consumes auto_woken ONCE, injects re-initiation plan, flips status -> resumed
OUT_DELIVER="$(printf '{"session_id":"s1","cwd":"%s","prompt":"continue"}' "$D" | HEIMDALL_HOME="$HMD_HOME" "$DELIVER" prompt --repo "$D" 2>/dev/null)"
CTX="$(printf '%s' "$OUT_DELIVER" | jq -r '.hookSpecificOutput.additionalContext // ""' 2>/dev/null)"
printf '%s' "$CTX" | grep -q "feat/quota-e2e" \
  && printf '%s' "$CTX" | grep -q "99999999-aaaa-bbbb-cccc-dddddddddddd" \
  && [ "$(jq -r .status "$D/.planning/QUOTA-STOP.json")" = "resumed" ] \
  && [ "$(jq -r '.resumed_at // ""' "$D/.planning/QUOTA-STOP.json")" != "" ] \
  && ok "deliver prompt injects continuation context + agy conversation ID and transitions auto_woken -> resumed" \
  || bad "deliver prompt failed: status=$(jq -r .status "$D/.planning/QUOTA-STOP.json") out=$OUT_DELIVER"

# 4. Subsequent prompt emits ZERO bytes (consumed once)
OUT_SECOND="$(printf '{"session_id":"s1","cwd":"%s","prompt":"next"}' "$D" | HEIMDALL_HOME="$HMD_HOME" "$DELIVER" prompt --repo "$D" 2>/dev/null)"
[ -z "$OUT_SECOND" ] \
  && ok "deliver prompt does not re-inject after status=resumed" \
  || bad "deliver prompt re-injected on resumed status: $OUT_SECOND"

# 5. Symlinked QUOTA-STOP.json is never trusted by deliver prompt
mv "$D/.planning/QUOTA-STOP.json" "$WORK/real-qstop.json"
jq '.status = "auto_woken"' "$WORK/real-qstop.json" > "$WORK/real-qstop2.json"
ln -s "$WORK/real-qstop2.json" "$D/.planning/QUOTA-STOP.json"
OUT_SYM="$(printf '{"session_id":"s1","cwd":"%s"}' "$D" | HEIMDALL_HOME="$HMD_HOME" "$DELIVER" prompt --repo "$D" 2>/dev/null)"
[ -z "$OUT_SYM" ] && [ "$(jq -r .status "$WORK/real-qstop2.json")" = "auto_woken" ] \
  && ok "deliver prompt ignores symlinked QUOTA-STOP.json and leaves target untouched" \
  || bad "deliver prompt trusted symlink: $OUT_SYM"

echo ""
echo "quota-auto-continue.test.sh: $PASS passed, $FAIL failed."
[ "$FAIL" -eq 0 ] || exit 1
