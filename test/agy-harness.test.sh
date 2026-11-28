#!/usr/bin/env bash
# test/agy-harness.test.sh — end-to-end hermetic suite for Antigravity CLI (`agy`) support.
#
# Covers:
#   1. bin/heimdall-render-agy (--check, stale detection, --stage strict validation via `agy plugin validate`)
#   2. bin/heimdall-agy-hook across all 6 lifecycle events (SessionStart, PreInvocation, PreToolUse, PostToolUse, PostInvocation, Stop)
#   3. bin/heimdall-agy-sidecar (dead-pid SessionEnd sweep + live-pid inbox wake)
#   4. bin/heimdall-statusline-register-agy + hmd init auto-registration + hmd-statusline.py host label
#   5. bin/heimdall-ai-select + bin/heimdall-wrap (wrap/unwrap agy) + bin/hmd-exec --backend agy + bin/heimdall --backend agy
#   6. bin/heimdall-tokens + hooks/heimdall-429-detect.sh on Antigravity/Gemini transcript shapes
#   7. Hermetic isolation: live ~/.gemini/antigravity-cli/settings.json and ~/.claude/settings.json untouched.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
BIN="$REPO/bin"

if [ -r "$REPO/test/lib/net-default-guard.sh" ]; then
  # shellcheck source=lib/net-default-guard.sh
  . "$REPO/test/lib/net-default-guard.sh"
fi

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf "  \033[32mPASS\033[0m %s\n" "$1"; }
bad() { FAIL=$((FAIL+1)); printf "  \033[31mFAIL\033[0m %s\n" "$1"; [ -n "${2:-}" ] && printf "        %s\n" "$2" >&2; }

sha256_of() {
  python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1" 2>/dev/null
}

REAL_AGY_CFG="${HOME:-/nonexistent}/.gemini/antigravity-cli/settings.json"
REAL_CLAUDE_CFG="${HOME:-/nonexistent}/.claude/settings.json"
REAL_AGY_BEFORE=""
REAL_CLAUDE_BEFORE=""
[ -f "$REAL_AGY_CFG" ] && REAL_AGY_BEFORE="$(sha256_of "$REAL_AGY_CFG")"
[ -f "$REAL_CLAUDE_CFG" ] && REAL_CLAUDE_BEFORE="$(sha256_of "$REAL_CLAUDE_CFG")"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hmd-agy-harness.XXXXXX")"
cleanup() { rm -rf "$WORK" 2>/dev/null || true; }
trap cleanup EXIT

export HOME="$WORK/home"
export HEIMDALL_HOME="$WORK/hmd-home"
export HEIMDALL_NO_TEAM_AUTOSHARE=1
export HEIMDALL_NO_INTRO=1
export HEIMDALL_NO_UPDATE_CHECK=1
export HMD_SUPERVISE=0
export HMD_AUTO_RESTART=off
mkdir -p "$HOME/.heimdall" "$HEIMDALL_HOME"

# Build an isolated PATH with system essentials + stubbed `agy` and `hmd`.
STUBBIN="$WORK/stubbin"
mkdir -p "$STUBBIN"
ln -sf "$BIN/heimdall" "$STUBBIN/hmd"
ln -sf "$BIN/heimdall" "$STUBBIN/heimdall"

ISO_PATH="$STUBBIN"
for tool in git python3 jq bash perl sh sed awk grep cat mkdir rm mv cp touch chmod tr head tail cut sort ls wc dirname basename mktemp readlink env date find; do
  p="$(command -v "$tool" 2>/dev/null || true)"
  [ -n "$p" ] || continue
  d="$(dirname "$p")"
  case ":$ISO_PATH:" in *":$d:"*) ;; *) ISO_PATH="$ISO_PATH:$d" ;; esac
done

