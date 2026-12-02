#!/usr/bin/env bash
# test/agy-quota-continue.test.sh — hermetic tests for Layer 3:
#   1. agy-subagents persistence across quota errors + Stop (TTL 21600s, preserved past 900s, worktree preserved)
#   2. heimdall-agy-hook Stop recording QUOTA-STOP.json on agy RESOURCE_EXHAUSTED + exhausted rate-limits.json
#   3. heimdall-agy-hook PreInvocation injecting re-initiation plan on auto_woken -> resumed
#   4. heimdall-agy-sidecar daemon --once claiming wait & invoking HMD_AGY_BIN --conversation <sid> -p ...
#   5. hmd-claude-retry / hmd-exec --backend agy + session-fork --wait-on-limit & session-fork resume
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
BIN="$REPO/bin"

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf "  \033[32mPASS\033[0m %s\n" "$1"; }
bad() { FAIL=$((FAIL + 1)); printf "  \033[31mFAIL\033[0m %s\n" "$1"; [ -n "${2:-}" ] && printf "        %s\n" "$2" >&2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hmd-agy-quota.XXXXXX")"
cleanup() { rm -rf "$WORK" 2>/dev/null || true; }
trap cleanup EXIT

export HOME="$WORK/home"
export HEIMDALL_HOME="$WORK/hmd-home"
unset HMD_EXEC_BACKEND HMD_BACKEND HMD_WAIT_ON_LIMIT HEIMDALL_QUOTA_NOW_EPOCH HEIMDALL_RATE_LIMIT_STATE 2>/dev/null || true
export HEIMDALL_NO_TEAM_AUTOSHARE=1
export HEIMDALL_NO_INTRO=1
export HEIMDALL_NO_UPDATE_CHECK=1
export HMD_SUPERVISE=0
export HMD_AUTO_RESTART=off
export HEIMDALL_NO_STATUSLINE=1
export HMD_PAIR_WINDOW=0
export HMD_MIN_FREE_PCT=0
mkdir -p "$HOME/.heimdall" "$HEIMDALL_HOME"

echo "── 1. agy-subagents persistence across quota errors, TTL, & Stop ──────────────"
R1="$WORK/repo1"
mkdir -p "$R1/.planning" "$R1/src"
git -C "$R1" init -q
git -C "$R1" config user.email "t@test.local"
git -C "$R1" config user.name "Tester"
printf 'base = 1\n' > "$R1/src/app.py"
git -C "$R1" add src/app.py
git -C "$R1" commit -qm "init" --no-verify

# Test SessionStart stores validated tmux_pane & tmux_socket
TMUX_PANE="%42" TMUX="/tmp/tmux-1000/default,1234,0" \
  HMD_LAUNCHER_PID="$$" \
  "$BIN/heimdall-agy-hook" SessionStart <<<"{\"conversationId\":\"conv-parent-1\",\"cwd\":\"$R1\",\"source\":\"startup\"}" >/dev/null 2>&1 || true
SESS_JSON="$HEIMDALL_HOME/agy-sessions/conv-parent-1.json"
if [ -f "$SESS_JSON" ] \
   && [ "$(jq -r '.tmux_pane // ""' "$SESS_JSON")" = "%42" ] \
   && [ "$(jq -r '.tmux_socket // ""' "$SESS_JSON")" = "/tmp/tmux-1000/default" ]; then
  ok "SessionStart stores validated tmux_pane and tmux_socket in agy-sessions"
else
  bad "SessionStart did not store tmux metadata" "$(cat "$SESS_JSON" 2>/dev/null || true)"
fi

# Spawn subagent via PreToolUse -> verify prompt/workspace/git_head/git_branch/ttl_secs >= 21600
LONG_PROMPT="Implement authentication module $(printf 'x%.0s' {1..2100})"
PTU_PAYLOAD="$(python3 -c 'import json,sys; print(json.dumps({"conversationId":"conv-parent-1","cwd":sys.argv[1],"toolCall":{"id":"call-q1","name":"invoke_subagent","args":{"TypeName":"coder","Role":"Auth Coder","Model":"flash","Workspace":"branch","Prompt":sys.argv[2]}}}))' "$R1" "$LONG_PROMPT")"
HMD_LAUNCHER_PID="$$" "$BIN/heimdall-agy-hook" PreToolUse <<<"$PTU_PAYLOAD" >/dev/null 2>&1

REC1="$HEIMDALL_HOME/agy-subagents/call-q1.json"
if [ -f "$REC1" ] \
   && [ "$(jq -r '.workspace // ""' "$REC1")" = "branch" ] \
   && [ -n "$(jq -r '.git_head // ""' "$REC1")" ] \
   && [ -n "$(jq -r '.git_branch // ""' "$REC1")" ] \
   && [ "$(jq -r '.prompt | length' "$REC1")" -le 2000 ] \
   && [ "$(jq -r '.prompt | length' "$REC1")" -gt 100 ] \
   && [ "$(jq -r '.ttl_secs // 0' "$REC1")" -ge 21600 ]; then
  ok "_record_agy_subagents captures prompt(<=2000), workspace, git_head/branch, and ttl_secs>=21600"
else
  bad "_record_agy_subagents missing expected fields" "$(cat "$REC1" 2>/dev/null || true)"
fi

# PostToolUse with quota error -> MUST NOT unlink; status=interrupted_quota; UUID extracted from error
SUB_UUID="11111111-2222-3333-4444-555555555555"
POST_ERR_PAYLOAD="$(python3 -c 'import json,sys; print(json.dumps({"conversationId":"conv-parent-1","cwd":sys.argv[1],"toolCall":{"id":"call-q1","name":"invoke_subagent","args":{"TypeName":"coder"}},"error":"RESOURCE_EXHAUSTED: You have exhausted your capacity on this model. Resets in 2h44m (subagent " + sys.argv[2] + ")"}))' "$R1" "$SUB_UUID")"
HMD_LAUNCHER_PID="$$" "$BIN/heimdall-agy-hook" PostToolUse <<<"$POST_ERR_PAYLOAD" >/dev/null 2>&1

if [ -f "$REC1" ] \
   && [ "$(jq -r '.status' "$REC1")" = "interrupted_quota" ] \
   && [ "$(jq -r '.subagent_conversation_id // ""' "$REC1")" = "$SUB_UUID" ] \
   && jq -e '.error | contains("RESOURCE_EXHAUSTED")' "$REC1" >/dev/null 2>&1; then
  ok "PostToolUse preserves interrupted_quota subagent record and extracts UUID from error"
else
  bad "PostToolUse unlinked or misclassified quota error" "exists=$(test -f "$REC1" && echo yes || echo no) $(cat "$REC1" 2>/dev/null || true)"
fi

# Subagent Stop with quota transcript AND dirty isolated worktree -> preserves record AND commits worktree
WT_SUB="$WORK/wt-sub1"
git -C "$R1" worktree add -q -b wt/sub1 "$WT_SUB"
printf 'partial work\n' > "$WT_SUB/src/wip.py"
SUB_TR="$WORK/sub1-transcript.jsonl"
NOW_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
cat > "$SUB_TR" <<EOF
{"cwd":"$WT_SUB","timestamp":"$NOW_ISO","type":"assistant","message":{"content":"working"}}
{"cwd":"$WT_SUB","timestamp":"$NOW_ISO","error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"You have exhausted your capacity on this model. Resets in 1h30m"}}
EOF
HMD_LAUNCHER_PID="$$" HEIMDALL_NO_AGY_SIDECAR=1 "$BIN/heimdall-agy-hook" Stop \
  <<<"{\"conversationId\":\"$SUB_UUID\",\"cwd\":\"$R1\",\"transcriptPath\":\"$SUB_TR\"}" >/dev/null 2>&1

WT_DIRTY="$(git -C "$WT_SUB" status --porcelain)"
if [ -f "$REC1" ] && [ "$(jq -r '.status' "$REC1")" = "interrupted_quota" ] && [ -z "$WT_DIRTY" ]; then
  ok "Subagent Stop on quota keeps interrupted_quota record and preserves dirty worktree"
else
  bad "Subagent Stop failed to keep record or preserve worktree" "exists=$(test -f "$REC1" && echo yes || echo no) dirty=$WT_DIRTY rec=$(cat "$REC1" 2>/dev/null || true)"
fi

# Normal TTL expiry (e.g. +1000s > 900s, +22000s > 21600s) MUST NOT prune interrupted_quota; >86400s DOES prune
START_EP="$(jq -r '.started_epoch' "$REC1" | cut -d. -f1)"
FUTURE_22K=$((START_EP + 22000))
FUTURE_90K=$((START_EP + 90000))
HMD_LAUNCHER_PID="$$" HEIMDALL_QUOTA_NOW_EPOCH="$FUTURE_22K" HEIMDALL_NO_AGY_SIDECAR=1 \
  "$BIN/heimdall-agy-hook" SessionStart <<<"{\"conversationId\":\"conv-parent-check\",\"cwd\":\"$R1\",\"source\":\"startup\"}" >/dev/null 2>&1
KEEP_22K=0; [ -f "$REC1" ] && KEEP_22K=1
HMD_LAUNCHER_PID="$$" HEIMDALL_QUOTA_NOW_EPOCH="$FUTURE_90K" HEIMDALL_NO_AGY_SIDECAR=1 \
  "$BIN/heimdall-agy-hook" SessionStart <<<"{\"conversationId\":\"conv-parent-check2\",\"cwd\":\"$R1\",\"source\":\"startup\"}" >/dev/null 2>&1
DROP_90K=0; [ ! -f "$REC1" ] && DROP_90K=1
if [ "$KEEP_22K" -eq 1 ] && [ "$DROP_90K" -eq 1 ]; then
  ok "_prune_agy_subagents keeps interrupted_quota past 22000s and prunes after 86400s"
else
  bad "_prune_agy_subagents TTL handling wrong" "KEEP_22K=$KEEP_22K DROP_90K=$DROP_90K"
fi

echo "── 2. Stop records QUOTA-STOP.json on agy RESOURCE_EXHAUSTED & rate-limits ─────"
R2="$WORK/repo2"
mkdir -p "$R2/.planning"
git -C "$R2" init -q
git -C "$R2" config user.email "t@test.local"
git -C "$R2" config user.name "Tester"
printf 'v1\n' > "$R2/README.md"
git -C "$R2" add README.md
git -C "$R2" commit -qm "init" --no-verify

# Seed an interrupted subagent in R2 for later re-initiation tests
HMD_LAUNCHER_PID="$$" "$BIN/heimdall-agy-hook" PreToolUse \
  <<<"{\"conversationId\":\"conv-orch-2\",\"cwd\":\"$R2\",\"toolCall\":{\"id\":\"sub-orch-1\",\"name\":\"invoke_subagent\",\"args\":{\"TypeName\":\"coder\",\"Role\":\"API Coder\",\"Model\":\"flash\",\"Workspace\":\"branch\",\"Prompt\":\"Finish endpoint handler\"}}}" >/dev/null 2>&1
HMD_LAUNCHER_PID="$$" "$BIN/heimdall-agy-hook" PostToolUse \
  <<<"{\"conversationId\":\"conv-orch-2\",\"cwd\":\"$R2\",\"toolCall\":{\"id\":\"sub-orch-1\",\"name\":\"invoke_subagent\",\"args\":{\"TypeName\":\"coder\"}},\"error\":\"429 RESOURCE_EXHAUSTED conversationId: aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\"}" >/dev/null 2>&1

ORCH_TR="$WORK/orch2.jsonl"
NOW_BASE=1796170000
cat > "$ORCH_TR" <<EOF
{"timestamp":"$NOW_ISO","error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"ERROR_MESSAGE: You have exhausted your capacity on this model. Resets in 2h44m."}}
EOF
HMD_LAUNCHER_PID="$$" HEIMDALL_NO_AGY_SIDECAR=1 HEIMDALL_QUOTA_NOW_EPOCH="$NOW_BASE" \
  "$BIN/heimdall-agy-hook" Stop <<<"{\"conversationId\":\"conv-orch-2\",\"cwd\":\"$R2\",\"transcriptPath\":\"$ORCH_TR\"}" >/dev/null 2>&1

QS2="$R2/.planning/QUOTA-STOP.json"
if [ -f "$QS2" ] \
   && [ "$(jq -r '.status' "$QS2")" = "waiting" ] \
   && [ "$(jq -r '.resolved' "$QS2")" = "true" ] \
   && [ "$(jq -r '.reset_epoch' "$QS2")" -ge $((NOW_BASE + 9000)) ]; then
  ok "Stop records QUOTA-STOP.json on agy RESOURCE_EXHAUSTED ... Resets in 2h44m"
else
  bad "Stop failed to record QUOTA-STOP.json on agy error" "$(cat "$QS2" 2>/dev/null || true)"
fi

# Test 2b: Stop records QUOTA-STOP.json on exhausted rate-limits.json even without transcript quota text
R2B="$WORK/repo2b"
mkdir -p "$R2B/.planning"
git -C "$R2B" init -q
git -C "$R2B" config user.email "t@test.local"
git -C "$R2B" config user.name "Tester"
printf 'v1\n' > "$R2B/README.md"
git -C "$R2B" add README.md
git -C "$R2B" commit -qm "init" --no-verify

RL_FILE="$WORK/rate-limits-exhausted.json"
RL_RESET=$((NOW_BASE + 14400))
printf '{"five_hour":{"used_percentage":100,"resets_at":%d}}\n' "$RL_RESET" > "$RL_FILE"
HMD_LAUNCHER_PID="$$" HEIMDALL_NO_AGY_SIDECAR=1 HEIMDALL_QUOTA_NOW_EPOCH="$NOW_BASE" \
  HEIMDALL_RATE_LIMIT_STATE="$RL_FILE" \
  "$BIN/heimdall-agy-hook" Stop <<<"{\"conversationId\":\"conv-orch-2b\",\"cwd\":\"$R2B\"}" >/dev/null 2>&1

QS2B="$R2B/.planning/QUOTA-STOP.json"
if [ -f "$QS2B" ] \
   && [ "$(jq -r '.status' "$QS2B")" = "waiting" ] \
   && [ "$(jq -r '.reset_epoch' "$QS2B")" -eq "$RL_RESET" ]; then
  ok "Stop records QUOTA-STOP.json from exhausted rate-limits.json"
else
  bad "Stop failed to record QUOTA-STOP.json from rate-limits.json" "$(cat "$QS2B" 2>/dev/null || true)"
fi

echo "── 3 & 4. Sidecar daemon --once claim-wake + PreInvocation re-initiation ───────"
# Ensure sidecar wakes R2 when HEIMDALL_QUOTA_NOW_EPOCH >= reset_epoch + grace
MOCK_AGY_LOG="$WORK/mock-agy-wake.log"
MOCK_AGY="$WORK/mock-agy"
cat > "$MOCK_AGY" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" > "$MOCK_AGY_LOG"
echo "WAKE-ACK"
exit 0
EOF
chmod +x "$MOCK_AGY"

# First test HMD_AUTO_CONTINUE=off -> must NOT wake
[ -f "$QS2" ] || bad "precondition missing: $QS2 not created"
RESET_EP_2="$(jq -r '.reset_epoch // 0' "$QS2" 2>/dev/null || echo 0)"
WAKE_NOW=$((RESET_EP_2 + 30))
HMD_AGY_BIN="$MOCK_AGY" HMD_AUTO_CONTINUE=off HEIMDALL_QUOTA_NOW_EPOCH="$WAKE_NOW" \
  python3 "$BIN/heimdall-agy-sidecar" daemon --once >/dev/null 2>&1
if [ -f "$QS2" ] && [ ! -f "$MOCK_AGY_LOG" ] && [ "$(jq -r '.status' "$QS2")" = "waiting" ]; then
  ok "sidecar respects HMD_AUTO_CONTINUE=off and does not wake"
else
  bad "sidecar woke despite HMD_AUTO_CONTINUE=off" "$(cat "$MOCK_AGY_LOG" 2>/dev/null || true)"
fi

# Before reset_epoch + grace -> must NOT wake
EARLY_NOW=$((RESET_EP_2 + 2))
HMD_AGY_BIN="$MOCK_AGY" HMD_LIMIT_WAKE_GRACE_S=10 HEIMDALL_QUOTA_NOW_EPOCH="$EARLY_NOW" \
  python3 "$BIN/heimdall-agy-sidecar" daemon --once >/dev/null 2>&1
if [ -f "$QS2" ] && [ ! -f "$MOCK_AGY_LOG" ] && [ "$(jq -r '.status' "$QS2")" = "waiting" ]; then
  ok "sidecar waits until reset_epoch + grace before waking"
else
  bad "sidecar woke before grace elapsed" "$(cat "$MOCK_AGY_LOG" 2>/dev/null || true)"
fi

# At reset_epoch + grace -> claims wake, invokes mock agy --conversation conv-orch-2 -p ... with subagent IDs
# Ensure session record for conv-orch-2 is registered without live tmux so CLI wake fires
mkdir -p "$HEIMDALL_HOME/agy-sessions"
printf '{"conversation_id":"conv-orch-2","repo":"%s","ppid":%d}\n' "$R2" "$$" > "$HEIMDALL_HOME/agy-sessions/conv-orch-2.json"
HMD_AGY_BIN="$MOCK_AGY" HMD_LIMIT_WAKE_GRACE_S=10 HEIMDALL_QUOTA_NOW_EPOCH="$WAKE_NOW" \
  python3 "$BIN/heimdall-agy-sidecar" daemon --once >/dev/null 2>&1

if [ -f "$MOCK_AGY_LOG" ] \
   && grep -q -- '--conversation conv-orch-2 -p ' "$MOCK_AGY_LOG" \
   && grep -q 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' "$MOCK_AGY_LOG" \
   && [ "$(jq -r '.status' "$QS2")" = "auto_woken" ] \
   && [ -f "$HEIMDALL_HOME/quota-waits/last-wake.json" ]; then
  ok "sidecar daemon --once claims wake, updates auto_woken, and invokes agy --conversation with subagent IDs"
else
  bad "sidecar daemon --once wake failed" "LOG=$(cat "$MOCK_AGY_LOG" 2>/dev/null || true) QS=$(cat "$QS2" 2>/dev/null || true)"
fi

# Now PreInvocation on auto_woken -> injects re-initiation plan and flips auto_woken -> resumed
PI_WAKE="$(HMD_LAUNCHER_PID="$$" "$BIN/heimdall-agy-hook" PreInvocation \
  <<<"{\"conversationId\":\"conv-orch-2\",\"cwd\":\"$R2\",\"invocationNum\":1,\"lastUserInput\":\"quota reset — continue previous work\"}" 2>/dev/null || true)"
PI_NEXT="$(HMD_LAUNCHER_PID="$$" "$BIN/heimdall-agy-hook" PreInvocation \
  <<<"{\"conversationId\":\"conv-orch-2\",\"cwd\":\"$R2\",\"invocationNum\":2,\"lastUserInput\":\"next step\"}" 2>/dev/null || true)"
if printf '%s' "$PI_WAKE" | grep -q 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' \
   && [ "$(jq -r '.status' "$QS2")" = "resumed" ] \
   && ! printf '%s' "$PI_NEXT" | grep -q 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'; then
  ok "PreInvocation injects re-initiation plan on auto_woken and flips status to resumed"
else
  bad "PreInvocation auto_woken resume failed" "STATUS=$(jq -r '.status' "$QS2" 2>/dev/null) PI_WAKE=$PI_WAKE"
fi

echo "── 5. hmd-claude-retry / hmd-exec wait-on-limit & session-fork resume ─────────"
SLEEP_LOG="$WORK/sleep.log"
SLEEP_STUB="$WORK/sleep-stub"
cat > "$SLEEP_STUB" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$SLEEP_LOG"
exit 0
EOF
chmod +x "$SLEEP_STUB"

# 5a. hmd-claude-retry with HMD_WAIT_ON_LIMIT=1 waits via HMD_LIMIT_SLEEP_CMD and retries cleanly
CC_CNT="$WORK/cc-cnt"; : > "$CC_CNT"
CC_ARGV="$WORK/cc-argv"; : > "$CC_ARGV"
CC_STUB="$WORK/cc-stub"
cat > "$CC_STUB" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$CC_ARGV"
n=\$(cat "$CC_CNT" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" > "$CC_CNT"
if [ "\$n" -eq 1 ]; then
  echo '{"session_id":"cc-sid-99"}'
  echo "Agent terminated early due to an API error: You've hit your session limit · resets 11:30pm (UTC)" >&2
  exit 1
fi
echo "CC-RESUMED-OK"
exit 0
EOF
chmod +x "$CC_STUB"

CC_NOW="$(python3 -c 'import datetime; print(int(datetime.datetime(2026,12,1,23,28,tzinfo=datetime.timezone.utc).timestamp()))')"
CC_OUT="$(HMD_CLAUDE_BIN="$CC_STUB" HMD_WAIT_ON_LIMIT=1 HMD_LIMIT_SLEEP_CMD="$SLEEP_STUB" \
  HEIMDALL_QUOTA_NOW_EPOCH="$CC_NOW" HMD_LIMIT_WAKE_GRACE_S=5 HMD_OVERLOAD_BASE_SECS=0 \
  "$BIN/hmd-exec" --backend claude-code run -p "build widget" 2>"$WORK/cc.err")"
if [ "$CC_OUT" = "CC-RESUMED-OK" ] && [ -s "$SLEEP_LOG" ] && grep -q -- '--resume cc-sid-99' "$CC_ARGV"; then
  ok "hmd-claude-retry with HMD_WAIT_ON_LIMIT=1 sleeps until reset and retries with --resume"
else
  bad "hmd-claude-retry wait-on-limit failed" "OUT=$CC_OUT SLEEP=$(cat "$SLEEP_LOG" 2>/dev/null || true) ARGV=$(cat "$CC_ARGV" 2>/dev/null || true)"
fi

# 5b. hmd-exec --backend agy with HMD_WAIT_ON_LIMIT=1 waits on "Resets in 2m" via HMD_LIMIT_SLEEP_CMD
: > "$SLEEP_LOG"
AGY_CNT="$WORK/agy-cnt"; : > "$AGY_CNT"
AGY_EXEC_STUB="$WORK/agy-exec-stub"
cat > "$AGY_EXEC_STUB" <<EOF
#!/usr/bin/env bash
n=\$(cat "$AGY_CNT" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" > "$AGY_CNT"
if [ "\$n" -eq 1 ]; then
  echo "RESOURCE_EXHAUSTED: You have exhausted your capacity on this model. Resets in 2m." >&2
  exit 1
fi
echo "AGY-WAITED-OK"
exit 0
EOF
chmod +x "$AGY_EXEC_STUB"

AGY_WAIT_OUT="$(HMD_AGY_BIN="$AGY_EXEC_STUB" HMD_WAIT_ON_LIMIT=1 HMD_LIMIT_SLEEP_CMD="$SLEEP_STUB" \
  HMD_LIMIT_WAKE_GRACE_S=5 \
  "$BIN/hmd-exec" --backend agy run -p "fix bug" 2>"$WORK/agy-wait.err")"
SLEEP_VAL="$(head -n 1 "$SLEEP_LOG" 2>/dev/null || echo 0)"
if [ "$AGY_WAIT_OUT" = "AGY-WAITED-OK" ] && [ "${SLEEP_VAL:-0}" -eq 125 ] && [ "$(cat "$AGY_CNT")" -eq 2 ]; then
  ok "hmd-exec --backend agy with HMD_WAIT_ON_LIMIT=1 sleeps 125s via seam and retries"
else
  bad "hmd-exec agy wait-on-limit failed" "OUT=$AGY_WAIT_OUT SLEEP=$SLEEP_VAL CNT=$(cat "$AGY_CNT" 2>/dev/null || true)"
fi

# 5c. session-fork --wait-on-limit writes manifest.json & session-fork resume skips done tasks and re-runs failed tasks with dep context
SF_FORK_DIR="$WORK/sf-forks"
SF_CALL_LOG="$WORK/sf-calls.log"
: > "$SF_CALL_LOG"
SF_AGY_STUB="$WORK/sf-agy-stub"
SF_FAIL_FLAG="$WORK/sf-t2-should-fail"
touch "$SF_FAIL_FLAG"
cat > "$SF_AGY_STUB" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$SF_CALL_LOG"
if printf '%s' "\$*" | grep -q 'TASK_T1'; then
  echo "RESULT-T1-CTX"
  exit 0
fi
if printf '%s' "\$*" | grep -q 'TASK_T2'; then
  if [ -f "$SF_FAIL_FLAG" ]; then
    echo "error: t2 failed once" >&2
    exit 1
  fi
  echo "RESULT-T2-OK"
  exit 0
fi
if printf '%s' "\$*" | grep -q 'TASK_T3'; then
  if printf '%s' "\$*" | grep -q 'RESULT-T1-CTX'; then
    echo "RESULT-T3-WITH-T1-CTX"
    exit 0
  fi
  echo "MISSING-DEP-CTX" >&2
  exit 1
fi
exit 0
EOF
chmod +x "$SF_AGY_STUB"

WAVES_JSON="$WORK/waves.json"
cat > "$WAVES_JSON" <<'EOF'
[
  [
    {"id": "t1", "prompt": "TASK_T1 do first", "role": "hmd:coder"},
    {"id": "t2", "prompt": "TASK_T2 do second", "role": "hmd:coder"}
  ],
  [
    {"id": "t3", "prompt": "TASK_T3 use t1", "depends": ["t1"], "role": "hmd:verifier"}
  ]
]
EOF

HMD_BACKEND=agy HMD_AGY_BIN="$SF_AGY_STUB" HEIMDALL_FORK_DIR="$SF_FORK_DIR" HEIMDALL_WORK_DIR="$R2" \
  "$BIN/session-fork" --wait-on-limit run "$WAVES_JSON" >/dev/null 2>&1 || true

MANIFEST="$SF_FORK_DIR/manifest.json"
T1_CALLS_BEFORE="$(grep -c 'TASK_T1' "$SF_CALL_LOG" || true)"
T2_CALLS_BEFORE="$(grep -c 'TASK_T2' "$SF_CALL_LOG" || true)"

if [ -f "$MANIFEST" ] \
   && [ "$T1_CALLS_BEFORE" -eq 1 ] && [ "$T2_CALLS_BEFORE" -eq 1 ] \
   && [ "$(jq -r '.tasks.t1.status' "$MANIFEST")" = "done" ] \
   && [ "$(jq -r '.tasks.t2.status' "$MANIFEST")" = "failed" ] \
   && [ "$(jq -r '.tasks.t3.status' "$MANIFEST")" = "done" ]; then
  ok "session-fork --wait-on-limit writes manifest.json with per-task done/failed statuses"
else
  bad "session-fork manifest.json state wrong" "$(cat "$MANIFEST" 2>/dev/null || true)"
fi

# Clear fail flag and resume; t1 & t3 are already done so ONLY t2 should run!
rm -f "$SF_FAIL_FLAG"
HMD_BACKEND=agy HMD_AGY_BIN="$SF_AGY_STUB" HEIMDALL_WORK_DIR="$R2" \
  "$BIN/session-fork" resume "$SF_FORK_DIR" >/dev/null 2>&1

T1_CALLS_AFTER="$(grep -c 'TASK_T1' "$SF_CALL_LOG" || true)"
T2_CALLS_AFTER="$(grep -c 'TASK_T2' "$SF_CALL_LOG" || true)"
T3_CALLS_AFTER="$(grep -c 'TASK_T3' "$SF_CALL_LOG" || true)"

if [ "$T1_CALLS_AFTER" -eq 1 ] && [ "$T3_CALLS_AFTER" -eq 1 ] && [ "$T2_CALLS_AFTER" -eq 2 ] \
   && [ "$(jq -r '.tasks.t2.status' "$MANIFEST")" = "done" ] \
   && grep -q 'RESULT-T2-OK' "$SF_FORK_DIR/outputs/t2.txt"; then
  ok "session-fork resume skips done tasks (t1,t3) and re-runs only failed task (t2)"
else
  bad "session-fork resume re-ran done tasks or skipped failed task" "t1=$T1_CALLS_AFTER t2=$T2_CALLS_AFTER t3=$T3_CALLS_AFTER $(cat "$MANIFEST" 2>/dev/null || true)"
fi

# Also test resume with a failed/pending dependent task (t4 depends on done t1) -> dep context loaded!
python3 - "$MANIFEST" <<'PY'
import json, sys
p = sys.argv[1]
m = json.load(open(p))
m["waves"].append(["t4"])
m["tasks"]["t4"] = {"id": "t4", "wave": 2, "prompt": "TASK_T3 check t1 dep", "role": "hmd:verifier", "depends": ["t1"], "status": "pending"}
json.dump(m, open(p, "w"), indent=2)
PY
HMD_BACKEND=agy HMD_AGY_BIN="$SF_AGY_STUB" HEIMDALL_WORK_DIR="$R2" \
  "$BIN/session-fork" resume "$SF_FORK_DIR" >/dev/null 2>&1
if [ "$(jq -r '.tasks.t4.status' "$MANIFEST")" = "done" ] \
   && grep -q 'RESULT-T3-WITH-T1-CTX' "$SF_FORK_DIR/outputs/t4.txt"; then
  ok "session-fork resume loads prior dep context for pending/failed dependent tasks"
else
  bad "session-fork resume missed dep context" "$(cat "$SF_FORK_DIR/outputs/t4.txt" 2>/dev/null || true)"
fi

echo
echo "── agy-quota-continue: $PASS passed, $FAIL failed ──"
[ "$FAIL" -eq 0 ]