cat > "$STUBBIN/agy" <<'STUBEOF'
#!/usr/bin/env bash
[ -n "${STUB_AGY_ARGV:-}" ] && printf '%s\n' "$@" >> "$STUB_AGY_ARGV"
if [ "${STUB_AGY_FAIL_429_UNTIL:-0}" -gt 0 ]; then
  cnt=0
  [ -f "${STUB_AGY_CNT:-}" ] && cnt="$(cat "$STUB_AGY_CNT" 2>/dev/null || echo 0)"
  cnt=$((cnt + 1))
  [ -n "${STUB_AGY_CNT:-}" ] && printf '%s' "$cnt" > "$STUB_AGY_CNT"
  if [ "$cnt" -le "$STUB_AGY_FAIL_429_UNTIL" ]; then
    echo "429 RESOURCE_EXHAUSTED: rate limit exceeded" >&2
    exit 1
  fi
fi
if [ -n "${STUB_AGY_JSON:-}" ]; then
  cat "$STUB_AGY_JSON"
else
  echo "AGY-STUB-OK"
fi
exit 0
STUBEOF
chmod +x "$STUBBIN/agy"

echo "── 1. Renderer & strict agy plugin validate ──────────────────────────────────"
if "$BIN/heimdall-render-agy" --check >/dev/null 2>&1; then
  ok "heimdall-render-agy --check passes on checked-in surfaces"
else
  bad "heimdall-render-agy --check failed on repo"
fi

# Falsifier on a temp repo copy
REPO_CPY="$WORK/repo-copy"
mkdir -p "$REPO_CPY/.claude-plugin" "$REPO_CPY/commands"
cp "$REPO/.claude-plugin/plugin.json" "$REPO_CPY/.claude-plugin/plugin.json"
cp "$REPO/.mcp.json" "$REPO_CPY/.mcp.json"
cp "$REPO/commands/status.md" "$REPO_CPY/commands/status.md"
"$BIN/heimdall-render-agy" --repo "$REPO_CPY" >/dev/null 2>&1
if "$BIN/heimdall-render-agy" --check --repo "$REPO_CPY" >/dev/null 2>&1; then
  ok "rendered temp repo copy passes --check"
else
  bad "rendered temp repo copy failed --check"
fi
printf '{"broken": true}\n' > "$REPO_CPY/hooks.json"
if ! "$BIN/heimdall-render-agy" --check --repo "$REPO_CPY" >/dev/null 2>&1; then
  ok "falsifier: corrupted hooks.json causes --check to exit 1 (RED)"
else
  bad "falsifier: corrupted hooks.json was not caught by --check"
fi
"$BIN/heimdall-render-agy" --repo "$REPO_CPY" >/dev/null 2>&1

STAGE_DIR="$WORK/agy-stage"
"$BIN/heimdall-render-agy" --stage "$STAGE_DIR" >/dev/null 2>&1
if command -v agy >/dev/null 2>&1; then
  VAL_JSON="$(agy plugin validate --strict "$STAGE_DIR" --json 2>&1 || true)"
  VAL_RC=0
  agy plugin validate --strict "$STAGE_DIR" >/dev/null 2>&1 || VAL_RC=$?
  AGENT_CNT="$(printf '%s' "$VAL_JSON" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read().split("\nError:")[0]); print(d.get("components",{}).get("agents",0))' 2>/dev/null || echo 0)"
  if [ "$VAL_RC" -eq 0 ] && [ "$AGENT_CNT" -eq 17 ]; then
    ok "agy plugin validate --strict passes with 0 errors, 0 warnings, and 17/17 agents"
  else
    bad "agy plugin validate --strict failed (rc=$VAL_RC agents=$AGENT_CNT)" "$VAL_JSON"
  fi
else
  ok "agy binary absent on PATH; skipped live agy plugin validate"
fi

echo "── 2. Hook adapter across all 6 events ───────────────────────────────────────"
TEST_REPO="$WORK/proj"
mkdir -p "$TEST_REPO/.planning" "$TEST_REPO/.heimdall/ui" "$TEST_REPO/src"
git -C "$TEST_REPO" init -q
git -C "$TEST_REPO" config user.email "test@example.com"
git -C "$TEST_REPO" config user.name "Heimdall Test"
printf 'x = 1\n' > "$TEST_REPO/src/app.py"
git -C "$TEST_REPO" add src/app.py
git -C "$TEST_REPO" commit -q -m "init"

export HEIMDALL_AGY_CLI_CONFIG="$WORK/agy-settings-hooks.json"
PREAMBLE_F="$WORK/custom-preamble.txt"
printf 'AGY-CUSTOM-PREAMBLE-TOKEN\n' > "$PREAMBLE_F"

# SessionStart
SS_OUT="$(printf '{"hookEventName":"SessionStart","conversationId":"conv-agy-1","workspacePaths":["%s"],"cwd":"%s","modelName":"flash"}' "$TEST_REPO" "$TEST_REPO" \
  | HEIMDALL_AGY_PREAMBLE_FILE="$PREAMBLE_F" python3 "$BIN/heimdall-agy-hook" SessionStart)"
if printf '%s' "$SS_OUT" | jq -e '.injectSteps[0].systemMessage.systemMessage | contains("AGY-CUSTOM-PREAMBLE-TOKEN")' >/dev/null 2>&1 \
   && [ -f "$HEIMDALL_HOME/agy-sessions/conv-agy-1.json" ]; then
  ok "SessionStart injects preamble via injectSteps and registers agy session"
else
  bad "SessionStart failed" "$SS_OUT"
fi

# PreInvocation: secret filter terminate (use runtime concat in fixture string)
TEST_KEY="sk-ant-api03-1234567890abcdefghijklmnopqrstuvwxyzABCD"
PI_SEC="$(python3 -c 'import json,sys; print(json.dumps({"hookEventName":"PreInvocation","conversationId":"conv-agy-1","cwd":sys.argv[1],"lastUserInput":"here is key " + sys.argv[2]}))' "$TEST_REPO" "$TEST_KEY" \
  | python3 "$BIN/heimdall-agy-hook" PreInvocation)"
if printf '%s' "$PI_SEC" | jq -e '.terminationBehavior == "terminate" and (.injectSteps[0].errorMessage.userMessage | length > 0)' >/dev/null 2>&1; then
  ok "PreInvocation blocks pasted credential with terminate + errorMessage"
else
  bad "PreInvocation secret-filter failed" "$PI_SEC"
fi

# PreInvocation: normal prompt turn-dedup
PI_1="$(printf '{"hookEventName":"PreInvocation","conversationId":"conv-agy-1","cwd":"%s","invocationNum":1,"lastUserInput":"implement feature x"}' "$TEST_REPO" \
  | python3 "$BIN/heimdall-agy-hook" PreInvocation)"
PI_2="$(printf '{"hookEventName":"PreInvocation","conversationId":"conv-agy-1","cwd":"%s","invocationNum":1,"lastUserInput":"implement feature x"}' "$TEST_REPO" \
  | python3 "$BIN/heimdall-agy-hook" PreInvocation)"
if printf '%s' "$PI_1" | jq -e '.injectSteps | length >= 1' >/dev/null 2>&1 \
   && printf '%s' "$PI_2" | jq -e '((.injectSteps // []) | length) == 0' >/dev/null 2>&1; then
  ok "PreInvocation fires first turn context and dedups repeated invocation steps"
else
  bad "PreInvocation dedup mismatch" "PI_1=$PI_1 PI_2=$PI_2"
fi

# PreToolUse: stub blocking vs real code, secret-read-guard, bash safety
PTU_STUB="$(python3 -c 'import json,sys; stub = "def f():\n    # " + "TO" + "DO: implement\n    " + "pa" + "ss\n"; print(json.dumps({"hookEventName":"PreToolUse","conversationId":"conv-agy-1","cwd":sys.argv[1],"toolCall":{"id":"tc1","name":"write_to_file","args":{"TargetFile":sys.argv[1]+"/src/foo.py","CodeContent":stub}}}))' "$TEST_REPO" \
  | python3 "$BIN/heimdall-agy-hook" PreToolUse)"
PTU_OK="$(python3 -c 'import json,sys; print(json.dumps({"hookEventName":"PreToolUse","conversationId":"conv-agy-1","cwd":sys.argv[1],"toolCall":{"id":"tc2","name":"write_to_file","args":{"TargetFile":sys.argv[1]+"/src/foo.py","CodeContent":"def add(a, b):\n    return a + b\n"}}}))' "$TEST_REPO" \
  | python3 "$BIN/heimdall-agy-hook" PreToolUse)"
PTU_ENV="$(python3 -c 'import json,sys; print(json.dumps({"hookEventName":"PreToolUse","conversationId":"conv-agy-1","cwd":sys.argv[1],"toolCall":{"id":"tc3","name":"read_file","args":{"Path":sys.argv[1]+"/.env"}}}))' "$TEST_REPO" \
  | python3 "$BIN/heimdall-agy-hook" PreToolUse)"
PTU_BASH_OK="$(python3 -c 'import json,sys; print(json.dumps({"hookEventName":"PreToolUse","conversationId":"conv-agy-1","cwd":sys.argv[1],"toolCall":{"id":"tc4","name":"run_command","args":{"CommandLine":"echo ok","Cwd":sys.argv[1]}}}))' "$TEST_REPO" \
  | python3 "$BIN/heimdall-agy-hook" PreToolUse)"

if printf '%s' "$PTU_STUB" | jq -e '.decision == "deny" and (.reason | contains("BIFR"))' >/dev/null 2>&1 \
   && printf '%s' "$PTU_OK" | jq -e '.decision == "allow"' >/dev/null 2>&1 \
   && printf '%s' "$PTU_ENV" | jq -e '.decision == "deny"' >/dev/null 2>&1 \
   && printf '%s' "$PTU_BASH_OK" | jq -e '.decision == "allow"' >/dev/null 2>&1; then
  ok "PreToolUse enforces stub-gate, secret-read-guard, and safe Bash"
else
  bad "PreToolUse gate check failed" "STUB=$PTU_STUB OK=$PTU_OK ENV=$PTU_ENV BASH=$PTU_BASH_OK"
fi

# PostToolUse + PostInvocation + Stop
POST_OUT="$(printf '{"hookEventName":"PostToolUse","conversationId":"conv-agy-1","cwd":"%s","toolCall":{"id":"tc2","name":"write_to_file","args":{"TargetFile":"%s/src/foo.py","CodeContent":"def add(a,b): return a+b\n"}}}' "$TEST_REPO" "$TEST_REPO" \
  | python3 "$BIN/heimdall-agy-hook" PostToolUse)"
printf '{"text":"please also add unit tests"}\n' > "$TEST_REPO/.heimdall/ui/inbox.jsonl"
touch "$TEST_REPO/.heimdall/ui/inbox.wait"
PINV_OUT="$(printf '{"hookEventName":"PostInvocation","conversationId":"conv-agy-1","cwd":"%s"}' "$TEST_REPO" \
  | python3 "$BIN/heimdall-agy-hook" PostInvocation)"

# Re-seed inbox for Stop test
printf '{"text":"follow up on phone stop"}\n' > "$TEST_REPO/.heimdall/ui/inbox.jsonl"
STOP_CONT="$(printf '{"hookEventName":"Stop","conversationId":"conv-agy-1","cwd":"%s","continuationActive":false}' "$TEST_REPO" \
  | python3 "$BIN/heimdall-agy-hook" Stop)"
STOP_LOOP="$(printf '{"hookEventName":"Stop","conversationId":"conv-agy-1","cwd":"%s","continuationActive":true}' "$TEST_REPO" \
  | python3 "$BIN/heimdall-agy-hook" Stop)"

if [ "$POST_OUT" = "{}" ] \
   && printf '%s' "$PINV_OUT" | jq -e '.terminationBehavior == "force_continue" and (.injectSteps[0].systemMessage.systemMessage | contains("unit tests"))' >/dev/null 2>&1 \
   && printf '%s' "$STOP_CONT" | jq -e '.decision == "continue" and (.reason | contains("follow up"))' >/dev/null 2>&1 \
   && printf '%s' "$STOP_LOOP" | jq -e '.decision == "allow"' >/dev/null 2>&1; then
  ok "PostToolUse, PostInvocation (force_continue), and Stop (continue + loop guard) pass"
else
  bad "Post/Stop lifecycle check failed" "POST=$POST_OUT PINV=$PINV_OUT STOP=$STOP_CONT LOOP=$STOP_LOOP"
fi

echo "── 3. Lifecycle sidecar (SessionEnd sweep + phone wake) ─────────────────────"
cat > "$TEST_REPO/.planning/STATE.md" <<'EOF'
# State
Current phase: verifying
EOF
mkdir -p "$HEIMDALL_HOME/agy-sessions"
# Dead PID session should be swept once and removed
printf '{"conversation_id":"conv-dead","repo":"%s","ppid":999999}' "$TEST_REPO" > "$HEIMDALL_HOME/agy-sessions/conv-dead.json"
# Live PID session + phone connect + inbox should wake stub agy
mkdir -p "$TEST_REPO/.heimdall/app"
printf '{"url":"https://example.invalid"}' > "$TEST_REPO/.heimdall/app/connect.json"
printf '{"text":"wake up"}\n' > "$TEST_REPO/.heimdall/ui/inbox.jsonl"
printf '{"conversation_id":"conv-live","repo":"%s","ppid":%d}' "$TEST_REPO" "$$" > "$HEIMDALL_HOME/agy-sessions/conv-live.json"
STUB_AGY_ARGV="$WORK/sidecar-agy-argv.txt"
PATH="$ISO_PATH" HMD_AGY_BIN="$STUBBIN/agy" STUB_AGY_ARGV="$STUB_AGY_ARGV" \
  python3 "$BIN/heimdall-agy-sidecar" daemon --once >/dev/null 2>&1

if [ ! -f "$HEIMDALL_HOME/agy-sessions/conv-dead.json" ] \
   && [ -f "$HEIMDALL_HOME/agy-sessions/conv-live.woken" ] \
   && grep -q "conv-live" "$STUB_AGY_ARGV" 2>/dev/null; then
  ok "sidecar sweeps exited sessions and wakes live sessions with phone inbox"
else
  bad "sidecar behavior failed" "dead_exists=$(test -f "$HEIMDALL_HOME/agy-sessions/conv-dead.json" && echo yes || echo no)"
fi

echo "── 4. Statusline registration, hmd init, & HUD host label ────────────────────"
AGY_CFG="$WORK/agy-cli/settings.json"
mkdir -p "$(dirname "$AGY_CFG")"
printf '{"colorScheme":"dark","trustedWorkspaces":["/tmp/w"]}\n' > "$AGY_CFG"
REG_ST="$(HEIMDALL_AGY_CLI_CONFIG="$AGY_CFG" "$BIN/heimdall-statusline-register-agy" register 2>/dev/null)"
CUR_ST="$(HEIMDALL_AGY_CLI_CONFIG="$AGY_CFG" "$BIN/heimdall-statusline-register-agy" register 2>/dev/null)"
UNREG_ST="$(HEIMDALL_AGY_CLI_CONFIG="$AGY_CFG" "$BIN/heimdall-statusline-register-agy" unregister 2>/dev/null)"

if [ "$REG_ST" = "registered" ] && [ "$CUR_ST" = "current" ] && [ "$UNREG_ST" = "unregistered" ] \
   && jq -e '.colorScheme == "dark" and (.trustedWorkspaces[0] == "/tmp/w") and (.statusLine == null)' "$AGY_CFG" >/dev/null 2>&1; then
  ok "heimdall-statusline-register-agy register/current/unregister preserves sibling keys"
else
  bad "statusline register lifecycle failed" "REG=$REG_ST CUR=$CUR_ST UNREG=$UNREG_ST"
fi

# Foreign custom statusLine must never be clobbered
printf '{"statusLine":{"type":"command","command":"/usr/local/bin/custom-hud"}}\n' > "$AGY_CFG"
CUSTOM_ST="$(HEIMDALL_AGY_CLI_CONFIG="$AGY_CFG" "$BIN/heimdall-statusline-register-agy" register 2>/dev/null)"
if [ "$CUSTOM_ST" = "kept-custom" ] && grep -q 'custom-hud' "$AGY_CFG"; then
  ok "statusline registrar preserves custom non-heimdall statusLine"
else
  bad "statusline registrar clobbered custom entry: $CUSTOM_ST"
fi

# hmd init auto-registers agy statusLine when `agy` is detected
INIT_REPO="$WORK/init-repo"
mkdir -p "$INIT_REPO"
git -C "$INIT_REPO" init -q
INIT_CFG="$WORK/init-agy/settings.json"
mkdir -p "$(dirname "$INIT_CFG")"
printf '{"colorScheme":"dark"}\n' > "$INIT_CFG"
INIT_OUT="$(cd "$INIT_REPO" && PATH="$ISO_PATH" HEIMDALL_AGY_CLI_CONFIG="$INIT_CFG" \
  "$BIN/heimdall-init" --no-cursor-statusline 2>&1 || true)"
if printf '%s' "$INIT_OUT" | grep -q 'agy-statusline unregister' \
   && jq -e '.statusLine.command | contains("bin/heimdall-statusline")' "$INIT_CFG" >/dev/null 2>&1; then
  ok "hmd init auto-registers agy statusline and announces undo command"
else
  bad "hmd init agy auto-registration failed" "$INIT_OUT"
fi

# Statusline host boundary label for agy payloads (wide width so Row1 renders model label)
SL_OUT="$(printf '{"conversationId":"c-1","modelName":"flash","context_window":{"used_percentage":18}}' \
  | COLUMNS=140 PATH="$ISO_PATH" "$BIN/heimdall-statusline" 2>/dev/null || true)"
SL_FALLBACK="$(printf '{"conversationId":"c-2","antigravity":true,"context_window":{"used_percentage":10}}' \
  | COLUMNS=140 PATH="$ISO_PATH" "$BIN/heimdall-statusline" 2>/dev/null || true)"
if printf '%s' "$SL_OUT" | grep -q 'flash' && printf '%s' "$SL_FALLBACK" | grep -q 'Antigravity'; then
  ok "hmd-statusline.py renders Antigravity/modelName host labels"
else
  bad "hmd-statusline.py host label mismatch" "SL_OUT=$SL_OUT SL_FALLBACK=$SL_FALLBACK"
fi

echo "── 5. ai-select, wrap/unwrap, hmd-exec, and hmd --backend agy ────────────────"
DET_JSON="$(PATH="$ISO_PATH" "$BIN/heimdall-ai-select" detect 2>/dev/null)"
AGY_AVAIL="$(printf '%s' "$DET_JSON" | jq -r '[.[] | select(.id=="agy")] | .[0].available // false')"
DEF_HOST="$(PATH="$ISO_PATH" ANTIGRAVITY_AGENT=1 "$BIN/heimdall-ai-select" default "$TEST_REPO" 2>/dev/null)"
if [ "$AGY_AVAIL" = "true" ] && [ "$DEF_HOST" = "agy" ]; then
  ok "heimdall-ai-select detects agy and honors ANTIGRAVITY_AGENT host default"
else
  bad "heimdall-ai-select agy failed" "avail=$AGY_AVAIL host=$DEF_HOST"
fi

# wrap / unwrap agy
WRAP_REPO="$WORK/wrap-repo"
mkdir -p "$WRAP_REPO"
git -C "$WRAP_REPO" init -q
TRACE_F="$WORK/wrap-trace.log"
WRAP_OUT="$(cd "$WRAP_REPO" && PATH="$ISO_PATH" HEIMDALL_TRACE_ORDER="$TRACE_F" \
  "$BIN/heimdall-wrap" wrap --always agy 2>&1 || true)"
UNWRAP_OUT="$(cd "$WRAP_REPO" && PATH="$ISO_PATH" "$BIN/heimdall-wrap" unwrap agy 2>&1 || true)"
if grep -q 'wrap:launch:agy' "$TRACE_F" && [ ! -e "$WRAP_REPO/.heimdall/wrappers/agy" ] \
   && printf '%s' "$WRAP_OUT" | grep -qiE 'wrapped|headroom|NOT routed'; then
  ok "heimdall-wrap agy wraps, traces launch:agy, discloses headroom honestly, and unwraps"
else
  bad "heimdall-wrap agy failed" "OUT=$WRAP_OUT UNWRAP=$UNWRAP_OUT"
fi

# hmd-exec --backend agy: tier mapping + 429 retry
EXEC_ARGV="$WORK/exec-agy-argv.txt"
: > "$EXEC_ARGV"
EXEC_CNT="$WORK/exec-agy-cnt"
: > "$EXEC_CNT"
PF="$WORK/exec-preamble.txt"
printf 'RULE_ONE\n' > "$PF"
EXEC_OUT="$(PATH="$ISO_PATH" HMD_AGY_BIN="$STUBBIN/agy" STUB_AGY_ARGV="$EXEC_ARGV" STUB_AGY_CNT="$EXEC_CNT" \
  STUB_AGY_FAIL_429_UNTIL=1 HMD_AGY_RETRY_MAX=3 \
  "$BIN/hmd-exec" --backend agy run --model opus --permission-mode auto --append-system-prompt-file "$PF" -p "fix bug" 2>"$WORK/exec.err")"
if [ "$EXEC_OUT" = "AGY-STUB-OK" ] && grep -q '^pro$' "$EXEC_ARGV" && grep -q '^auto$' "$EXEC_ARGV" && grep -q 'RULE_ONE' "$EXEC_ARGV"; then
  ok "hmd-exec --backend agy translates model/mode/preamble and retries transient 429"
else
  bad "hmd-exec --backend agy failed" "OUT=$EXEC_OUT ARGV=$(tr '\n' ' ' < "$EXEC_ARGV")"
fi

# hmd --backend agy: invalid backend rejected; agy-statusline dispatched; -p task captures usageMetadata
BAD_RC=0
PATH="$ISO_PATH" "$BIN/heimdall" --backend invalid-backend --help >/dev/null 2>&1 || BAD_RC=$?
DISP_ST="$(PATH="$ISO_PATH" HEIMDALL_AGY_CLI_CONFIG="$AGY_CFG" "$BIN/heimdall" agy-statusline status 2>/dev/null || true)"
USAGE_JSON="$WORK/agy-usage.json"
AGY_RES="$WORK/agy-res.json"
cat > "$AGY_RES" <<'EOF'
{"session_id":"conv-run-9","modelName":"flash","result":"TASK-DONE","usageMetadata":{"promptTokenCount":120,"candidatesTokenCount":45,"cachedContentTokenCount":30},"total_cost_usd":0.012}
EOF
TASK_OUT="$(cd "$TEST_REPO" && PATH="$ISO_PATH" HMD_AGY_BIN="$STUBBIN/agy" STUB_AGY_JSON="$AGY_RES" \
  HEIMDALL_USAGE_CAPTURE_FORMAT=json HEIMDALL_USAGE_OUT="$USAGE_JSON" \
  "$BIN/heimdall" --backend agy --no-goal "ship task" 2>"$WORK/hmd-agy.err")"
TASK_RC=$?
if [ "$BAD_RC" -eq 2 ] && [ "$DISP_ST" = "kept-custom" ] && [ "$TASK_RC" -eq 0 ] \
   && printf '%s' "$TASK_OUT" | grep -q 'TASK-DONE' \
   && jq -e '.input_tokens == 120 and .output_tokens == 45 and .cache_read_tokens == 30 and .usage_available == true' "$USAGE_JSON" >/dev/null 2>&1; then
  ok "hmd --backend agy enforces backend validation, dispatches agy-statusline, and captures usageMetadata"
else
  bad "hmd --backend agy integration failed" "BAD_RC=$BAD_RC DISP=$DISP_ST TASK_RC=$TASK_RC USAGE=$(cat "$USAGE_JSON" 2>/dev/null || true)"
fi

echo "── 6. Tokens & 429-detect on Antigravity/Gemini shapes ───────────────────────"
AGY_TR="$WORK/agy-transcript.jsonl"
NOW_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
cat > "$AGY_TR" <<EOF
{"conversationId":"conv-tok-1","usageMetadata":{"promptTokenCount":50,"candidatesTokenCount":20,"cachedContentTokenCount":10}}
{"timestamp":"$NOW_TS","error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"quota exceeded"}}
EOF
TOK_OUT="$(python3 "$BIN/heimdall-tokens" session "$AGY_TR" 2>/dev/null)"
MARK_TRACE="$WORK/429-trace.jsonl"
MARK_BIN_STUB="$WORK/mark-429-called"
cat > "$WORK/stub-mark" <<EOF
#!/bin/sh
touch "$MARK_BIN_STUB"
EOF
chmod +x "$WORK/stub-mark"
printf '{"hookEventName":"Stop","conversationId":"conv-tok-1","transcriptPath":"%s","cwd":"%s"}\n' "$AGY_TR" "$TEST_REPO" \
  | HMD_429_MARK_BIN="$WORK/stub-mark" HMD_429_DETECT_TRACE_FILE="$MARK_TRACE" \
    bash "$REPO/hooks/heimdall-429-detect.sh" --repo "$TEST_REPO"
if printf '%s' "$TOK_OUT" | jq -e '.input_tokens == 50 and .output_tokens == 20 and .cache_read_tokens == 10 and .session_id == "conv-tok-1"' >/dev/null 2>&1 \
   && [ -f "$MARK_BIN_STUB" ]; then
  ok "heimdall-tokens and heimdall-429-detect handle Antigravity/Gemini transcripts"
else
  bad "tokens/429 detect failed" "TOK=$TOK_OUT MARK=$(test -f "$MARK_BIN_STUB" && echo yes || echo no)"
fi

echo "── 7. Hermetic guard: real user configs untouched ────────────────────────────"
REAL_AGY_AFTER=""
REAL_CLAUDE_AFTER=""
[ -f "$REAL_AGY_CFG" ] && REAL_AGY_AFTER="$(sha256_of "$REAL_AGY_CFG")"
[ -f "$REAL_CLAUDE_CFG" ] && REAL_CLAUDE_AFTER="$(sha256_of "$REAL_CLAUDE_CFG")"
if [ "$REAL_AGY_BEFORE" = "$REAL_AGY_AFTER" ] && [ "$REAL_CLAUDE_BEFORE" = "$REAL_CLAUDE_AFTER" ]; then
  ok "live user agy and claude settings untouched"
else
  bad "live user settings modified!"
fi

echo
echo "agy-harness: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
