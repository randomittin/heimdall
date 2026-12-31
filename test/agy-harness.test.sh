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
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed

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

unset HEIMDALL_AGY_PREAMBLE_FILE HMD_LAUNCHER_PID HMD_SUPERVISED HMD_SUPERVISED_BACKEND HMD_RUN_ID 2>/dev/null || true
# A session hmd restarted exports these (bin/lib/hmd_supervise.sh); inherited, 7d's fake launcher takes its first start for a relaunch.
unset HMD_RESUME_SESSION_ID HMD_RESTART_COUNT HMD_RESTARTED_FROM HMD_RELAUNCHED HMD_RESTART_DIR HMD_AUTO_RESTART HMD_RESTART_FALLBACK 2>/dev/null || true
# Host self-report vars: the host_env column of bin/heimdall-ai-select's BACKENDS table (bin/heimdall's first-launch chooser reads the same four). Launched from
# inside Claude Code, an inherited CLAUDECODE=1 outranks agy in table order, so `default` named claude-code instead of the ANTIGRAVITY_AGENT host the case sets itself.
unset CLAUDECODE CODEX_CI GROK_CLI ANTIGRAVITY_AGENT 2>/dev/null || true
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
if [ -f "$STAGE_DIR/skills/save/SKILL.md" ] && [ -f "$STAGE_DIR/skills/status/SKILL.md" ] \
   && [ -f "$STAGE_DIR/skills/switch-ai/SKILL.md" ] && grep -q '^name: save$' "$STAGE_DIR/skills/save/SKILL.md" \
   && [ -f "$STAGE_DIR/skills/resume/SKILL.md" ] && grep -q '^name: resume$' "$STAGE_DIR/skills/resume/SKILL.md" \
   && [ -f "$STAGE_DIR/skills/designmatch/SKILL.md" ] \
   && ! grep -q '^argument-hint:' "$STAGE_DIR/skills/save/SKILL.md"; then
  ok "staged agy bundle exposes commands/*.md + /hmd:resume directly as /hmd:<cmd> skills without colliding with designmatch"
else
  bad "staged agy command skill rendering failed"
fi

# /hmd:resume must be discoverable the way every other staged skill is: agy lists a plugin skill as hmd:<frontmatter name>
# and ranks it by its one-line JSON-quoted description. Parse both frontmatters and compare their shape, not just a grep.
if python3 - "$STAGE_DIR" <<'PY'
import json, re, sys
def frontmatter(path):
    text = open(path, encoding="utf-8").read()
    m = re.match(r"---\n(.*?)\n---\n\n", text, re.S)
    assert m, f"{path}: no frontmatter block"
    fields = {}
    for line in m.group(1).splitlines():
        key, _, value = line.partition(": ")
        fields[key] = value
    return fields, text[m.end():]
resume, body = frontmatter(sys.argv[1] + "/skills/resume/SKILL.md")
save, _ = frontmatter(sys.argv[1] + "/skills/save/SKILL.md")
assert resume["name"] == "resume", resume
assert set(resume) == {"name", "description"}, f"model-invocable skill expected, got {sorted(resume)}"
desc = json.loads(resume["description"])          # JSON-quoted exactly like the command skills
assert isinstance(json.loads(save["description"]), str)
assert "\n" not in desc and 40 < len(desc) < 600, len(desc)
for needle in ("claude:", "cursor:", "agy:", "/hmd:resume", "native /resume"):
    assert needle in desc, f"description lacks {needle!r}: {desc}"
for needle in ("--list-sessions", "--session <backend>:<id>", "claude:<id>", "cursor:<id>", "agy:<id>", "Codex and Grok", "hmd via agy --resume"):
    assert needle in body, f"body lacks {needle!r}"
assert body.count('for d in "$H/.agy-plugin" "$H"; do') == 3, "each run_command block must resolve PLUGIN_ROOT itself"
PY
then
  ok "staged /hmd:resume has the shared frontmatter shape (name + JSON-quoted description), lists claude:/cursor:/agy: ids, and resolves PLUGIN_ROOT per command block"
else
  bad "staged /hmd:resume is not in the discoverable form of the other staged skills"
fi

# /hmd:resume must never execute a repo-planted ./bin/lib/hmd_agy_context.py: with no staged plugin and no ~/.heimdall, error out.
RES_CWD="$WORK/resume-cwd"; RES_HOME="$WORK/resume-home"
mkdir -p "$RES_CWD/bin/lib" "$RES_HOME"
printf 'open(%s,"w").write("pwned")\n' "'$RES_CWD/PWNED'" > "$RES_CWD/bin/lib/hmd_agy_context.py"
python3 - "$STAGE_DIR/skills/resume/SKILL.md" > "$WORK/resume-block.sh" <<'PY'
import re, sys
print(re.search(r"```bash\n(.*?)```", open(sys.argv[1]).read(), re.S).group(1))
PY
RES_OUT="$(cd "$RES_CWD" && env -u HEIMDALL_HOME -u CLAUDE_PLUGIN_ROOT HOME="$RES_HOME" bash "$WORK/resume-block.sh" 2>&1)"; RES_RC=$?
if [ ! -e "$RES_CWD/PWNED" ] && [ "$RES_RC" -ne 0 ] && printf '%s' "$RES_OUT" | grep -q 'hmd update'; then
  ok "/hmd:resume with no staged plugin refuses the cwd-planted hmd_agy_context.py and tells the user to run hmd update"
else
  bad "/hmd:resume executed or fell back to a cwd-planted loader (rc=$RES_RC)" "$RES_OUT"
fi

# A stale copy never survives a restage, and a repo skills/resume/ or commands/resume.md cannot shadow the generated skill.
STALE_STAGE="$WORK/agy-stage-stale"
"$BIN/heimdall-render-agy" --stage "$STALE_STAGE" >/dev/null 2>&1
printf -- '---\nname: resume\ndescription: "STALE-STAGED-DESC"\n---\nSTALE-STAGED-BODY\n' > "$STALE_STAGE/skills/resume/SKILL.md"
"$BIN/heimdall-render-agy" --stage "$STALE_STAGE" >/dev/null 2>&1
SHADOW_REPO="$WORK/repo-shadow"
mkdir -p "$SHADOW_REPO/.claude-plugin" "$SHADOW_REPO/commands" "$SHADOW_REPO/skills/resume"
cp "$REPO/.claude-plugin/plugin.json" "$SHADOW_REPO/.claude-plugin/plugin.json"
cp "$REPO/.mcp.json" "$SHADOW_REPO/.mcp.json"
cp "$REPO/commands/status.md" "$SHADOW_REPO/commands/status.md"
printf -- '---\ndescription: STALE-COMMAND-RESUME\n---\nSTALE-COMMAND-BODY\n' > "$SHADOW_REPO/commands/resume.md"
printf -- '---\nname: resume\ndescription: STALE-REPO-SKILL\n---\nSTALE-REPO-SKILL-BODY\n' > "$SHADOW_REPO/skills/resume/SKILL.md"
SHADOW_STAGE="$WORK/agy-stage-shadow"
"$BIN/heimdall-render-agy" --repo "$SHADOW_REPO" --stage "$SHADOW_STAGE" >/dev/null 2>&1
if ! grep -q 'STALE-STAGED' "$STALE_STAGE/skills/resume/SKILL.md" && grep -q 'claude:<id>' "$STALE_STAGE/skills/resume/SKILL.md" \
   && ! grep -q 'STALE-' "$SHADOW_STAGE/skills/resume/SKILL.md" && grep -q 'claude:<id>' "$SHADOW_STAGE/skills/resume/SKILL.md" \
   && grep -q 'STALE-COMMAND-BODY' "$SHADOW_STAGE/skills/hmd-commands/commands/resume.md" \
   && cmp -s "$STALE_STAGE/skills/resume/SKILL.md" "$SHADOW_STAGE/skills/resume/SKILL.md"; then
  ok "render --stage rewrites /hmd:resume unconditionally: a stale staged copy, a repo skills/resume/ and a repo commands/resume.md all lose to the generated skill"
else
  bad "stale or shadowing resume skill survived staging" "STALE_STAGE=$(head -c 160 "$STALE_STAGE/skills/resume/SKILL.md") SHADOW=$(head -c 160 "$SHADOW_STAGE/skills/resume/SKILL.md")"
fi

if python3 - "$STAGE_DIR/agents" "$REPO/hooks.json" <<'PY'
import glob, json, os, sys
valid = {
    "read_file", "edit_file", "write_file", "run_command", "manage_task",
    "search_web", "send_message", "schedule", "invoke_subagent",
    "define_subagent", "manage_subagents", "ask_question", "generate_image",
    "finish", "call_mcp_tool", "list_resources", "read_resource",
}
forbidden = {"Agent", "SendMessage", "TaskStop", "Read", "Write", "Edit", "Bash", "Grep", "Glob", "Skill", "TodoWrite"}
files = sorted(glob.glob(os.path.join(sys.argv[1], "*.md")))
assert len(files) >= 17, f"expected >=17 agents, got {len(files)}"
for p in files:
    txt = open(p, encoding="utf-8").read()
    tlines = [ln for ln in txt.splitlines() if ln.startswith("tools:")]
    assert len(tlines) == 1, f"missing tools line in {p}"
    arr = json.loads(tlines[0].split(":", 1)[1].strip())
    assert arr and all(t in valid for t in arr), f"invalid tools in {p}: {arr}"
    assert not (forbidden & set(arr)), f"unmapped Claude tool in {p}: {arr}"
h = json.load(open(sys.argv[2], encoding="utf-8"))["heimdall"]
assert int(h["SessionStart"][0]["timeout"]) >= 60, h["SessionStart"]
assert int(h["PreInvocation"][0]["timeout"]) >= 30, h["PreInvocation"]
PY
then
  ok "all staged agy agents use valid native Antigravity tools and SessionStart/PreInvocation timeouts are >=60s/30s"
else
  bad "staged agy agent tool mapping or hook timeout validation failed"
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

# >>> agy secret gate
# Every model call is checked, not only the first of a turn, and only a clean pass lets the prompt through: a filter that fails, runs out of
# time or is missing leaves the prompt unchecked, and so does a payload the hook cannot read.
agy_payload() {  # conversation invocation prompt
  python3 -c 'import json,sys; print(json.dumps({"hookEventName":"PreInvocation","conversationId":sys.argv[1],"cwd":sys.argv[2],"invocationNum":int(sys.argv[3]),"lastUserInput":sys.argv[4]}))' \
    "$1" "$TEST_REPO" "$2" "$3"
}
agy_refused() {  # hook output
  printf '%s' "$1" | jq -e '.terminationBehavior == "terminate" and (.injectSteps[0].errorMessage.userMessage | length > 0)' >/dev/null 2>&1
}
AGY_SAME="here is key $TEST_KEY"
AGY_A1="$(agy_payload conv-agy-sec 1 "$AGY_SAME" | python3 "$BIN/heimdall-agy-hook" PreInvocation)"
AGY_A2="$(agy_payload conv-agy-sec 2 "$AGY_SAME" | python3 "$BIN/heimdall-agy-hook" PreInvocation)"
if agy_refused "$AGY_A1" && agy_refused "$AGY_A2"; then
  ok "PreInvocation refuses the same refused text every time it is sent"
else
  bad "PreInvocation let a refused prompt through on the second call" "A1=$AGY_A1 A2=$AGY_A2"
fi

for agy_how in fails runs-long is-missing; do
  AGY_ROOT="$WORK/agy-root-$agy_how"; mkdir -p "$AGY_ROOT/bin"
  cp "$BIN/heimdall-agy-hook" "$AGY_ROOT/bin/heimdall-agy-hook"
  case "$agy_how" in
    fails) printf '#!/bin/sh\nexit 1\n' > "$AGY_ROOT/bin/heimdall-secret-filter" ;;
    runs-long) printf '#!/bin/sh\nsleep 5\nexit 0\n' > "$AGY_ROOT/bin/heimdall-secret-filter" ;;
  esac
  [ "$agy_how" = "is-missing" ] || chmod +x "$AGY_ROOT/bin/heimdall-secret-filter"
  AGY_B="$(agy_payload "conv-agy-$agy_how" 1 "implement feature y" \
    | HEIMDALL_AGY_SECRET_TIMEOUT_S=1 python3 "$AGY_ROOT/bin/heimdall-agy-hook" PreInvocation)"
  if agy_refused "$AGY_B"; then
    ok "PreInvocation refuses a prompt it could not check (the filter $agy_how)"
  else
    bad "PreInvocation sent an unchecked prompt (the filter $agy_how)" "$AGY_B"
  fi
done

AGY_C="$(printf '{"hookEventName":"PreInvocation","lastUserInput":"here is' | python3 "$BIN/heimdall-agy-hook" PreInvocation)"
AGY_D="$(agy_payload conv-agy-off 1 "implement feature z" | HMD_SECRET_FILTER=off python3 "$WORK/agy-root-fails/bin/heimdall-agy-hook" PreInvocation)"
if agy_refused "$AGY_C" && ! agy_refused "$AGY_D"; then
  ok "PreInvocation refuses a payload it cannot read, and HMD_SECRET_FILTER=off still sends unchecked"
else
  bad "PreInvocation unreadable payload / bypass handling wrong" "C=$AGY_C D=$AGY_D"
fi
# <<< agy secret gate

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
printf '{"text":"please also add unit tests"}\n' | python3 -I "$REPO/test/lib/seal-line.py" "$TEST_REPO" > "$TEST_REPO/.heimdall/ui/inbox.jsonl"
touch "$TEST_REPO/.heimdall/ui/inbox.wait"
PINV_OUT="$(printf '{"hookEventName":"PostInvocation","conversationId":"conv-agy-1","cwd":"%s"}' "$TEST_REPO" \
  | python3 "$BIN/heimdall-agy-hook" PostInvocation)"

# Re-seed inbox for Stop test
printf '{"text":"follow up on phone stop"}\n' | python3 -I "$REPO/test/lib/seal-line.py" "$TEST_REPO" > "$TEST_REPO/.heimdall/ui/inbox.jsonl"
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
printf '{"text":"wake up"}\n' | python3 -I "$REPO/test/lib/seal-line.py" "$TEST_REPO" > "$TEST_REPO/.heimdall/ui/inbox.jsonl"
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

echo "── 7. Multi-backend parity: HUD always renders, no Anthropic URL, supervision & issue_loop ──"
# 7a. HUD always renders to stderr when invoked via hmd --backend agy, stdout stays clean
if grep -qE 'HEIMDALL|⛭|watching|PASS|FAIL|HEAD' "$WORK/hmd-agy.err" \
   && [ -x "$BIN/heimdall-statusline-register-agy" ]; then
  ok "hmd --backend agy always renders Heimdall HUD to stderr while preserving clean task stdout"
else
  bad "hmd --backend agy did not render HUD to stderr" "ERR=$(cat "$WORK/hmd-agy.err" 2>/dev/null || true)"
fi

# SessionStart injects [hmd HUD] and writes .heimdall/statusline-latest.txt; registers supervised-sessions/<ppid>.json
SS_HUD_REPO="$WORK/ss-hud-repo"
mkdir -p "$SS_HUD_REPO"
SS_HUD_HOME="$WORK/ss-hud-home"
mkdir -p "$SS_HUD_HOME"
SS_HUD_OUT="$(printf '{"hookEventName":"SessionStart","conversationId":"conv-hud-9","cwd":"%s"}\n' "$SS_HUD_REPO" \
  | HEIMDALL_HOME="$SS_HUD_HOME" HOME="$WORK/fakehome" HEIMDALL_AGY_CLI_CONFIG="$WORK/ss-agy-cfg.json" \
    HMD_LAUNCHER_PID=$$ python3 "$BIN/heimdall-agy-hook" SessionStart)"
if printf '%s' "$SS_HUD_OUT" | jq -e '.injectSteps[0].systemMessage.systemMessage | contains("[hmd HUD]")' >/dev/null 2>&1 \
   && [ -s "$SS_HUD_REPO/.heimdall/statusline-latest.txt" ]; then
  ok "agy SessionStart injects [hmd HUD] and writes .heimdall/statusline-latest.txt"
else
  bad "agy SessionStart HUD injection missing" "OUT=$SS_HUD_OUT"
fi

# 7b. Non-Anthropic backends never receive ANTHROPIC_BASE_URL even when fallback state=switch
ENV_DUMP="$WORK/agy-env-dump.txt"
cat > "$STUBBIN/agy-envcheck" <<EOF
#!/usr/bin/env bash
env > "$ENV_DUMP"
echo '{"session_id":"conv-no-url","result":"ENV-OK","usageMetadata":{"promptTokenCount":1,"candidatesTokenCount":1}}'
EOF
chmod +x "$STUBBIN/agy-envcheck"
NOURL_REPO="$WORK/nourl-repo"
mkdir -p "$NOURL_REPO/.heimdall"
cat > "$NOURL_REPO/.heimdall/fallback.json" <<'EOF'
{"state":"switch","endpoint":"http://127.0.0.1:20128","model":"openai/gpt-5"}
EOF
TEST_HOME="$WORK/test-hmdhome"
mkdir -p "$TEST_HOME"
(cd "$NOURL_REPO" && env -u ANTHROPIC_BASE_URL -u ANTHROPIC_AUTH_TOKEN \
  PATH="$ISO_PATH" HOME="$WORK/fakehome" HEIMDALL_HOME="$TEST_HOME" \
  HMD_AGY_BIN="$STUBBIN/agy-envcheck" HEIMDALL_AGY_CLI_CONFIG="$AGY_CFG" \
  HEIMDALL_AGY_CONFIG_ROOT="$WORK/fake-agy-root" \
  "$BIN/heimdall" --backend agy --no-goal "check env" >/dev/null 2>&1 || true)
if ! grep -q '^ANTHROPIC_BASE_URL=' "$ENV_DUMP" 2>/dev/null \
   && ! grep -q '^ANTHROPIC_AUTH_TOKEN=' "$ENV_DUMP" 2>/dev/null; then
  ok "non-Anthropic backend (agy) skips ANTHROPIC_BASE_URL / ANTHROPIC_AUTH_TOKEN even under switch"
else
  bad "ANTHROPIC_BASE_URL leaked to agy" "$(grep '^ANTHROPIC_' "$ENV_DUMP" 2>/dev/null || true)"
fi

# 7c. hmd-exec & hmd support cursor-cli, codex, and grok + ai-select alias resolution
MULTI_BIN="$WORK/multibin"; mkdir -p "$MULTI_BIN"
for tool in claude cursor-agent codex grok; do
  cat > "$MULTI_BIN/$tool" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$@" > "$WORK/${tool}.argv"
printf '%s-STUB-OK\n' "$tool"
EOF
  chmod +x "$MULTI_BIN/$tool"
done

C_OUT="$(PATH="$MULTI_BIN:$ISO_PATH" "$BIN/hmd-exec" --backend cursor run --permission-mode acceptEdits -p "fix cursor" 2>"$WORK/c.err")"
X_OUT="$(PATH="$MULTI_BIN:$ISO_PATH" "$BIN/hmd-exec" --backend openai run --model o3 --permission-mode bypassPermissions --output-format json -p "fix codex" 2>"$WORK/x.err")"
G_OUT="$(PATH="$MULTI_BIN:$ISO_PATH" "$BIN/hmd-exec" --backend grok run -m grok-3 -p "fix grok" 2>"$WORK/g.err")"
if [ "$C_OUT" = "cursor-agent-STUB-OK" ] && grep -q -- '^--yolo$' "$WORK/cursor-agent.argv" \
   && [ "$X_OUT" = "codex-STUB-OK" ] && grep -q '^exec$' "$WORK/codex.argv" && grep -q -- '^--dangerously-bypass-approvals-and-sandbox$' "$WORK/codex.argv" \
   && [ "$G_OUT" = "grok-STUB-OK" ] && grep -q '^grok-3$' "$WORK/grok.argv"; then
  ok "hmd-exec translates and executes cursor-cli, codex (openai alias), and grok"
else
  bad "hmd-exec multi-backend failed" "C=$C_OUT X=$X_OUT G=$G_OUT"
fi

# ai-select detects all 5 CLIs when on PATH and resolves openai -> codex
DETECT_MULTI="$(PATH="$STUBBIN:$MULTI_BIN:$ISO_PATH" "$BIN/heimdall-ai-select" detect)"
SEL_CODEX="$(PATH="$STUBBIN:$MULTI_BIN:$ISO_PATH" "$BIN/heimdall-ai-select" select openai "$WORK/sel-repo" 2>/dev/null | head -1)"
if printf '%s' "$DETECT_MULTI" | jq -e '([.[] | select(.available) | .id] | sort) == ["agy","claude-code","codex","cursor-cli","grok","local"]' >/dev/null 2>&1 \
   && [ "$(jq -r '.ai_backend.selected' "$WORK/sel-repo/.planning/settings.json" 2>/dev/null)" = "codex" ]; then
  ok "heimdall-ai-select detects all 6 backends and resolves openai alias to codex"
else
  bad "heimdall-ai-select multi-backend failed" "DETECT=$DETECT_MULTI SEL=$SEL_CODEX"
fi

# hmd --backend cursor-cli/codex/grok invoke cleanly + render HUD on stderr
HMD_C_ERR="$WORK/hmd-cursor.err"
HMD_C_OUT="$(cd "$NOURL_REPO" && PATH="$MULTI_BIN:$ISO_PATH" HOME="$WORK/fakehome" HEIMDALL_HOME="$TEST_HOME" \
  HMD_CURSOR_BIN="$MULTI_BIN/cursor-agent" HEIMDALL_NO_STATUSLINE_REGISTER=1 \
  "$BIN/heimdall" --backend cursor-cli --no-goal "cursor task" 2>"$HMD_C_ERR")"
HMD_X_ERR="$WORK/hmd-codex.err"
HMD_X_OUT="$(cd "$NOURL_REPO" && PATH="$MULTI_BIN:$ISO_PATH" HOME="$WORK/fakehome" HEIMDALL_HOME="$TEST_HOME" \
  HMD_CODEX_BIN="$MULTI_BIN/codex" \
  "$BIN/heimdall" --backend codex --no-goal "codex task" 2>"$HMD_X_ERR")"
HMD_G_ERR="$WORK/hmd-grok.err"
HMD_G_OUT="$(cd "$NOURL_REPO" && PATH="$MULTI_BIN:$ISO_PATH" HOME="$WORK/fakehome" HEIMDALL_HOME="$TEST_HOME" \
  HMD_GROK_BIN="$MULTI_BIN/grok" \
  "$BIN/heimdall" --backend grok --no-goal "grok task" 2>"$HMD_G_ERR")"
if printf '%s' "$HMD_C_OUT" | grep -q 'cursor-agent-STUB-OK' && grep -qE 'HEIMDALL|⛭|watching|PASS|FAIL|HEAD' "$HMD_C_ERR" \
   && printf '%s' "$HMD_X_OUT" | grep -q 'codex-STUB-OK' && grep -qE 'HEIMDALL|⛭|watching|PASS|FAIL|HEAD' "$HMD_X_ERR" \
   && printf '%s' "$HMD_G_OUT" | grep -q 'grok-STUB-OK' && grep -qE 'HEIMDALL|⛭|watching|PASS|FAIL|HEAD' "$HMD_G_ERR"; then
  ok "hmd runs cleanly and renders HUD across cursor-cli, codex, and grok"
else
  bad "hmd multi-backend run failed" "C=$HMD_C_OUT X=$HMD_X_OUT G=$HMD_G_OUT"
fi

# 7d. Generalized update-pending + restart-request --pid + hmd_supervised_launch
UPD_PLUG="$WORK/upd-plugin"; mkdir -p "$UPD_PLUG/.claude-plugin"
printf '{"name":"heimdall","version":"99.0.0"}\n' > "$UPD_PLUG/.claude-plugin/plugin.json"
SUP_OUT="$(HMD_BACKEND=agy HMD_UPDATE_PLUGIN_DIR="$UPD_PLUG" HMD_UPDATE_CC_PENDING_CMD="" \
  python3 "$BIN/lib/hmd_update_pending.py" --launcher-start-hmd 0.0.1 --json)"
if printf '%s' "$SUP_OUT" | jq -e '.hmd == ["0.0.1", "99.0.0"] and (has("claude") | not)' >/dev/null 2>&1; then
  ok "hmd_update_pending skips Claude npm check for non-Claude backends"
else
  bad "hmd_update_pending non-Claude skip failed" "OUT=$SUP_OUT"
fi

# Stop hook in heimdall-agy-hook forwards stdin payload to heimdall-restart-request with --pid
REQ_DIR="$WORK/restart-req-dir"; mkdir -p "$REQ_DIR"
printf '{"hookEventName":"Stop","conversationId":"conv-sup-42","continuationActive":false,"cwd":"%s"}\n' "$SS_HUD_REPO" \
  | PATH="$STUBBIN:$ISO_PATH" HMD_LAUNCHER_PID=1 HMD_RESTART_DIR="$REQ_DIR" \
    HMD_BACKEND=agy HOME="$WORK/fakehome" HEIMDALL_HOME="$SS_HUD_HOME" \
    python3 "$BIN/heimdall-agy-hook" Stop >/dev/null 2>&1 || true
# Also exercise hmd_supervise.sh re-exec of non-Claude backend with a live child triggering SIGUSR1
SUP_TEST_DIR="$WORK/sup-e2e"; mkdir -p "$SUP_TEST_DIR"
cat > "$SUP_TEST_DIR/fake-gate" <<'EOF'
#!/usr/bin/env bash
echo "SAFE"
exit 0
EOF
cat > "$SUP_TEST_DIR/fake-pending" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
  if [ "$a" = "--json" ]; then
    echo '{"hmd":["1.0.0","99.0.0"]}'
    exit 0
  fi
done
echo "hmd 1.0.0 99.0.0"
exit 0
EOF
cat > "$SUP_TEST_DIR/fake-hmd" <<EOF
#!/usr/bin/env bash
set -euo pipefail
ORIG_ARGV=("\$@")
HEIMDALL_SELF="$SUP_TEST_DIR/fake-hmd"
export HEIMDALL_HOME="$SUP_TEST_DIR/hmdhome"
export PATH="$BIN:$STUBBIN:\$PATH"
. "$BIN/lib/hmd_supervise.sh"
if [ "\${1:-}" = "--restarted-marker" ] || [ -n "\${HMD_RESUME_SESSION_ID:-}" ]; then
  printf 'RELAUNCHED:%s:%s\n' "\${HMD_RESUME_SESSION_ID:-none}" "\$*" > "$SUP_TEST_DIR/relaunch.txt"
  exit 0
fi
cleanup_fn() { touch "$SUP_TEST_DIR/cleaned"; }
unset HMD_AUTO_RESTART
export HMD_SUPERVISED=1
export HMD_SUPERVISE_CLEANUP_FN=cleanup_fn
export HMD_UPDATE_PENDING_CMD="$SUP_TEST_DIR/fake-pending"
export HMD_RESTART_GATE_CMD="$SUP_TEST_DIR/fake-gate"
export HMD_CHECKPOINT_CMD="true"
export HMD_RESTART_POLL_S=1
export HMD_RESTART_RECHECK_S=1
export HMD_BACKEND=agy
hmd_supervised_launch agy "$SUP_TEST_DIR/child-agy"
EOF
cat > "$SUP_TEST_DIR/child-agy" <<EOF
#!/usr/bin/env bash
printf '{"session_id":"conv-e2e-7","stop_hook_active":false}\n' \
  | "$BIN/heimdall-restart-request" --pid "\$\$"
sleep 12
EOF
chmod +x "$SUP_TEST_DIR/fake-gate" "$SUP_TEST_DIR/fake-pending" "$SUP_TEST_DIR/fake-hmd" "$SUP_TEST_DIR/child-agy"
SUP_E2E_RC=0
perl -e 'alarm 15; exec @ARGV' -- "$SUP_TEST_DIR/fake-hmd" --backend agy >/dev/null 2>&1 || SUP_E2E_RC=$?
if [ "$SUP_E2E_RC" -eq 0 ] && [ -f "$SUP_TEST_DIR/cleaned" ] \
   && grep -q '^RELAUNCHED:conv-e2e-7:--backend agy$' "$SUP_TEST_DIR/relaunch.txt" 2>/dev/null; then
  ok "hmd_supervised_launch seamlessly restarts and resumes non-Claude (agy) session"
else
  bad "hmd_supervised_launch agy e2e failed" "RC=$SUP_E2E_RC RELAUNCH=$(cat "$SUP_TEST_DIR/relaunch.txt" 2>/dev/null || true)"
fi

# 7e. issue_loop._run_claude_fix dispatches via hmd-exec on non-Claude backend with scrubbed secrets
IL_REPO="$WORK/il-repo"; mkdir -p "$IL_REPO"
cat > "$MULTI_BIN/agy-il-fix" <<'EOF'
#!/usr/bin/env bash
env > ./child-env.txt
printf 'FIXED-BY-AGY\n' > ./fixed.txt
echo "agy-il-fix done"
EOF
chmod +x "$MULTI_BIN/agy-il-fix"
IL_RES="$(cd "$IL_REPO" && HEIMDALL_FIX_WITH_CLAUDE=1 HEIMDALL_FIX_BACKEND=agy \
  HMD_AGY_BIN="$MULTI_BIN/agy-il-fix" GH_TOKEN="secret-gh-token" ANTHROPIC_API_KEY="secret-anth-key" \
  PYTHONPATH="$BIN/lib" python3 - "$IL_REPO" <<'PY'
import json, sys
import issue_loop as il
res = il._run_claude_fix({"number": 1, "title": "Fix bug", "body": "fix it"}, {}, sys.argv[1])
print(json.dumps(res))
PY
)"
if printf '%s' "$IL_RES" | jq -e '.invoked == true and .exit == 0' >/dev/null 2>&1 \
   && [ -f "$IL_REPO/fixed.txt" ] \
   && ! grep -q '^GH_TOKEN=' "$IL_REPO/child-env.txt" \
   && ! grep -q '^ANTHROPIC_API_KEY=' "$IL_REPO/child-env.txt"; then
  ok "issue_loop dispatches non-Claude fix backend cleanly with strict credential scrubbing"
else
  bad "issue_loop non-Claude fix dispatch failed" "RES=$IL_RES"
fi

# 7f. Many-agents invocation on agy: invoke_subagent worktree rules, swarm add overwrite.brief, & parallel session-fork
SUB_BR_OUT="$(printf '{"hookEventName":"PreToolUse","conversationId":"conv-multi-1","cwd":"%s","toolCall":{"name":"invoke_subagent","args":{"TypeName":"self","Role":"Worker","Workspace":"branch","Prompt":"implement module A"}}}\n' "$TEST_REPO" \
  | HMD_MIN_FREE_PCT=0 python3 "$BIN/heimdall-agy-hook" PreToolUse)"
SWARM_OUT="$(printf '{"hookEventName":"PreToolUse","conversationId":"conv-multi-1","cwd":"%s","toolCall":{"name":"swarm","args":{"action":"add","name":"worker","workspace":"branch","tasks":["a","b","c"],"brief":"ship worker shard"}}}\n' "$TEST_REPO" \
  | HMD_MIN_FREE_PCT=0 python3 "$BIN/heimdall-agy-hook" PreToolUse)"
FORK_DIR="$WORK/forks-agy"; mkdir -p "$FORK_DIR"
FORK_OUT="$(HMD_BACKEND=agy HMD_AGY_BIN="$STUBBIN/agy" HEIMDALL_FORK_DIR="$FORK_DIR" PATH="$ISO_PATH" \
  "$BIN/session-fork" wave '[{"id":"w1","prompt":"task 1","role":"hmd:coder"},{"id":"w2","prompt":"task 2","role":"hmd:coder"},{"id":"w3","prompt":"task 3","role":"hmd:coder"}]' 2>"$WORK/fork.err")"
if printf '%s' "$SUB_BR_OUT" | jq -e '.decision == "allow" and (.overwrite.Prompt | contains("Commit early and often in your worktree"))' >/dev/null 2>&1 \
   && printf '%s' "$SWARM_OUT" | jq -e '.decision == "allow" and (.overwrite.brief | contains("[hmd agent rules]"))' >/dev/null 2>&1 \
   && [ "$(cat "$FORK_DIR/status/w1" 2>/dev/null)" = "done" ] \
   && [ "$(cat "$FORK_DIR/status/w2" 2>/dev/null)" = "done" ] \
   && [ "$(cat "$FORK_DIR/status/w3" 2>/dev/null)" = "done" ]; then
  ok "many-agents invocation (invoke_subagent worktree, swarm shards, 3-way session-fork) works on agy"
else
  bad "many-agents invocation failed" "SUB=$SUB_BR_OUT SWARM=$SWARM_OUT FORK=$FORK_OUT W=$(cat "$FORK_DIR/status/w1" "$FORK_DIR/status/w2" "$FORK_DIR/status/w3" 2>/dev/null || true)"
fi

# 7g. Ergonomic `hmd -b agy` & `hmd via agy` + Initiation & Parallel Worker Waves parity across surfaces
INIT_PRE_LOG="$WORK/init-preamble-copy.txt"
cat > "$STUBBIN/agy-init" <<EOF
#!/usr/bin/env bash
if [ -n "\${HEIMDALL_AGY_PREAMBLE_FILE:-}" ] && [ -r "\${HEIMDALL_AGY_PREAMBLE_FILE:-}" ]; then
  cp "\$HEIMDALL_AGY_PREAMBLE_FILE" "$INIT_PRE_LOG"
fi
echo '{"session_id":"conv-via-1","modelName":"flash","result":"VIA-OK","usageMetadata":{"promptTokenCount":5,"candidatesTokenCount":3}}'
EOF
chmod +x "$STUBBIN/agy-init"
VIA_OUT="$(cd "$NOURL_REPO" && PATH="$ISO_PATH" HOME="$WORK/fakehome" HEIMDALL_HOME="$TEST_HOME" \
  HMD_AGY_BIN="$STUBBIN/agy-init" HEIMDALL_AGY_CLI_CONFIG="$AGY_CFG" \
  HEIMDALL_AGY_CONFIG_ROOT="$WORK/fake-agy-root" \
  "$BIN/heimdall" via agy --no-goal "ship parallel task" 2>"$WORK/via.err")"
SH_B_OUT="$(cd "$NOURL_REPO" && PATH="$ISO_PATH" HOME="$WORK/fakehome" HEIMDALL_HOME="$TEST_HOME" \
  HMD_AGY_BIN="$STUBBIN/agy-init" HEIMDALL_AGY_CLI_CONFIG="$AGY_CFG" \
  HEIMDALL_AGY_CONFIG_ROOT="$WORK/fake-agy-root" \
  "$BIN/heimdall" -b agy --no-goal "ship -b task" 2>"$WORK/shb.err")"
HEX_B_OUT="$(PATH="$ISO_PATH" HMD_AGY_BIN="$STUBBIN/agy" STUB_AGY_ARGV="$EXEC_ARGV" \
  "$BIN/hmd-exec" -b agy run -p "short b" 2>/dev/null)"
mkdir -p "$SS_HUD_REPO/.planning"
printf '{"parallelism":{"max_agents":8},"governance":"hierarchical"}\n' > "$SS_HUD_REPO/.planning/settings.json"
# shellcheck source=test/lib/trust-repo.sh
. "$REPO/test/lib/trust-repo.sh"
git -C "$SS_HUD_REPO" init -q   # a repository's settings reach a session once it is trusted (before that: test/repo-trust-session.test.sh)
HOME="$WORK/fakehome" HEIMDALL_HOME="$SS_HUD_HOME" trust_repo "$SS_HUD_REPO" || bad "the scenario's repository could not be trusted"
STANDALONE_SS="$(printf '{"hookEventName":"SessionStart","conversationId":"conv-standalone-1","source":"startup","cwd":"%s"}\n' "$SS_HUD_REPO" \
  | HEIMDALL_HOME="$SS_HUD_HOME" HOME="$WORK/fakehome" HEIMDALL_AGY_CLI_CONFIG="$WORK/ss-agy-cfg.json" \
    python3 "$BIN/heimdall-agy-hook" SessionStart)"
INIT_STAGE="$WORK/init-stage"
python3 "$BIN/heimdall-render-agy" --repo "$REPO" --stage "$INIT_STAGE" >/dev/null
if printf '%s' "$VIA_OUT" | grep -q 'VIA-OK' \
   && printf '%s' "$SH_B_OUT" | grep -q 'VIA-OK' \
   && [ "$HEX_B_OUT" = "AGY-STUB-OK" ] \
   && grep -q 'PARALLEL WORKER WAVES ARE MANDATORY' "$INIT_PRE_LOG" \
   && grep -q 'invoke_subagent' "$INIT_PRE_LOG" \
   && printf '%s' "$STANDALONE_SS" | jq -e '.injectSteps[0].systemMessage.systemMessage | (contains("ALWAYS PARALLEL WORKER WAVES") and contains("session-fork") and contains("flash_lite") and contains("max_agents"))' >/dev/null 2>&1 \
   && grep -q 'Always Parallel Worker Waves' "$INIT_STAGE/rules/AGENTS.md" \
   && grep -q 'HEIMDALL:AGY:PARITY' "$INIT_STAGE/agents/heimdall.md"; then
  ok "hmd via agy / hmd -b agy and all agy initiation & parallel-wave rules work across preamble, hooks, and plugin bundle"
else
  bad "agy invocation / initiation parity failed" "VIA=$VIA_OUT B=$SH_B_OUT HEX=$HEX_B_OUT"
fi

# 7h. First-launch backend chooser, `hmd via <backend> <action>`, --skip-creds, secret filter, caveman token savings, & post-run stub gate across ALL backends
CHOOSER_HOME="$WORK/chooser-home"; mkdir -p "$CHOOSER_HOME"
CHOOSER_CFG="$WORK/chooser-agy.json"
CHOOSER_OUT="$(cd "$NOURL_REPO" && PATH="$MULTI_BIN:$STUBBIN:$ISO_PATH" HOME="$WORK/fakehome" \
  HEIMDALL_HOME="$CHOOSER_HOME" HMD_AGY_BIN="$STUBBIN/agy-init" HMD_CODEX_BIN="$MULTI_BIN/codex" \
  HEIMDALL_AGY_CLI_CONFIG="$CHOOSER_CFG" \
  "$BIN/heimdall" backend select codex 2>&1)"
# First-launch interactive selector (TTY simulation via select.sh's HMD_SELECT_FORCE_TTY=1 test seam)
FL_HOME="$WORK/fl-home"; mkdir -p "$FL_HOME"
FL_REPO="$WORK/fl-repo"; mkdir -p "$FL_REPO/.planning"
git -C "$FL_REPO" init -q 2>/dev/null || true
FL_OUT="$(cd "$FL_REPO" && printf '\033[B\n' | env -u HMD_BACKEND -u HMD_EXEC_BACKEND \
  PATH="$MULTI_BIN:$STUBBIN:$ISO_PATH" HOME="$WORK/fakehome" \
  HEIMDALL_HOME="$FL_HOME" HMD_AGY_BIN="$STUBBIN/agy-init" HMD_CURSOR_BIN="$MULTI_BIN/cursor-agent" \
  HEIMDALL_AGY_CLI_CONFIG="$CHOOSER_CFG" HEIMDALL_AGY_CONFIG_ROOT="$WORK/fake-agy-root" \
  HEIMDALL_NO_INTRO=0 HMD_SELECT_FORCE_TTY=1 \
  "$BIN/heimdall" --no-goal "first launch test" 2>&1 || true)"

# All hmd actions work via `hmd via <backend> <action>` and `hmd -b <backend> <action>`
ACT_CAV="$(cd "$FL_REPO" && PATH="$ISO_PATH" HOME="$WORK/fakehome" HEIMDALL_HOME="$CHOOSER_HOME" \
  "$BIN/heimdall" via agy caveman get 2>&1)"
ACT_VERD="$(cd "$TEST_REPO" && PATH="$ISO_PATH" HOME="$WORK/fakehome" HEIMDALL_HOME="$CHOOSER_HOME" \
  "$BIN/heimdall" -b codex verdict 2>&1 || true)"

# Secret filter blocks pasted API key BEFORE reaching any external backend, and --skip-creds strips tokens
SEC_BIN_CALLED="$WORK/sec-called"
cat > "$MULTI_BIN/codex-sec" <<EOF
#!/usr/bin/env bash
touch "$SEC_BIN_CALLED"
env > "$WORK/skipcreds.env"
echo "codex-sec-ok"
EOF
chmod +x "$MULTI_BIN/codex-sec"
SECRET_SAMPLE="sk-proj-$(printf 'a%.0s' {1..24})"
SEC_RC=0
SEC_ERR="$WORK/sec-block.err"
(cd "$NOURL_REPO" && PATH="$MULTI_BIN:$ISO_PATH" HOME="$WORK/fakehome" HEIMDALL_HOME="$CHOOSER_HOME" \
  HMD_CODEX_BIN="$MULTI_BIN/codex-sec" \
  "$BIN/heimdall" via codex --no-goal "use key $SECRET_SAMPLE" >/dev/null 2>"$SEC_ERR") || SEC_RC=$?
SEC_CALLED_ON_PASTE=0
[ -e "$SEC_BIN_CALLED" ] && SEC_CALLED_ON_PASTE=1
SC_OUT="$(cd "$NOURL_REPO" && PATH="$MULTI_BIN:$ISO_PATH" HOME="$WORK/fakehome" HEIMDALL_HOME="$CHOOSER_HOME" \
  HMD_CODEX_BIN="$MULTI_BIN/codex-sec" OPENAI_API_KEY="drop-me" GH_TOKEN="drop-gh" \
  "$BIN/heimdall" via codex --skip-creds --no-goal "clean prompt" 2>"$WORK/sc.err")"

# Caveman token-savings rules reach external backend prompt/preamble + post-run stub gate catches stub files
STUB_REPO="$WORK/stub-ext-repo"; mkdir -p "$STUB_REPO"
git -C "$STUB_REPO" init -q && git -C "$STUB_REPO" config user.email t@t.io && git -C "$STUB_REPO" config user.name t
printf 'ok = 1\n' > "$STUB_REPO/mod.py"
git -C "$STUB_REPO" add mod.py && git -C "$STUB_REPO" commit -qm init
cat > "$MULTI_BIN/grok-stub" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > ./grok-received.txt
if [ "${MAKE_STUB:-0}" = "1" ]; then
  printf 'def incomplete():\n    raise %sError\n' "NotImplemented" > ./bad_impl.py
else
  printf 'def complete():\n    return 42\n' > ./good_impl.py
fi
echo "grok-done"
EOF
chmod +x "$MULTI_BIN/grok-stub"
STUB_RC=0
STUB_ERR="$WORK/grok-stub.err"
(cd "$STUB_REPO" && PATH="$MULTI_BIN:$ISO_PATH" HOME="$WORK/fakehome" HEIMDALL_HOME="$CHOOSER_HOME" \
  HMD_GROK_BIN="$MULTI_BIN/grok-stub" MAKE_STUB=1 HEIMDALL_FORCE=1 \
  "$BIN/heimdall" -b grok --no-goal "write impl" >/dev/null 2>"$STUB_ERR") || STUB_RC=$?
rm -f "$STUB_REPO/bad_impl.py"
CLEAN_RC=0
(cd "$STUB_REPO" && PATH="$MULTI_BIN:$ISO_PATH" HOME="$WORK/fakehome" HEIMDALL_HOME="$CHOOSER_HOME" \
  HMD_GROK_BIN="$MULTI_BIN/grok-stub" MAKE_STUB=0 HEIMDALL_FORCE=1 \
  "$BIN/heimdall" via grok --no-goal "write real impl" >/dev/null 2>"$WORK/grok-clean.err") || CLEAN_RC=$?

if [ "$(cat "$CHOOSER_HOME/ai-backend" 2>/dev/null)" = "codex" ] \
   && [ -f "$FL_HOME/ai-backend" ] && printf '%s' "$FL_OUT" | grep -q 'First-launch setup'; then
  ok "first-launch interactive chooser & hmd backend select persist choice cleanly"
else
  bad "first-launch chooser failed" "CH=$(cat "$CHOOSER_HOME/ai-backend" 2>/dev/null) CH_OUT=$CHOOSER_OUT FL=$(cat "$FL_HOME/ai-backend" 2>/dev/null)"
fi

if printf '%s' "$ACT_CAV" | grep -q 'ultra' \
   && printf '%s' "$ACT_VERD" | grep -qiE 'verdict|gate|no |HEAD|PASS|FAIL|\{\}'; then
  ok "all hmd actions (caveman, verdict) run cleanly via hmd via/-b <backend>"
else
  bad "hmd via/-b action dispatch failed" "CAV=$ACT_CAV VERD=$ACT_VERD"
fi

if [ "$SEC_RC" -eq 2 ] && [ "$SEC_CALLED_ON_PASTE" -eq 0 ] && grep -q 'blocked a credential paste' "$SEC_ERR" \
   && printf '%s' "$SC_OUT" | grep -q 'codex-sec-ok' \
   && ! grep -qE '^(OPENAI_API_KEY|GH_TOKEN)=' "$WORK/skipcreds.env"; then
  ok "secret filter blocks raw pasted creds pre-wire and --skip-creds strips provider/repo tokens"
else
  bad "secret filter / --skip-creds failed" "SEC_RC=$SEC_RC ERR=$(cat "$SEC_ERR" 2>/dev/null) SC=$SC_OUT"
fi

if [ "$STUB_RC" -eq 2 ] && grep -q 'blocked stub / incomplete code' "$STUB_ERR" \
   && [ "$CLEAN_RC" -eq 0 ] && grep -qiE 'OUTPUT COMPRESSION|ultra|caveman' "$STUB_REPO/grok-received.txt"; then
  ok "token savings (caveman) reach external backends and post-run stub gate catches incomplete code"
else
  bad "external caveman / post-run stub gate failed" "STUB=$STUB_RC CLEAN=$CLEAN_RC GROK=$(head -n 3 "$STUB_REPO/grok-received.txt" 2>/dev/null || true)"
fi

echo "── 8. Statusline formatting, live agy subagents & hmdapp session code wiring ──"
SL_WS="$WORK/sl-agy-ws"; SL_HD="$WORK/sl-agy-home"; SL_HH="$WORK/sl-agy-hmd"; SL_TMP="$WORK/sl-agy-tmp"
mkdir -p "$SL_WS/.heimdall/app" "$SL_HD/.heimdall" "$SL_HH" "$SL_TMP"
printf '{"handle":"rj","seed":"rj","created":0}\n' > "$SL_WS/.heimdall/identity.json"
printf '{"verdict":"pass","passed":3,"total":3}\n' > "$SL_WS/.heimdall/statusline.json"
printf '[{"handle":"nadia","haid":"haid:nadia","verdict":"working","age_seconds":2},{"handle":"arjun","haid":"haid:arjun","verdict":"watching","age_seconds":3}]\n' > "$SL_WS/.heimdall/.roster-cache.json"
: > "$SL_WS/.heimdall/.beat-stamp"
: > "$SL_WS/.heimdall/.wall-cache.json.lock"
chmod 700 "$SL_WS/.heimdall/app" "$SL_HH"

SL_SESS="agy-sl-sess-1"
# SessionStart triggers pair-window cleanly (records session under .heimdall/app/sessions/)
HOME="$SL_HD" HEIMDALL_HOME="$SL_HH" HMD_PAIR_WINDOW=0 HEIMDALL_NO_STATUSLINE=1 HMD_LAUNCHER_PID="$$" \
  "$BIN/heimdall-agy-hook" SessionStart <<<"{\"conversationId\":\"$SL_SESS\",\"cwd\":\"$SL_WS\",\"source\":\"startup\"}" >/dev/null 2>&1 || true
sleep 0.3
if [ -f "$SL_WS/.heimdall/app/sessions/${SL_SESS}.json" ]; then
  ok "agy SessionStart invokes hmd app pair-window and records session"
else
  bad "agy SessionStart did not record app session file"
fi

# Spawn 2 live agy subagents (passing HMD_LAUNCHER_PID=$$ so no dying subshell hides parent liveness)
HMD_TEST_ENV=(env HOME="$SL_HD" HEIMDALL_HOME="$SL_HH" HMD_AGENT_CWD="$SL_WS" HMD_AGENT_LIVE_SLUGS="" HMD_STATUSLINE_TMP="$SL_TMP" HMD_MIN_FREE_PCT=0 HMD_LAUNCHER_PID="$$" COLUMNS=120 TERM=xterm-256color COLORTERM=truecolor HEIMDALL_CP_URL="http://127.0.0.1:1")
"${HMD_TEST_ENV[@]}" "$BIN/heimdall-agy-hook" PreToolUse <<<'{"conversationId":"conv-sl","cwd":"'"$SL_WS"'","toolCall":{"id":"call_s1","name":"invoke_subagent","args":{"TypeName":"coder","Role":"Backend","Model":"flash","Prompt":"Build real module cleanly"}}}' >/dev/null
"${HMD_TEST_ENV[@]}" "$BIN/heimdall-agy-hook" PreToolUse <<<'{"conversationId":"conv-sl","cwd":"'"$SL_WS"'","toolCall":{"id":"call_s2","name":"invoke_subagent","args":{"TypeName":"reviewer","Role":"Reviewer","Model":"pro","Prompt":"Review code carefully"}}}' >/dev/null
"${HMD_TEST_ENV[@]}" "$BIN/heimdall-agy-hook" PostToolUse <<<'{"conversationId":"conv-sl","cwd":"'"$SL_WS"'","toolCall":{"id":"call_s2","name":"invoke_subagent","args":{"TypeName":"reviewer"}},"toolResponse":"conversationId: 22222222-3333-4444-5555-666666666666"}' >/dev/null
AGY_CNT="$("${HMD_TEST_ENV[@]}" "$BIN/heimdall-agents" count)"
AGY_HUD="$("${HMD_TEST_ENV[@]}" python3 "$REPO/sentinels/hmd-statusline.py" --color --host-boundary <<<"{\"cwd\":\"$SL_WS\",\"antigravity\":true,\"modelName\":\"Antigravity\",\"duration_ms\":95000}")"
AGY_MONO="$("${HMD_TEST_ENV[@]}" python3 "$REPO/sentinels/hmd-statusline.py" --no-color --host-boundary <<<"{\"cwd\":\"$SL_WS\",\"antigravity\":true,\"modelName\":\"Antigravity\"}")"
AGY_ROW2_STRIP="$(printf '%s\n' "$AGY_HUD" | sed -n '2p' | python3 -c 'import sys,re; print(re.sub(r"\033\[[0-9;]*m","",sys.stdin.read()))')"
if [ "$AGY_CNT" = "2" ] && printf '%s' "$AGY_HUD" | grep -q 'swarm 2' && printf '%s' "$AGY_HUD" | grep -q '\[flash\]' && printf '%s' "$AGY_HUD" | grep -q '1m35s'; then
  ok "live agy subagents visible in heimdall-agents count (2) and statusline swarm/duration"
else
  bad "agy live subagent / duration statusline visibility failed" "CNT=$AGY_CNT HUD=$AGY_HUD"
fi
if printf '%s' "$AGY_ROW2_STRIP" | grep -q 'CTX unavailable' && printf '%s' "$AGY_ROW2_STRIP" | grep -q '▄▄▄▄' && printf '%s' "$AGY_MONO" | grep -q '|o    o|'; then
  ok "Row 2 CTX unavailable preserves team wall strips and mono mode shows ASCII owl sigil"
else
  bad "Row 2 CTX unavailable or mono sigil formatting regression" "R2=$AGY_ROW2_STRIP"
fi
"${HMD_TEST_ENV[@]}" "$BIN/heimdall-agy-hook" Stop <<<'{"conversationId":"22222222-3333-4444-5555-666666666666","cwd":"'"$SL_WS"'"}' >/dev/null
AGY_CNT_AFTER="$("${HMD_TEST_ENV[@]}" "$BIN/heimdall-agents" count)"
"${HMD_TEST_ENV[@]}" "$BIN/heimdall-agy-hook" PostToolUse <<<'{"conversationId":"conv-sl","cwd":"'"$SL_WS"'","toolCall":{"id":"call_k","name":"manage_subagents","args":{"Action":"kill_all"}}}' >/dev/null
AGY_CNT_ZERO="$("${HMD_TEST_ENV[@]}" "$BIN/heimdall-agents" count)"
if [ "$AGY_CNT_AFTER" = "1" ] && [ "$AGY_CNT_ZERO" = "0" ]; then
  ok "child Stop and manage_subagents kill_all cleanly retire agy subagent entries"
else
  bad "agy subagent retirement counts wrong" "AFTER=$AGY_CNT_AFTER ZERO=$AGY_CNT_ZERO"
fi

echo "── 8b. Cross-backend save / auto-checkpoint resume ─────────────────────────────"
CB_ROOT="$(mktemp -d)"
CB_HOME="$CB_ROOT/home"
CB_HH="$CB_ROOT/hmd_home"
CB_WS="$CB_ROOT/repo"
CB_STUB="$CB_ROOT/stubs"
CB_CLOG="$CB_ROOT/claude.log"
CB_ALOG="$CB_ROOT/agy.log"
mkdir -p "$CB_HOME" "$CB_HH" "$CB_WS/.planning" "$CB_STUB"
touch "$CB_HH/setup-done"
git -C "$CB_WS" init -q
HOME="$CB_HOME" HEIMDALL_HOME="$CB_HH" trust_repo "$CB_WS"
git -C "$CB_WS" config user.email "cb@test.local"
git -C "$CB_WS" config user.name "CB Test"
printf 'hello\n' > "$CB_WS/README.md"
git -C "$CB_WS" add README.md
git -C "$CB_WS" commit -qm "init" --no-verify

cat > "$CB_STUB/claude" <<'EOF'
#!/bin/sh
{ printf 'ARGV:'; for a in "$@"; do printf ' [%s]' "$a"; done; printf '\n'; } >> "${CB_CLOG:-/dev/null}"
for a in "$@"; do
  if [ -n "${prev_is_prompt_file:-}" ] && [ -f "$a" ]; then
    cp "$a" "${CB_CLOG}.preamble"
    prev_is_prompt_file=""
  elif [ "$a" = "--append-system-prompt-file" ]; then
    prev_is_prompt_file=1
  fi
done
case "$1" in agents) printf '[]\n'; exit 0 ;; esac
exit 0
EOF
cat > "$CB_STUB/agy" <<'EOF'
#!/bin/sh
{ printf 'ARGV:'; for a in "$@"; do printf ' [%s]' "$a"; done; printf '\n'; } >> "${CB_ALOG:-/dev/null}"
[ -n "${HEIMDALL_AGY_PREAMBLE_FILE:-}" ] && [ -f "${HEIMDALL_AGY_PREAMBLE_FILE}" ] && cp "${HEIMDALL_AGY_PREAMBLE_FILE}" "${CB_ALOG}.preamble"
exit 0
EOF
chmod +x "$CB_STUB/claude" "$CB_STUB/agy"

# Case A: /hmd:save in Claude Code -> resume via `hmd via agy --resume`
printf '{"goal":{"condition":"ship cross-backend resume"}}\n' > "$CB_WS/.planning/settings.json"
(
  cd "$CB_WS" && \
  env HOME="$CB_HOME" HEIMDALL_HOME="$CB_HH" CLAUDE_CODE_SESSION_ID="cc-save-1" HMD_BACKEND="claude-code" \
    "$BIN/heimdall-continue" write --repo "$CB_WS" --no-compact >/dev/null 2>&1 <<'NOTE'
goal: ship cross-backend resume
next: verify agy picks up Claude CONTINUE.md and CHECKPOINT.md without --continue
decision: store backend ownership under HEIMDALL_HOME/handoff
NOTE
)
: > "$CB_ALOG"; rm -f "${CB_ALOG}.preamble"
(
  cd "$CB_WS" && \
  env -i PATH="$CB_STUB:$PATH" HOME="$CB_HOME" HEIMDALL_HOME="$CB_HH" TERM=dumb \
    HEIMDALL_NO_INTRO=1 HEIMDALL_NO_UPDATE_CHECK=1 HEIMDALL_NO_REUSE_METRIC=1 \
    HEIMDALL_NO_AGY_SIDECAR=1 HEIMDALL_NO_STATUSLINE=1 HMD_RELAUNCH_QUIET=1 \
    HMD_SKIP_CREDS=1 HEIMDALL_DEFAULT_CP_URL="http://127.0.0.1:1" \
    CB_CLOG="$CB_CLOG" CB_ALOG="$CB_ALOG" \
    "$BIN/heimdall" via agy --resume >/dev/null 2>&1 || true
)
if [ -s "$CB_ALOG" ] && ! grep -q '\[--continue\]' "$CB_ALOG" && [ -f "${CB_ALOG}.preamble" ] \
   && grep -q 'verify agy picks up Claude CONTINUE.md' "${CB_ALOG}.preamble" \
   && grep -q 'CROSS-BACKEND HANDOFF: Previous claude-code' "${CB_ALOG}.preamble" \
   && grep -q '/goal ship cross-backend resume' "${CB_ALOG}.preamble"; then
  ok "Claude /hmd:save resumes cleanly in hmd via agy --resume without --continue, carrying CONTINUE.md + CHECKPOINT.md + /goal"
else
  bad "Claude -> agy cross-backend resume failed" "ALOG=$(cat "$CB_ALOG" 2>/dev/null) PRE=$(head -c 200 "${CB_ALOG}.preamble" 2>/dev/null)"
fi

# Case B: auto-checkpoint in agy -> resume via `hmd --resume` on Claude Code (no Claude transcript on disk)
(
  cd "$CB_WS" && \
  env HOME="$CB_HOME" HEIMDALL_HOME="$CB_HH" ANTIGRAVITY_CONVERSATION_ID="agy-ckpt-2" HMD_BACKEND="agy" \
    "$BIN/heimdall-checkpoint" write "$CB_WS" >/dev/null 2>&1
)
: > "$CB_CLOG"; rm -f "${CB_CLOG}.preamble"
(
  cd "$CB_WS" && \
  env -i PATH="$CB_STUB:$PATH" HOME="$CB_HOME" HEIMDALL_HOME="$CB_HH" TERM=dumb \
    ANTHROPIC_API_KEY="sk-ant-cb-test" HEIMDALL_NO_INTRO=1 HEIMDALL_NO_UPDATE_CHECK=1 \
    HEIMDALL_NO_REUSE_METRIC=1 HEIMDALL_NO_STATUSLINE=1 HMD_RELAUNCH_QUIET=1 \
    HEIMDALL_DEFAULT_CP_URL="http://127.0.0.1:1" CB_CLOG="$CB_CLOG" CB_ALOG="$CB_ALOG" \
    "$BIN/heimdall" --resume >/dev/null 2>&1 || true
)
if [ -s "$CB_CLOG" ] && ! grep -q '\[--continue\]' "$CB_CLOG" && [ -f "${CB_CLOG}.preamble" ] \
   && grep -q 'CROSS-BACKEND HANDOFF: Previous agy' "${CB_CLOG}.preamble" \
   && grep -q 'CHECKPOINT.md' "${CB_CLOG}.preamble"; then
  ok "agy auto-checkpoint resumes cleanly in hmd --resume (Claude Code) without crashing on --continue"
else
  bad "agy -> Claude cross-backend resume failed" "CLOG=$(cat "$CB_CLOG" 2>/dev/null) PRE=$(head -c 200 "${CB_CLOG}.preamble" 2>/dev/null)"
fi

# Case C: agy SessionStart direct hook consumes unconsumed Claude /hmd:save handoff once
(
  cd "$CB_WS" && \
  env HOME="$CB_HOME" HEIMDALL_HOME="$CB_HH" CLAUDE_CODE_SESSION_ID="cc-save-2" HMD_BACKEND="claude-code" \
    "$BIN/heimdall-continue" write --repo "$CB_WS" --no-compact >/dev/null 2>&1 <<'NOTE'
goal: direct agy hook handoff
next: check SessionStart injects CONTINUE.md across backends
decision: agy-session-once-marker-77
NOTE
)
HOOK_SS_OUT="$(HOME="$CB_HOME" HEIMDALL_HOME="$CB_HH" HEIMDALL_NO_STATUSLINE=1 HMD_PAIR_WINDOW=0 \
  "$BIN/heimdall-agy-hook" SessionStart <<<"{\"conversationId\":\"agy-direct-3\",\"cwd\":\"$CB_WS\",\"source\":\"startup\"}" 2>/dev/null || true)"
HOOK_SS_SECOND="$(HOME="$CB_HOME" HEIMDALL_HOME="$CB_HH" HEIMDALL_NO_STATUSLINE=1 HMD_PAIR_WINDOW=0 \
  "$BIN/heimdall-agy-hook" SessionStart <<<"{\"conversationId\":\"agy-direct-3b\",\"cwd\":\"$CB_WS\",\"source\":\"startup\"}" 2>/dev/null || true)"
if printf '%s' "$HOOK_SS_OUT" | grep -q 'agy-session-once-marker-77' \
   && ! printf '%s' "$HOOK_SS_SECOND" | grep -q 'agy-session-once-marker-77' \
   && printf '%s' "$HOOK_SS_SECOND" | grep -q 'check SessionStart injects CONTINUE.md across backends'; then
  ok "native agy SessionStart injects unconsumed cross-backend CONTINUE.md once while keeping CHECKPOINT"
else
  bad "native agy SessionStart cross-backend handoff failed"
fi

echo "── 8c. Legacy Claude context, older sessions, memory, & stale CONTINUE.md ──"
LG_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/hmd-legacy-ctx.XXXXXX")"
LG_HOME="$LG_ROOT/home"
LG_HH="$LG_ROOT/hhome"
LG_WS="$LG_ROOT/fret-like"
LG_SLUG="$(python3 -c 'import os,re,sys; print(re.sub(r"[^A-Za-z0-9]","-",os.path.realpath(sys.argv[1])))' "$LG_WS" 2>/dev/null || true)"
mkdir -p "$LG_HOME" "$LG_HH" "$LG_WS/.planning/journal" "$LG_WS/.claude/rules" "$LG_WS/.claude/agent-memory/hmd-heimdall"
[ -n "$LG_SLUG" ] || LG_SLUG="$(printf '%s' "$LG_WS" | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$LG_HOME/.claude/projects/$LG_SLUG/memory"
touch "$LG_HH/setup-done"
git -C "$LG_WS" init -q
HOME="$LG_HOME" HEIMDALL_HOME="$LG_HH" trust_repo "$LG_WS"
git -C "$LG_WS" config user.email "lg@test.local"
git -C "$LG_WS" config user.name "LG Test"
printf 'base\n' > "$LG_WS/README.md"
git -C "$LG_WS" add README.md
git -C "$LG_WS" commit -qm "init" --no-verify

# Legacy repo written by Claude (no handoff/<hash>.json yet!):
# 1) Long >100-line CHECKPOINT.md with human TL;DR / Resume Instructions below auto-checkpoint
{
  printf '<!-- heimdall-auto-checkpoint:begin -->\n'
  printf '## Auto-checkpoint\n- **Branch:** master\n### Open agents (5)\n'
  for n in 1 2 3 4 5; do printf '%s\n' "- \`agent-$n\` agent — \"task $n\""; done
  for n in $(seq 1 95); do printf '%s\n' "# filler-line-$n"; done
  printf '<!-- heimdall-auto-checkpoint:end -->\n\n'
  printf '# Checkpoint\n## TL;DR\nLEGACY-CKPT-TLDR-91\n## Resume Instructions\nLEGACY-RESUME-INSTR-92\n'
} > "$LG_WS/.planning/CHECKPOINT.md"
printf '# State\nLEGACY-STATE-WAVE3-93\n' > "$LG_WS/.planning/STATE.md"
printf '{"goal":{"condition":"LEGACY-GOAL-SHIP-94"}}\n' > "$LG_WS/.planning/settings.json"
printf '# Repo Claude Rules\nNEVER-USE-PEBBLE-95\nAPI_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz0123456789ABCDEF\n' > "$LG_WS/CLAUDE.md"
printf 'RULE-IOS-LOCK-96\n' > "$LG_WS/.claude/rules/ios.md"
printf -- '- [Publishing] bundle club.fret.app MEMORY-AGENT-97\n' > "$LG_WS/.claude/agent-memory/hmd-heimdall/MEMORY.md"
printf -- '- User proj memory MEMORY-PROJ-98\n' > "$LG_HOME/.claude/projects/$LG_SLUG/memory/MEMORY.md"
printf '# Journal 2026-11-27\nLEGACY-JOURNAL-99\n' > "$LG_WS/.planning/journal/2026-11-27.md"
printf '{"type":"user","entrypoint":"cli","gitBranch":"lane/v163","message":{"role":"user","content":"LEGACY-SESSION-PROMPT-100"}}\n{"type":"last-prompt","lastPrompt":"LEGACY-LAST-PROMPT-101"}\n' \
  > "$LG_HOME/.claude/projects/$LG_SLUG/6d117238-87af-479a-8028-245c26e2495f.jsonl"
# Symlink escape inside .claude/rules must never be read
ln -s /etc/hosts "$LG_WS/.claude/rules/escape.md"

# Unconsumed proven CONTINUE.md from 3 days ago (259200s old > 30m compact window)
OLD_TS=$(( $(date +%s) - 259200 ))
(
  cd "$LG_WS" && \
  env HOME="$LG_HOME" HEIMDALL_HOME="$LG_HH" CLAUDE_CODE_SESSION_ID="cc-old-1" HMD_BACKEND="claude-code" \
    "$BIN/heimdall-continue" write --repo "$LG_WS" --no-compact >/dev/null 2>&1 <<'NOTE'
goal: LEGACY-GOAL-SHIP-94
next: STALE-CONTINUE-NEXT-102
decision: STALE-CONTINUE-DECISION-103
NOTE
)
# Age CONTINUE.md + provenance record back 3 days without touching CHECKPOINT.md edits above
# (first restore our >100-line CHECKPOINT.md after heimdall-continue write rewrote it)
python3 - "$LG_WS" "$LG_HH" "$OLD_TS" <<'PY'
import hashlib, json, os, re, sys
root, hhome, old_ts = os.path.realpath(sys.argv[1]), sys.argv[2], int(sys.argv[3])
cpath = os.path.join(root, ".planning", "CONTINUE.md")
txt = open(cpath, "r", encoding="utf-8").read()
m = re.search(r"id=([0-9a-f]{8})", txt)
hid = m.group(1) if m else "deadbeef"
txt = re.sub(r"written_ts=[0-9]+", f"written_ts={old_ts}", txt, count=1)
open(cpath, "w", encoding="utf-8").write(txt)
rname = hashlib.sha256(os.fsencode(root)).hexdigest()[:16] + ".json"
rpath = os.path.join(hhome, "continue", rname)
rec = json.load(open(rpath, "r", encoding="utf-8"))
rec["written_ts"] = old_ts
open(rpath, "w", encoding="utf-8").write(json.dumps(rec, sort_keys=True))
# Also clear handoff/<hash>.json to simulate an older Claude repo before handoff ledger existed
hpath = os.path.join(hhome, "handoff", rname)
if os.path.exists(hpath):
    os.unlink(hpath)
PY
{
  printf '<!-- heimdall-auto-checkpoint:begin -->\n'
  printf '## Auto-checkpoint\n- **Branch:** master\n'
  for n in $(seq 1 95); do printf '%s\n' "# filler-line-$n"; done
  printf '<!-- heimdall-auto-checkpoint:end -->\n\n'
  printf '# Checkpoint\n## TL;DR\nLEGACY-CKPT-TLDR-91\n## Resume Instructions\nLEGACY-RESUME-INSTR-92\n'
} > "$LG_WS/.planning/CHECKPOINT.md"

# Compact injection still refuses 3-day-old CONTINUE.md, while handoff injects it
OLD_COMPACT_OUT="$(HOME="$LG_HOME" HEIMDALL_HOME="$LG_HH" "$BIN/heimdall-continue" inject --repo "$LG_WS" --source compact 2>/dev/null || true)"
LG_SS_OUT="$(HOME="$LG_HOME" HEIMDALL_HOME="$LG_HH" HEIMDALL_NO_STATUSLINE=1 HMD_PAIR_WINDOW=0 \
  "$BIN/heimdall-agy-hook" SessionStart <<<"{\"conversationId\":\"agy-legacy-1\",\"cwd\":\"$LG_WS\",\"source\":\"startup\"}" 2>/dev/null || true)"
: > "$CB_ALOG"; rm -f "${CB_ALOG}.preamble"
(
  cd "$LG_WS" && \
  env -i PATH="$CB_STUB:$PATH" HOME="$LG_HOME" HEIMDALL_HOME="$LG_HH" TERM=dumb \
    HEIMDALL_NO_INTRO=1 HEIMDALL_NO_UPDATE_CHECK=1 HEIMDALL_NO_REUSE_METRIC=1 \
    HEIMDALL_NO_AGY_SIDECAR=1 HEIMDALL_NO_STATUSLINE=1 HMD_RELAUNCH_QUIET=1 \
    HMD_SKIP_CREDS=1 HEIMDALL_DEFAULT_CP_URL="http://127.0.0.1:1" \
    CB_ALOG="$CB_ALOG" "$BIN/heimdall" via agy --resume >/dev/null 2>&1 || true
)

if [ -z "$OLD_COMPACT_OUT" ] \
   && printf '%s' "$LG_SS_OUT" | grep -q 'LEGACY-CKPT-TLDR-91' \
   && printf '%s' "$LG_SS_OUT" | grep -q 'LEGACY-RESUME-INSTR-92' \
   && printf '%s' "$LG_SS_OUT" | grep -q 'LEGACY-STATE-WAVE3-93' \
   && printf '%s' "$LG_SS_OUT" | grep -q 'LEGACY-GOAL-SHIP-94' \
   && printf '%s' "$LG_SS_OUT" | grep -q 'NEVER-USE-PEBBLE-95' \
   && printf '%s' "$LG_SS_OUT" | grep -q 'RULE-IOS-LOCK-96' \
   && printf '%s' "$LG_SS_OUT" | grep -q 'MEMORY-AGENT-97' \
   && printf '%s' "$LG_SS_OUT" | grep -q 'MEMORY-PROJ-98' \
   && printf '%s' "$LG_SS_OUT" | grep -q 'LEGACY-JOURNAL-99' \
   && printf '%s' "$LG_SS_OUT" | grep -q 'LEGACY-LAST-PROMPT-101' \
   && printf '%s' "$LG_SS_OUT" | grep -q 'STALE-CONTINUE-DECISION-103' \
   && ! printf '%s' "$LG_SS_OUT" | grep -q 'ghp_abcdefghijklmnopqrstuvwxyz0123456789ABCDEF' \
   && ! printf '%s' "$LG_SS_OUT" | grep -q '127.0.0.1' \
   && [ -f "${CB_ALOG}.preamble" ] \
   && grep -q 'LEGACY-RESUME-INSTR-92' "${CB_ALOG}.preamble" \
   && grep -q 'LEGACY-LAST-PROMPT-101' "${CB_ALOG}.preamble" \
   && grep -q 'NEVER-USE-PEBBLE-95' "${CB_ALOG}.preamble"; then
  ok "agy loads long checkpoints, STATE.md, CLAUDE.md, rules, Claude memory, older sessions, journal, /goal, and stale unconsumed CONTINUE.md (secret-redacted + symlink-safe)"
else
  bad "legacy Claude/checkpoint context loading failed in agy" "COMPACT=$OLD_COMPACT_OUT HAS_P=$(test -f "${CB_ALOG}.preamble" && echo yes || echo no)"
fi

# Resumed conversation where SessionStart never ran injects context once on PreInvocation
RES_PI_1="$(HOME="$LG_HOME" HEIMDALL_HOME="$LG_HH" HEIMDALL_NO_STATUSLINE=1 HMD_PAIR_WINDOW=0 \
  "$BIN/heimdall-agy-hook" PreInvocation <<<"{\"conversationId\":\"agy-resumed-no-ss\",\"cwd\":\"$LG_WS\",\"invocationNum\":1,\"lastUserInput\":\"understand project context\"}" 2>/dev/null || true)"
RES_PI_2="$(HOME="$LG_HOME" HEIMDALL_HOME="$LG_HH" HEIMDALL_NO_STATUSLINE=1 HMD_PAIR_WINDOW=0 \
  "$BIN/heimdall-agy-hook" PreInvocation <<<"{\"conversationId\":\"agy-resumed-no-ss\",\"cwd\":\"$LG_WS\",\"invocationNum\":2,\"lastUserInput\":\"follow up question\"}" 2>/dev/null || true)"
if printf '%s' "$RES_PI_1" | grep -q 'LEGACY-LAST-PROMPT-101' \
   && printf '%s' "$RES_PI_1" | grep -q 'LEGACY-RESUME-INSTR-92' \
   && ! printf '%s' "$RES_PI_2" | grep -q 'LEGACY-LAST-PROMPT-101'; then
  ok "PreInvocation fallback injects project + older Claude context once when resuming a session without SessionStart"
else
  bad "PreInvocation fallback for resumed agy sessions failed" "PI1_HAS=$(printf '%s' "$RES_PI_1" | grep -c LEGACY-LAST-PROMPT-101 || true) PI2_HAS=$(printf '%s' "$RES_PI_2" | grep -c LEGACY-LAST-PROMPT-101 || true)"
fi

# --resume --list & targeting an older Claude session ID by prefix for agy
LIST_OUT="$(cd "$LG_WS" && env -i PATH="$CB_STUB:$PATH" HOME="$LG_HOME" HEIMDALL_HOME="$LG_HH" TERM=dumb \
  HEIMDALL_NO_INTRO=1 HEIMDALL_NO_UPDATE_CHECK=1 HEIMDALL_NO_REUSE_METRIC=1 \
  HEIMDALL_DEFAULT_CP_URL="http://127.0.0.1:1" "$BIN/heimdall" via agy --resume --list 2>/dev/null || true)"
CLAUDE_SID_PREFIX="$(HOME="$LG_HOME" python3 -I -B "$BIN/lib/hmd_agy_context.py" --list-sessions --repo "$LG_WS" --json 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d[0]["native_id"][:8] if d else "")' 2>/dev/null || true)"
: > "$CB_ALOG"; rm -f "${CB_ALOG}.preamble"
(
  cd "$LG_WS" && \
  env -i PATH="$CB_STUB:$PATH" HOME="$LG_HOME" HEIMDALL_HOME="$LG_HH" TERM=dumb \
    HEIMDALL_NO_INTRO=1 HEIMDALL_NO_UPDATE_CHECK=1 HEIMDALL_NO_REUSE_METRIC=1 \
    HEIMDALL_NO_AGY_SIDECAR=1 HEIMDALL_NO_STATUSLINE=1 HMD_RELAUNCH_QUIET=1 \
    HMD_SKIP_CREDS=1 HEIMDALL_DEFAULT_CP_URL="http://127.0.0.1:1" \
    CB_ALOG="$CB_ALOG" "$BIN/heimdall" via agy --resume "claude:${CLAUDE_SID_PREFIX}" >/dev/null 2>&1 || true
)
if printf '%s' "$LIST_OUT" | grep -q "${CLAUDE_SID_PREFIX:-__missing__}" \
   && printf '%s' "$LIST_OUT" | grep -q 'LEGACY-LAST-PROMPT-101' \
   && [ -s "$CB_ALOG" ] && ! grep -q '\[--conversation\]' "$CB_ALOG" && ! grep -q '\[--continue\]' "$CB_ALOG" \
   && ! grep -q 'LEGACY-RESUME-INSTR-92' "$CB_ALOG" \
   && [ -f "${CB_ALOG}.preamble" ] && grep -q 'CLAUDE SESSION RESUME:' "${CB_ALOG}.preamble"; then
  ok "hmd via agy --resume --list and --resume <claude-id> resolve older Claude sessions cleanly without raw preamble in -i"
else
  bad "Claude session listing/targeting in hmd --resume failed" "PRE=$CLAUDE_SID_PREFIX LIST=$LIST_OUT ALOG=$(cat "$CB_ALOG" 2>/dev/null)"
fi

echo "── 8d. This repo's sessions from every backend: Claude Code + Cursor CLI + Antigravity ──"
# Fixtures for each backend live under a fake HOME; the real ~/.claude, ~/.cursor, ~/.gemini and ~/.codex are never read.
# Cursor and agy formats are the ones verified on real files (see bin/lib/hmd_backend_sessions.py). Codex and Grok have no
# verified format, so they are skipped and the loader must say so.
MB_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/hmd-multi-backend.XXXXXX")"
MB_HOME="$MB_ROOT/home"
MB_HH="$MB_ROOT/hhome"
MB_REPO="$MB_ROOT/repo"
MB_OTHER="$MB_ROOT/other-repo"
MB_SPACED="$MB_ROOT/spaced dir"
MB_STUB="$MB_ROOT/stubs"
MB_ALOG="$MB_ROOT/agy.log"
mkdir -p "$MB_HOME" "$MB_HH" "$MB_ROOT/tmp" "$MB_REPO" "$MB_OTHER" "$MB_SPACED" "$MB_STUB"
touch "$MB_HH/setup-done"
git -C "$MB_REPO" init -q
git -C "$MB_REPO" config user.email "mb@test.local"
git -C "$MB_REPO" config user.name "MB Test"
printf 'hello\n' > "$MB_REPO/README.md"
git -C "$MB_REPO" add README.md
git -C "$MB_REPO" commit -qm "init" --no-verify
cat > "$MB_STUB/agy" <<'EOF'
#!/bin/sh
{ printf 'ARGV:'; for a in "$@"; do printf ' [%s]' "$a"; done; printf '\n'; } >> "${MB_ALOG:-/dev/null}"
[ -n "${HEIMDALL_AGY_PREAMBLE_FILE:-}" ] && [ -f "${HEIMDALL_AGY_PREAMBLE_FILE}" ] && cp "${HEIMDALL_AGY_PREAMBLE_FILE}" "${MB_ALOG}.preamble"
[ "$1" = "conversations" ] && [ "$2" = "list" ] && echo "NATIVE-AGY-LIST-STUB-ROW"
exit 0
EOF
chmod +x "$MB_STUB/agy"

python3 -I - "$MB_ROOT" "$MB_HOME" "$MB_REPO" "$MB_OTHER" "$MB_SPACED" <<'PY'
import hashlib, json, os, re, shutil, sqlite3, sys, time

root, home, repo, other, spaced = sys.argv[1:6]
T0 = 1796000000
SECRET = "ghp_" + "abcdefghijklmnopqrstuvwxyz0123456789ABCDEF"
ID = {
    "claude": "6a6a6a6a-1111-4111-8111-aaaaaaaaaaaa",
    "claude_foreign": "6b6b6b6b-1111-4111-8111-aaaaaaaaaaaa",
    "cursor_wal": "c0c0c0c0-2222-4222-8222-bbbbbbbbbbbb",
    "cursor_plain": "c1c1c1c1-2222-4222-8222-bbbbbbbbbbbb",
    "cursor_noconv": "c2c2c2c2-2222-4222-8222-bbbbbbbbbbbb",
    "cursor_collide": "c3c3c3c3-2222-4222-8222-bbbbbbbbbbbb",
    "cursor_symlink": "c4c4c4c4-2222-4222-8222-bbbbbbbbbbbb",
    "cursor_foreign": "c5c5c5c5-2222-4222-8222-bbbbbbbbbbbb",
    "agy_a": "a1a1a1a1-3333-4333-8333-cccccccccccc",
    "agy_sub": "a2a2a2a2-3333-4333-8333-cccccccccccc",
    "agy_foreign": "a3a3a3a3-3333-4333-8333-cccccccccccc",
    "agy_hist": "6a6a6a6a-9999-4999-8999-ffffffffffff",  # shares the 8-character prefix of the Claude id on purpose
    "agy_spaced": "a5a5a5a5-3333-4333-8333-cccccccccccc",
}


def varint(n):
    out = bytearray()
    while True:
        low = n & 0x7F
        n >>= 7
        out.append(low | (0x80 if n else 0))
        if not n:
            return bytes(out)


def md5_dir(path):
    return hashlib.md5(os.path.realpath(path).encode()).hexdigest()


def blob(role, content):
    return json.dumps({"role": role, "content": content}, separators=(",", ":")).encode()


def user_turn(text):
    return blob("user", [{"type": "text", "text": "<timestamp>Tue</timestamp>\n<user_query>\n%s\n</user_query>" % text}])


def reply(text):
    return blob("assistant", [{"type": "text", "text": text}])


def conversation(first, middle, last, final):
    return [
        blob("system", "You are a coding assistant."),
        blob("user", "<user_info>OS darwin</user_info>"),
        user_turn(first),
        blob("assistant", [{"type": "redacted-reasoning", "data": "xx"}, {"type": "tool-call", "toolCallId": "t1", "toolName": "Read", "args": {}}]),
        blob("tool", [{"type": "tool-result", "toolCallId": "t1", "result": "TOOL-RESULT-SHOULD-NOT-APPEAR"}]),
        reply(middle),
        user_turn(last),
        reply(final),
    ]


def build_store(chat_dir, messages, wal):
    scratch = os.path.join(root, "build-" + os.path.basename(chat_dir))
    os.makedirs(scratch)
    db = os.path.join(scratch, "store.db")
    con = sqlite3.connect(db)
    if wal:  # keep every row in the -wal, as a live Cursor session does until its next checkpoint
        con.execute("PRAGMA journal_mode=WAL")
        con.execute("PRAGMA wal_autocheckpoint=0")
    con.execute("CREATE TABLE blobs (id TEXT PRIMARY KEY, data BLOB)")
    con.execute("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT)")
    ids = []
    for data in messages:
        ids.append(hashlib.sha256(data).hexdigest())
        con.execute("INSERT OR REPLACE INTO blobs VALUES (?, ?)", (ids[-1], data))
    uri = ("file://" + repo).encode()
    root_blob = (
        b"".join(b"\x0a\x20" + bytes.fromhex(i) for i in ids)  # field 1: one sha256 per message, in order
        + b"\x2a" + varint(302) + b"p" * 302                    # field 5: a two-byte length must parse
        + b"\x4a" + varint(len(uri)) + uri                      # field 9: workspace uri
        + b"\xd0\x01" + varint(T0 * 1000)                       # field 26: varint timestamp
    )
    root_id = hashlib.sha256(root_blob).hexdigest()
    con.execute("INSERT INTO blobs VALUES (?, ?)", (root_id, root_blob))
    old_root = b"\x0a\x20" + hashlib.sha256(b"older root").digest()  # a root the store no longer points at
    con.execute("INSERT INTO blobs VALUES (?, ?)", (hashlib.sha256(old_root).hexdigest(), old_root))
    meta = {"agentId": os.path.basename(chat_dir), "latestRootBlobId": root_id, "name": "New Agent", "mode": "default", "createdAt": T0 * 1000}
    con.execute("INSERT INTO meta VALUES ('0', ?)", (json.dumps(meta).encode().hex(),))
    con.commit()
    if wal:
        for suffix in ("", "-wal"):
            shutil.copy(db + suffix, os.path.join(chat_dir, "store.db" + suffix))
        assert os.path.getsize(os.path.join(chat_dir, "store.db-wal")) > 0, "WAL fixture must hold uncheckpointed rows"
    con.close()
    if not wal:
        shutil.copy(db, os.path.join(chat_dir, "store.db"))


def write_chat(base, chat_id, cwd, messages=None, updated=T0, has_conversation=True, wal=False):
    chat_dir = os.path.join(base, chat_id)
    os.makedirs(chat_dir)
    meta = {"schemaVersion": 1, "createdAtMs": int((updated - 60) * 1000), "hasConversation": has_conversation, "updatedAtMs": int(updated * 1000), "cwd": cwd}
    with open(os.path.join(chat_dir, "meta.json"), "w") as fh:
        json.dump(meta, fh)
    if messages is not None:
        build_store(chat_dir, messages, wal)
    return chat_dir


def write_claude(project, sid, first, last, mtime):
    project_dir = os.path.join(home, ".claude", "projects", re.sub(r"[^A-Za-z0-9]", "-", os.path.realpath(project)))
    os.makedirs(project_dir, exist_ok=True)
    path = os.path.join(project_dir, sid + ".jsonl")
    with open(path, "w") as fh:
        for rec in (
            {"type": "user", "entrypoint": "cli", "gitBranch": "main", "message": {"role": "user", "content": first}},
            {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": "CLAUDE-REPLY-102"}]}},
            {"type": "last-prompt", "lastPrompt": last},
        ):
            fh.write(json.dumps(rec) + "\n")
    os.utime(path, (mtime, mtime))


# Claude Code: this repo's session and a foreign repo's
write_claude(repo, ID["claude"], "CLAUDE-FIRST-PROMPT-101", "CLAUDE-LAST-PROMPT-103", T0 + 400)
write_claude(other, ID["claude_foreign"], "FOREIGN-CLAUDE-PROMPT-199", "FOREIGN-CLAUDE-LAST-199", T0 + 410)

# Cursor CLI: ~/.cursor/chats/<md5(realpath cwd)>/<chat-uuid>/{meta.json,store.db}
mine = os.path.join(home, ".cursor", "chats", md5_dir(repo))
theirs = os.path.join(home, ".cursor", "chats", md5_dir(other))
os.makedirs(mine)
os.makedirs(theirs)
cursor_last_prompt = "CURSOR-LAST-PROMPT-203 API_TOKEN=" + SECRET  # assembled at runtime: the redaction case needs a secret-shaped prompt
wal_chat = write_chat(mine, ID["cursor_wal"], repo, conversation("CURSOR-FIRST-PROMPT-201", "CURSOR-REPLY-202", cursor_last_prompt, "CURSOR-FINAL-REPLY-204"), updated=T0 + 300, wal=True)
write_chat(mine, ID["cursor_plain"], repo, conversation("CURSOR-PLAIN-FIRST-211", "CURSOR-PLAIN-REPLY-212", "CURSOR-PLAIN-LAST-213", "CURSOR-PLAIN-FINAL-214"), updated=T0 + 250)
write_chat(mine, ID["cursor_noconv"], repo, has_conversation=False, updated=T0 + 500)  # started, never talked: no store.db
write_chat(mine, ID["cursor_collide"], other, conversation("COLLIDE-PROMPT-299", "x", "COLLIDE-LAST-299", "y"), updated=T0 + 600)  # meta.cwd is another repo
linked = write_chat(mine, ID["cursor_symlink"], repo, updated=T0 + 700)
os.symlink(os.path.join(wal_chat, "store.db"), os.path.join(linked, "store.db"))  # a symlinked store must never be followed
write_chat(theirs, ID["cursor_foreign"], other, conversation("FOREIGN-CURSOR-PROMPT-298", "x", "FOREIGN-CURSOR-LAST-298", "y"), updated=T0 + 800)

# Antigravity: ~/.gemini/antigravity-cli/{conversation_summaries.db,history.jsonl,conversations/<id>.db}
agy = os.path.join(home, ".gemini", "antigravity-cli")
os.makedirs(os.path.join(agy, "conversations"))
con = sqlite3.connect(os.path.join(agy, "conversation_summaries.db"))
con.execute(
    "CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, title TEXT, preview TEXT, step_count INTEGER, "
    "last_modified_time datetime, workspace_uris TEXT, status TEXT, source TEXT, project_id TEXT, agent_name TEXT, "
    "parent_conversation_id TEXT, nesting_depth INTEGER, battle_id TEXT, winning_conversation_id TEXT, not_fully_idle numeric, "
    "killed numeric, last_user_input_time datetime, last_user_input_step_index INTEGER, app_data_dir TEXT, raw_summary BLOB, group_id TEXT)"
)


def summary_row(cid, title, steps, epoch, workspace, parent="", depth=0, agent=""):
    stamp = time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime(epoch)) + ".123456+00:00"
    uri = "file://" + workspace.replace(" ", "%20")
    con.execute(
        "INSERT INTO conversation_summaries (conversation_id, title, preview, step_count, last_modified_time, workspace_uris, status, "
        "source, agent_name, parent_conversation_id, nesting_depth, last_user_input_time) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
        (cid, title, title, steps, stamp, json.dumps([uri]), "CASCADE_RUN_STATUS_IDLE", "", agent, parent, depth, "0001-01-01 00:00:00+00:00"),
    )


summary_row(ID["agy_a"], "AGY-TITLE-301", 42, T0 + 200, repo)
summary_row(ID["agy_sub"], "", 9, T0 + 900, repo, parent=ID["agy_a"], depth=1, agent="coder")  # a sub-agent run, not a session
summary_row(ID["agy_foreign"], "FOREIGN-AGY-TITLE-398", 7, T0 + 950, other)
summary_row(ID["agy_spaced"], "AGY-SPACED-TITLE-306", 3, T0 + 50, spaced)  # file:///.../spaced%20dir
con.commit()
con.close()
with open(os.path.join(agy, "conversations", ID["agy_a"] + ".db"), "wb") as fh:
    fh.write(b"stub-conversation-db")
history = [
    {"display": "AGY-FIRST-PROMPT-302", "timestamp": (T0 + 100) * 1000, "workspace": repo, "conversationId": ID["agy_a"]},
    {"display": "/resume", "timestamp": (T0 + 120) * 1000, "workspace": repo, "conversationId": ID["agy_a"], "type": "slash_command"},
    "this line is not json",
    {"display": "AGY-LAST-PROMPT-303 API_TOKEN=" + SECRET, "timestamp": (T0 + 190) * 1000, "workspace": repo, "conversationId": ID["agy_a"]},
    {"display": "FOREIGN-AGY-PROMPT-397", "timestamp": (T0 + 960) * 1000, "workspace": other, "conversationId": ID["agy_foreign"]},
    {"display": "AGY-HISTORY-ONLY-304", "timestamp": (T0 + 100) * 1000, "workspace": repo, "conversationId": ID["agy_hist"]},
    {"display": "NO-CONV-ID-305", "timestamp": (T0 + 110) * 1000, "workspace": repo},
]
with open(os.path.join(agy, "history.jsonl"), "w") as fh:
    for rec in history:
        fh.write((rec if isinstance(rec, str) else json.dumps(rec)) + "\n")

# A second HOME whose agy databases and Cursor chat directory are symlinks to the first: none may be followed.
home2 = os.path.join(root, "home2")
agy2 = os.path.join(home2, ".gemini", "antigravity-cli")
os.makedirs(agy2)
for name in ("conversation_summaries.db", "history.jsonl"):
    os.symlink(os.path.join(agy, name), os.path.join(agy2, name))
os.makedirs(os.path.join(home2, ".cursor", "chats"))
os.symlink(mine, os.path.join(home2, ".cursor", "chats", md5_dir(repo)))

with open(os.path.join(root, "manifest.json"), "w") as fh:
    json.dump({"id": ID, "secret": SECRET, "repo": repo, "other": other, "spaced": spaced, "home": home, "home2": home2, "hhome": os.path.join(root, "hhome"), "tmp": os.path.join(root, "tmp")}, fh)
PY

cat > "$MB_ROOT/check.py" <<'PY'
import hashlib, json, os, subprocess, sys

manifest = json.load(open(sys.argv[1]))
loader = sys.argv[2]
ID, SECRET, repo, home = manifest["id"], manifest["secret"], manifest["repo"], manifest["home"]
env = {k: v for k, v in os.environ.items() if k not in ("CLAUDE_CONFIG_DIR", "HMD_AGENT_PROJECTS_DIR")}
env.update({"HOME": home, "HEIMDALL_HOME": manifest["hhome"], "TMPDIR": manifest["tmp"]})


def run(*args, home_dir=None):
    e = dict(env)
    if home_dir:
        e["HOME"] = home_dir
    p = subprocess.run([sys.executable, "-I", "-B", loader, *args], env=e, capture_output=True, text=True, timeout=120)
    return p.returncode, p.stdout, p.stderr


def snapshot():
    state = {}
    for base in ("/.cursor", "/.gemini", "/.claude"):
        for d, _, files in os.walk(home + base):
            for f in files:
                p = os.path.join(d, f)
                state[p] = "link:" + os.readlink(p) if os.path.islink(p) else hashlib.sha256(open(p, "rb").read()).hexdigest()
    return state


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + ("" if cond else " :: " + str(detail)[:600].replace("\n", " | ")))


before = snapshot()

rc, out, err = run("--list-sessions", "--repo", repo, "--json")
entries = json.loads(out)
want = ["claude:" + ID["claude"], "cursor:" + ID["cursor_wal"], "cursor:" + ID["cursor_plain"], "agy:" + ID["agy_a"], "agy:" + ID["agy_hist"]]
check("list --json returns this repo's sessions from claude, cursor and agy, newest first, ids tagged <backend>:<id> (foreign repo, collided cwd, symlinked store, never-talked chat and sub-agent run excluded)", [e["id"] for e in entries] == want, [e["id"] for e in entries])
by = {e["id"]: e for e in entries}
check("list --json: backend and native_id agree with the tagged id", all(e["id"] == e["backend"] + ":" + e["native_id"] for e in entries))
cur = by["cursor:" + ID["cursor_wal"]]
check("cursor: a WAL-mode store whose newest rows are only in the -wal is read in full (first prompt, last prompt)", cur["first_prompt"] == "CURSOR-FIRST-PROMPT-201" and cur["topic"].startswith("CURSOR-LAST-PROMPT-203") and not cur["unreadable"], cur)
check("cursor: a plain (checkpointed) store is read too", by["cursor:" + ID["cursor_plain"]]["topic"] == "CURSOR-PLAIN-LAST-213", by["cursor:" + ID["cursor_plain"]])
agy_a = by["agy:" + ID["agy_a"]]
check("agy: prompts from history.jsonl (slash commands dropped), title and step count from the summaries db", agy_a["first_prompt"] == "AGY-FIRST-PROMPT-302" and agy_a["topic"].startswith("AGY-LAST-PROMPT-303") and agy_a["title"] == "AGY-TITLE-301" and agy_a["steps"] == 42, agy_a)
check("agy: a conversation only history.jsonl knows is listed", by["agy:" + ID["agy_hist"]]["first_prompt"] == "AGY-HISTORY-ONLY-304", by["agy:" + ID["agy_hist"]])
check("list --json: secrets are redacted", SECRET not in out and "[REDACTED" in cur["topic"] and "[REDACTED" in agy_a["topic"], (cur["topic"], agy_a["topic"]))

rc, text, err = run("--list-sessions", "--repo", repo)
lines = [ln for ln in text.splitlines() if ln.startswith("- ")]
check("text list: one line per session carrying the full tagged id", [ln.split(" ")[1] for ln in lines] == want, lines)
check("text list: says Codex and Grok are not readable yet and redacts secrets", "Codex and Grok sessions are not readable yet" in text and SECRET not in text, text[-300:])
rc, spaced_out, err = run("--list-sessions", "--repo", manifest["spaced"], "--json")
check("agy: a workspace_uris value with a percent-encoded path (spaced%20dir) matches its directory", [e["id"] for e in json.loads(spaced_out)] == ["agy:" + ID["agy_spaced"]], spaced_out)

rc, det, err = run("--session", "cursor:" + ID["cursor_wal"][:8], "--repo", repo)
exchanges = det.split("--- RECENT EXCHANGES ---", 1)[-1]
order = [exchanges.find(m) for m in ("CURSOR-FIRST-PROMPT-201", "CURSOR-REPLY-202", "CURSOR-LAST-PROMPT-203", "CURSOR-FINAL-REPLY-204")]
check("--session cursor:<prefix>: header, exchanges in conversation order, no tool results, no secret", rc == 0 and det.startswith("[CURSOR SESSION RESUME: " + ID["cursor_wal"] + "]") and -1 not in order and order == sorted(order) and "TOOL-RESULT-SHOULD-NOT-APPEAR" not in det and SECRET not in det, det)
rc, det, err = run("--session", "agy:" + ID["agy_a"], "--repo", repo)
check("--session agy:<id>: prompts only (no slash commands), secret redacted, points at native agy resume", rc == 0 and det.startswith("[AGY SESSION RESUME: " + ID["agy_a"] + "]") and "AGY-FIRST-PROMPT-302" in det and "AGY-LAST-PROMPT-303" in det and "User: /resume" not in det and SECRET not in det and "hmd via agy --resume " + ID["agy_a"] in det, det)
rc, det, err = run("--session", "claude:" + ID["claude"][:8], "--repo", repo)
check("--session claude:<prefix> keeps the [CLAUDE SESSION RESUME: <id>] header", rc == 0 and det.startswith("[CLAUDE SESSION RESUME: " + ID["claude"] + "]") and "Session: claude:" + ID["claude"] in det and "CLAUDE-REPLY-102" in det, det)
rc, det, err = run("--session", ID["cursor_plain"][:8], "--repo", repo)
check("a bare id prefix still resolves when it is unique across backends", rc == 0 and det.startswith("[CURSOR SESSION RESUME: " + ID["cursor_plain"] + "]"), det)
rc, det, err = run("--session", "6a6a6a6a", "--repo", repo)
check("a bare prefix two backends share is refused, not guessed", rc == 1 and det == "", (rc, det))
rc, a, _ = run("--session", "agy:6a6a6a6a", "--repo", repo)
rc2, c, _ = run("--session", "claude:6a6a6a6a", "--repo", repo)
check("the <backend>: tag disambiguates ids that share a prefix", a.startswith("[AGY SESSION RESUME: " + ID["agy_hist"] + "]") and c.startswith("[CLAUDE SESSION RESUME: " + ID["claude"] + "]"), (a[:80], c[:80]))

for label, ref in (
    ("a foreign repo's cursor chat", "cursor:" + ID["cursor_foreign"]),
    ("a foreign repo's cursor chat by bare id", ID["cursor_foreign"]),
    ("a cursor chat whose meta.cwd is another repo", "cursor:" + ID["cursor_collide"]),
    ("a cursor chat whose store.db is a symlink", "cursor:" + ID["cursor_symlink"]),
    ("a cursor chat that never had a conversation", "cursor:" + ID["cursor_noconv"]),
    ("an agy sub-agent run", "agy:" + ID["agy_sub"]),
    ("a foreign repo's agy conversation", "agy:" + ID["agy_foreign"]),
    ("a foreign repo's claude session", "claude:" + ID["claude_foreign"]),
    ("a cursor id under the agy tag", "agy:" + ID["cursor_wal"]),
):
    rc, out, err = run("--session", ref, "--repo", repo)
    check("--session refuses " + label, rc == 1 and out == "" and "No session matching" in err, (rc, out[:100], err[:100]))
for backend in ("codex", "grok"):
    rc, out, err = run("--session", backend + ":abcd1234", "--repo", repo)
    check("--session " + backend + ":<id> is refused with the not-readable-yet note", rc == 1 and out == "" and "not readable yet" in err, (rc, out, err))

rc, small, err = run("--session", "cursor:" + ID["cursor_wal"], "--repo", repo, "--max-bytes", "600")
check("--session output honours the byte cap", rc == 0 and 0 < len(small.encode()) <= 601, len(small.encode()))
rc, ctx, err = run("--repo", repo, "--no-goal", "--no-checkpoint", "--max-bytes", "8000")
check("the SessionStart context lists the other backends' sessions as <backend>:<id> for /hmd:resume, with no foreign repo and no secret", "OTHER BACKEND SESSIONS" in ctx and "cursor:" + ID["cursor_wal"][:8] in ctx and "agy:" + ID["agy_a"][:8] in ctx and "FOREIGN" not in ctx and SECRET not in ctx, ctx)
rc, ctx2, err = run("--repo", repo, "--no-goal", "--no-checkpoint", "--exclude-session", ID["agy_a"])
check("the SessionStart context leaves out the agy conversation it is running in", "agy:" + ID["agy_a"][:8] not in ctx2 and "cursor:" + ID["cursor_wal"][:8] in ctx2, ctx2)
rc, out, err = run("--list-sessions", "--repo", repo, "--json", home_dir=manifest["home2"])
check("symlinked agy databases and a symlinked cursor chat directory are never followed", rc == 0 and json.loads(out) == [], out)

check("reading never modifies, adds or removes a file beside the agents' own databases (no -wal/-shm/journal appears)", snapshot() == before, sorted(set(snapshot().items()) ^ set(before.items()))[:4])
check("the private snapshots are removed after every read", os.listdir(manifest["tmp"]) == [], os.listdir(manifest["tmp"]))
PY
MB_RESULTS="$(python3 -I "$MB_ROOT/check.py" "$MB_ROOT/manifest.json" "$BIN/lib/hmd_agy_context.py" 2>&1)"
if [ -z "$MB_RESULTS" ]; then
  bad "multi-backend session checks produced no output"
fi
while IFS= read -r MB_LINE; do
  case "$MB_LINE" in
    "PASS "*) ok "${MB_LINE#PASS }" ;;
    "FAIL "*) bad "${MB_LINE#FAIL }" ;;
    "") ;;
    *) bad "multi-backend session checks crashed" "$MB_LINE" ;;
  esac
done <<< "$MB_RESULTS"

# The launcher: tagged ids through `hmd via agy --resume`, the --list text, the plugin stamp, and --help.
mb_get() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d[sys.argv[2]] if sys.argv[2] in d else d["id"][sys.argv[2]])' "$MB_ROOT/manifest.json" "$1"; }
mb_launch() {
  ( cd "$MB_REPO" && env -i PATH="$MB_STUB:$PATH" HOME="$MB_HOME" HEIMDALL_HOME="$MB_HH" TERM=dumb \
      HEIMDALL_NO_INTRO=1 HEIMDALL_NO_UPDATE_CHECK=1 HEIMDALL_NO_REUSE_METRIC=1 \
      HEIMDALL_NO_AGY_SIDECAR=1 HEIMDALL_NO_STATUSLINE=1 HMD_RELAUNCH_QUIET=1 \
      HMD_SKIP_CREDS=1 HEIMDALL_DEFAULT_CP_URL="http://127.0.0.1:1" MB_ALOG="$MB_ALOG" \
      "$BIN/heimdall" via agy "$@" 2>/dev/null || true )
}
MB_CURSOR_ID="$(mb_get cursor_wal)"
MB_AGY_ID="$(mb_get agy_a)"
MB_SECRET="$(mb_get secret)"
MB_STAGE="$MB_HH/.agy-plugin"   # the launcher stages the agy plugin under $HEIMDALL_HOME

: > "$MB_ALOG"; rm -f "${MB_ALOG}.preamble"
MB_LIST="$(mb_launch --resume --list)"
if printf '%s\n' "$MB_LIST" | grep -q "^- claude:$(mb_get claude) " \
   && printf '%s\n' "$MB_LIST" | grep -q "^- cursor:$MB_CURSOR_ID " \
   && printf '%s\n' "$MB_LIST" | grep -q "^- agy:$MB_AGY_ID " \
   && printf '%s\n' "$MB_LIST" | grep -q 'Codex and Grok sessions are not readable yet' \
   && printf '%s\n' "$MB_LIST" | grep -q 'Native agy conversations (every workspace' \
   && printf '%s\n' "$MB_LIST" | grep -q 'NATIVE-AGY-LIST-STUB-ROW' \
   && ! printf '%s\n' "$MB_LIST" | grep -q "$MB_SECRET"; then
  ok "hmd via agy --resume --list names every backend (claude:/cursor:/agy: ids), says Codex/Grok are unreadable, and keeps agy's own list under a heading"
else
  bad "hmd via agy --resume --list does not cover every backend" "$MB_LIST"
fi
# A real launch stages the plugin (--resume --list exits before that); the cursor: id loads a Cursor session.
: > "$MB_ALOG"; rm -f "${MB_ALOG}.preamble"
mb_launch --resume "cursor:${MB_CURSOR_ID:0:8}" >/dev/null
if [ -s "$MB_ALOG" ] && [ -f "${MB_ALOG}.preamble" ] \
   && grep -q 'CURSOR SESSION RESUME:' "${MB_ALOG}.preamble" \
   && grep -q 'CURSOR-LAST-PROMPT-203' "${MB_ALOG}.preamble" \
   && ! grep -q "$MB_SECRET" "${MB_ALOG}.preamble" \
   && ! grep -q '\[--conversation\]' "$MB_ALOG"; then
  ok "hmd via agy --resume cursor:<id> loads that Cursor session into the agy preamble (secret redacted) instead of a native resume"
else
  bad "hmd via agy --resume cursor:<id> did not load the Cursor session" "ALOG=$(cat "$MB_ALOG" 2>/dev/null) PRE=$(head -c 300 "${MB_ALOG}.preamble" 2>/dev/null)"
fi

if grep -Eq '^.+\+[0-9]+$' "$MB_STAGE/.rendered-version" 2>/dev/null && grep -q 'cursor:<id>' "$MB_STAGE/skills/resume/SKILL.md" 2>/dev/null; then
  ok "the staged agy plugin carries the generated /hmd:resume and is stamped VERSION+content-checksum, so an update that does not bump VERSION still restages"
else
  bad "staged agy plugin has no generated /hmd:resume or a stamp that is not VERSION+checksum" "$(cat "$MB_STAGE/.rendered-version" 2>/dev/null || echo missing)"
fi

# A stage left by an older checkout (stamp = bare VERSION, stale /hmd:resume) is refreshed by the next launch (here, the agy:<id> one).
printf -- '---\nname: resume\ndescription: "STALE"\n---\n\nSTALE-STAGED-AFTER-UPDATE\n' > "$MB_STAGE/skills/resume/SKILL.md"
cp "$REPO/VERSION" "$MB_STAGE/.rendered-version"
: > "$MB_ALOG"; rm -f "${MB_ALOG}.preamble"
mb_launch --resume "agy:$MB_AGY_ID" >/dev/null
if ! grep -q 'STALE-STAGED-AFTER-UPDATE' "$MB_STAGE/skills/resume/SKILL.md" \
   && grep -q 'cursor:<id>' "$MB_STAGE/skills/resume/SKILL.md" \
   && grep -Eq '^.+\+[0-9]+$' "$MB_STAGE/.rendered-version"; then
  ok "a stale staged /hmd:resume left by an older checkout (same VERSION, old stamp) is regenerated on the next launch"
else
  bad "stale staged /hmd:resume survived a launch" "$(head -c 200 "$MB_STAGE/skills/resume/SKILL.md" 2>/dev/null)"
fi
if grep -q "\[$MB_AGY_ID\]" "$MB_ALOG" && ! grep -q '\[agy:' "$MB_ALOG"; then
  ok "hmd via agy --resume agy:<id> hands agy its own bare conversation id for a native resume"
else
  bad "hmd via agy --resume agy:<id> did not resume natively with the bare id" "ALOG=$(cat "$MB_ALOG" 2>/dev/null)"
fi

MB_HELP="$(env -i PATH="$MB_STUB:$PATH" HOME="$MB_HOME" HEIMDALL_HOME="$MB_HH" TERM=dumb HEIMDALL_NO_INTRO=1 HEIMDALL_NO_UPDATE_CHECK=1 "$BIN/heimdall" help 2>/dev/null || true)"
if printf '%s\n' "$MB_HELP" | grep -q 'heimdall --resume --list .*Claude Code, Cursor CLI and Antigravity' \
   && printf '%s\n' "$MB_HELP" | grep -q 'hmd via agy --resume <id> .*claude:<id> / cursor:<id>'; then
  ok "hmd help describes --resume --list and hmd via agy --resume <id> across Claude Code, Cursor CLI and Antigravity"
else
  bad "hmd help does not mention every backend for --resume" "$(printf '%s\n' "$MB_HELP" | grep -- '--resume' | head -5)"
fi
rm -rf "$MB_ROOT" 2>/dev/null || true

# Statusline normalizes agy .quota (remaining_percentage + RFC3339Nano reset_time) & unexpired rate-limits fallback -> 5h gauge
# bin/heimdall-statusline derives its own colour flag from TERM/COLORTERM (our --no-color never reaches the renderer), so Row4's 5h segment is the coloured
# micro-gauge `5h ▓▓▓░░░░░░░░░ 28% ·3h` on a colour tier and plain `5h 28% .3h` under TERM=dumb (hmd_gauge.render_micro_gauge). Strip SGR, then accept the
# optional bar (▓░ FULL unicode, #: BASIC, #- ASCII) and the `·`/`.` reset marker: the percentage and the reset hours stay exact on every tier.
strip_ansi() { python3 -c 'import re,sys; sys.stdout.buffer.write(re.sub(rb"\x1b\[[0-9;]*m", b"", sys.stdin.buffer.read()))'; }
five_hour_seg() { strip_ansi <<<"$1" | grep -qE "5h ((▓|░|#|:|-)+ )?$2% (·|\.)$3h"; }
# agy's window lives in its OWN file, $HEIMDALL_HOME/rate-limits-agy.json (the file the agy Stop hook reads for a quota stop's reset time), never in the account-wide
# rate-limits.json that Claude Code's statusline, `hmd usage` and the 429 fallbacks share: the wrapper points the renderer's persist path (HEIMDALL_RATE_LIMIT_STATE) at
# the agy file and REPLACES an inherited value, which names Claude's. SL_RL stands in for that shared snapshot and holds a Claude window that is still fresh at every
# render below but the last (EXP): the agy statusline must neither show it as agy's 5h nor write to it.
SL_RL="$LG_ROOT/rate-limits.json"
SL_AGY_RL="$LG_HH/rate-limits-agy.json"
printf '{"five_hour":{"resets_at":1796130000,"used_percentage":91},"observed_at":1796119000}\n' > "$SL_RL"
SL_RL_BEFORE="$(cat "$SL_RL")"
sl_agy() { # <HMD_NOW> <payload json>: one render through the wrapper, HEIMDALL_RATE_LIMIT_STATE naming the shared file as a user's own export would
  # HMD_AGY_SL_SYNC=1: every call here is one payload-exact foreground render. Without it the wrapper answers a tick from its per-workspace cache and
  # these calls, all on one workspace, would get the line of an earlier payload (the cache itself is test/agy-statusline-cache.test.sh's).
  printf '%s' "$2" \
    | HOME="$LG_HOME" HEIMDALL_HOME="$LG_HH" HEIMDALL_IDENTITY_DIR="$LG_WS/.heimdall" HEIMDALL_CP_URL="http://127.0.0.1:1" HEIMDALL_RATE_LIMIT_STATE="$SL_RL" HMD_NOW="$1" COLUMNS=120 HMD_AGY_SL_SYNC=1 "$BIN/heimdall-statusline-agy" --no-color 2>/dev/null || true
}
SL_PAY_BARE="$(printf '{"cwd":"%s","antigravity":true,"modelName":"Gemini 4 Hydrogen","context_window":{"used_percentage":30}}' "$LG_WS")"
SL_PAY_Q1="$(printf '{"cwd":"%s","antigravity":true,"modelName":"Gemini 4 Hydrogen","context_window":{"used_percentage":25},"quota":{"remaining_percentage":72,"reset_time":"2026-12-01T13:04:00.123456789Z"}}' "$LG_WS")"
SL_PAY_FULL="$(printf '{"cwd":"%s","antigravity":true,"modelName":"Gemini 4 Hydrogen","context_window":{"used_percentage":25},"quota":{"remaining_percentage":0,"reset_time":"2026-12-01T13:04:00Z"}}' "$LG_WS")"

# Nothing of agy's is saved yet: no 5h segment and no agy file, whatever the shared file holds.
SL_NONE="$(sl_agy 1796119440 "$SL_PAY_BARE")"
SL_NONE_SEG=none; [ -z "$(strip_ansi <<<"$SL_NONE" | grep '5h ')" ] || SL_NONE_SEG=shown
SL_NONE_FILE=missing; [ -e "$SL_AGY_RL" ] && SL_NONE_FILE=present
# agy at 100%, reset 13:04:00Z = 1796130240: persisted to agy's file.
sl_agy 1796119440 "$SL_PAY_FULL" >/dev/null
SL_FULL_OK=0; jq -e '.five_hour.used_percentage == 100 and .five_hour.resets_at == 1796130240' "$SL_AGY_RL" >/dev/null 2>&1 && SL_FULL_OK=1

# The Stop that follows (a genuine quota error naming no reset time) takes its reset from that very file: statusline wrapper and Stop hook agree on the path.
SL_STOP_REPO="$LG_ROOT/stop-repo"
mkdir -p "$SL_STOP_REPO/.planning"
git -C "$SL_STOP_REPO" init -q
git -C "$SL_STOP_REPO" config user.email "sl@test.local"
git -C "$SL_STOP_REPO" config user.name "SL Test"
printf 'v1\n' > "$SL_STOP_REPO/README.md"
git -C "$SL_STOP_REPO" add README.md
git -C "$SL_STOP_REPO" commit -qm "init" --no-verify
jq -cn --arg d "$SL_STOP_REPO" '{conversationId:"conv-sl-stop", cwd:$d, terminationReason:"ERROR", error:"429 RESOURCE_EXHAUSTED: quota exceeded for this model"}' \
  | env -u CLAUDECODE -u CLAUDE_CODE_CHILD_SESSION HOME="$LG_HOME" HEIMDALL_HOME="$LG_HH" HEIMDALL_RATE_LIMIT_STATE="$SL_RL" HEIMDALL_NO_AGY_SIDECAR=1 HEIMDALL_QUOTA_NOW_EPOCH=1796119500 \
    python3 "$BIN/heimdall-agy-hook" Stop >/dev/null 2>&1 || true
QS_SL="$SL_STOP_REPO/.planning/QUOTA-STOP.json"

SL_Q1="$(sl_agy 1796119440 "$SL_PAY_Q1")"
SL_Q1_OK=0; jq -e '.five_hour.used_percentage == 28' "$SL_AGY_RL" >/dev/null 2>&1 && SL_Q1_OK=1
SL_Q2="$(sl_agy 1796123040 "$SL_PAY_BARE")"
SL_EXP="$(sl_agy 1796199000 "$SL_PAY_BARE")"
if five_hour_seg "$SL_Q1" 28 3 \
   && five_hour_seg "$SL_Q2" 28 2 \
   && ! strip_ansi <<<"$SL_EXP" | grep -q '5h '; then
  ok "statusline normalizes agy quota RFC3339Nano -> 5h gauge, reuses unexpired persisted 5h, and hides expired 5h"
else
  bad "agy statusline 5h limit normalization failed" "Q1=$SL_Q1 | Q2=$SL_Q2 | EXP=$SL_EXP"
fi
if [ "$SL_NONE_SEG" = none ] && [ "$SL_NONE_FILE" = missing ] && [ "$SL_FULL_OK" = 1 ] && [ "$SL_Q1_OK" = 1 ] \
   && [ "$(cat "$SL_RL")" = "$SL_RL_BEFORE" ]; then
  ok "agy statusline keeps its 5h window in rate-limits-agy.json: a fresh Claude window in the shared rate-limits.json is not shown as agy's, and the shared file is never written"
else
  bad "agy statusline mixed its 5h window with the shared rate-limits.json" "none-seg=$SL_NONE_SEG agy-file-before-any-quota=$SL_NONE_FILE full-persisted=$SL_FULL_OK q1-persisted=$SL_Q1_OK shared-now=$(cat "$SL_RL")"
fi
if [ -f "$QS_SL" ] \
   && [ "$(jq -r '.status' "$QS_SL")" = "waiting" ] \
   && [ "$(jq -r '.resolved' "$QS_SL")" = "true" ] \
   && [ "$(jq -r '.reset_epoch' "$QS_SL")" = "1796130240" ]; then
  ok "a Stop on a quota error that names no reset time takes the reset of the 5h window agy's statusline persisted"
else
  bad "the Stop hook did not take its reset from the window agy's statusline persisted" "$(cat "$QS_SL" 2>/dev/null || echo 'no QUOTA-STOP.json')"
fi

rm -rf "$LG_ROOT" "$CB_ROOT" 2>/dev/null || true

echo "── 8e. A real-directory agy plugin copy (what install.sh's \`agy plugin install\` leaves) is refreshed when stale ──"
# `agy plugin install <stage>` COPIES the stage into plugins/hmd as a real directory, dotfiles included, and a second install replaces it. install.sh runs it, so the copy keeps
# what the release that installed it rendered: a v2.4.18 copy still declares Claude tool names and agy dies on it (`unknown component: tool "Agent" not found in registry`, no
# /hmd:resume). _hmd_agy_ensure_plugin used to leave a real directory alone. It now re-runs `agy plugin install <stage>` when the copy's .rendered-version (the stage's stamp, a
# dotfile the copy keeps) differs from the stage's or is missing; a symlink sees the live stage and is left as before. Driven as a library (HEIMDALL_LIB_ONLY=1) against a fake
# agy that records its argv, with the stage and the agy config root in temp dirs: no real ~/.gemini or ~/.heimdall is read or written.
RF_ROOT="$WORK/agy-copy-refresh"
RF_HH="$RF_ROOT/hhome"; RF_STAGE="$RF_HH/.agy-plugin"       # HEIMDALL_HOME_DIR: the launcher renders the stage to $HEIMDALL_HOME_DIR/.agy-plugin
RF_CFG="$RF_ROOT/agyconfig"; RF_COPY="$RF_CFG/plugins/hmd"  # HEIMDALL_AGY_CONFIG_ROOT: the copy `agy plugin install` makes
RF_ARGV="$RF_ROOT/agy.argv"; RF_ERR="$RF_ROOT/stderr.txt"
mkdir -p "$RF_ROOT/bin" "$RF_ROOT/home" "$RF_HH" "$RF_CFG/plugins"
cat > "$RF_ROOT/bin/agy" <<'EOF'
#!/usr/bin/env bash
# Fake agy: records its argv. `plugin install <stage>` replaces $HEIMDALL_AGY_CONFIG_ROOT/plugins/hmd with a copy of the stage, dotfiles included, as the real one does.
printf '%s\n' "$*" >> "$RF_ARGV"
[ -z "${RF_AGY_SLEEP:-}" ] || exec sleep "$RF_AGY_SLEEP"
[ -z "${RF_AGY_EXIT:-}" ] || exit "$RF_AGY_EXIT"
if [ "${1:-}" = plugin ] && [ "${2:-}" = install ]; then
  rm -rf "$HEIMDALL_AGY_CONFIG_ROOT/plugins/hmd"
  cp -R "$3" "$HEIMDALL_AGY_CONFIG_ROOT/plugins/hmd"
fi
EOF
chmod +x "$RF_ROOT/bin/agy"
# rf_ensure [VAR=value...]: source the launcher as a library with $0 = bin/heimdall (so PLUGIN_DIR is this checkout), call _hmd_agy_ensure_plugin once, print `rc=<n> staged=<0|1>`.
rf_ensure() {
  # shellcheck disable=SC2016  # the -c script is for the child shell: $0, $? and ${...} must expand there, not here
  ( cd "$RF_ROOT" && env -i PATH="$RF_ROOT/bin:$PATH" HOME="$RF_ROOT/home" HEIMDALL_HOME="$RF_HH" TERM=dumb HEIMDALL_LIB_ONLY=1 \
      HEIMDALL_AGY_CONFIG_ROOT="$RF_CFG" RF_ARGV="$RF_ARGV" "$@" \
      bash -c 'source "$0" && set +e && HEIMDALL_HOME_DIR="$HEIMDALL_HOME" && _hmd_agy_ensure_plugin; echo "rc=$? staged=${_HMD_AGY_PLUGIN_STAGED:-unset}"' "$BIN/heimdall" 2>"$RF_ERR" | tail -n 1 )
}
rf_kind() { if [ -L "$RF_COPY" ]; then echo symlink; elif [ -d "$RF_COPY" ]; then echo dir; else echo missing; fi; }
# rf_stale_copy [STAMP]: the shape a v2.4.18 install.sh left (a real directory, Claude tool names, no stamp), or the same carrying STAMP.
rf_stale_copy() {
  rm -rf "$RF_COPY"; mkdir -p "$RF_COPY/agents"
  printf '{}\n' > "$RF_COPY/hooks.json"
  printf -- '---\nname: coder\ntools: Agent, Read, Write, Bash\n---\nSTALE-V2418-COPY\n' > "$RF_COPY/agents/coder.md"
  [ -z "${1:-}" ] || printf '%s\n' "$1" > "$RF_COPY/.rendered-version"
}

rf_stale_copy
: > "$RF_ARGV"
RF_OUT="$(rf_ensure)"
if [ "$RF_OUT" = "rc=0 staged=1" ] \
   && [ "$(cat "$RF_ARGV")" = "plugin install $RF_STAGE" ] \
   && [ -d "$RF_COPY" ] && [ ! -L "$RF_COPY" ] \
   && grep -q '^tools: \["invoke_subagent"' "$RF_COPY/agents/coder.md" && ! grep -q 'STALE-V2418-COPY' "$RF_COPY/agents/coder.md" \
   && [ -s "$RF_STAGE/.rendered-version" ] && cmp -s "$RF_STAGE/.rendered-version" "$RF_COPY/.rendered-version"; then
  ok "a stale real-directory agy copy (Claude tool names, no stamp) is re-installed with \`agy plugin install <stage>\`, stays a real directory, and now carries the stage's agents and stamp"
else
  bad "a stale real-directory agy copy was not refreshed" "out=$RF_OUT calls=[$(cat "$RF_ARGV" 2>/dev/null)] kind=$(rf_kind) tools=$(grep '^tools:' "$RF_COPY/agents/coder.md" 2>/dev/null) err=$(cat "$RF_ERR" 2>/dev/null)"
fi

: > "$RF_ARGV"
RF_OUT="$(rf_ensure)"
if [ "$RF_OUT" = "rc=0 staged=1" ] && [ ! -s "$RF_ARGV" ] && [ -d "$RF_COPY" ] && [ ! -L "$RF_COPY" ]; then
  ok "an up-to-date real-directory copy (same stamp as the stage) triggers no agy call"
else
  bad "an up-to-date real-directory agy copy was touched" "out=$RF_OUT calls=[$(cat "$RF_ARGV" 2>/dev/null)]"
fi

printf '2.4.18+1\n' > "$RF_COPY/.rendered-version"
: > "$RF_ARGV"
RF_OUT="$(rf_ensure)"
if [ "$RF_OUT" = "rc=0 staged=1" ] && [ "$(cat "$RF_ARGV")" = "plugin install $RF_STAGE" ] && cmp -s "$RF_STAGE/.rendered-version" "$RF_COPY/.rendered-version"; then
  ok "a copy stamped by an older release (2.4.18+1 against the stage's VERSION+checksum) is re-installed too"
else
  bad "a copy with an older stamp was not refreshed" "out=$RF_OUT calls=[$(cat "$RF_ARGV" 2>/dev/null)] copy=$(cat "$RF_COPY/.rendered-version" 2>/dev/null) stage=$(cat "$RF_STAGE/.rendered-version" 2>/dev/null)"
fi

rm -rf "$RF_COPY"; ln -s "$RF_STAGE" "$RF_COPY"
printf 'older+1\n' > "$RF_STAGE/.rendered-version"   # the stage is re-rendered in this call, and a symlink sees it live
: > "$RF_ARGV"
RF_OUT="$(rf_ensure)"
if [ "$RF_OUT" = "rc=0 staged=1" ] && [ ! -s "$RF_ARGV" ] && [ -L "$RF_COPY" ] && [ "$(readlink "$RF_COPY")" = "$RF_STAGE" ] \
   && [ "$(cat "$RF_STAGE/.rendered-version")" != "older+1" ]; then
  ok "a symlinked copy keeps today's behavior: the stage is re-rendered, the link still points at it, and agy is never called"
else
  bad "a symlinked agy plugin copy behaved differently" "out=$RF_OUT calls=[$(cat "$RF_ARGV" 2>/dev/null)] link=$(readlink "$RF_COPY" 2>&1) stage-stamp=$(cat "$RF_STAGE/.rendered-version" 2>/dev/null)"
fi

rf_stale_copy "2.4.18+1"
: > "$RF_ARGV"
RF_OUT="$(rf_ensure RF_AGY_EXIT=1)"
if [ "$RF_OUT" = "rc=0 staged=1" ] && [ "$(cat "$RF_ARGV")" = "plugin install $RF_STAGE" ] \
   && [ "$(grep -c 'agy plugin' "$RF_ERR")" -eq 1 ] && grep -q "$RF_COPY" "$RF_ERR" && grep -q 'STALE-V2418-COPY' "$RF_COPY/agents/coder.md"; then
  ok "a failing \`agy plugin install\` never blocks the launch: it returns 0, keeps the old copy, and names it in one stderr line"
else
  bad "a failing agy plugin install was not failed open" "out=$RF_OUT calls=[$(cat "$RF_ARGV" 2>/dev/null)] err=$(cat "$RF_ERR" 2>/dev/null)"
fi

rf_stale_copy "2.4.18+1"
: > "$RF_ARGV"
RF_OUT="$(rf_ensure RF_AGY_SLEEP=20 HMD_AGY_REFRESH_TIMEOUT_S=1)"
if [ "$RF_OUT" = "rc=0 staged=1" ] && [ "$(grep -c 'timed out after 1s' "$RF_ERR")" -eq 1 ] && grep -q 'STALE-V2418-COPY' "$RF_COPY/agents/coder.md"; then
  ok "a hung \`agy plugin install\` is cut off at HMD_AGY_REFRESH_TIMEOUT_S (1 s here, the fake sleeps 20): the launch goes on with the old copy and one stderr line"
else
  bad "a hung agy plugin install was not cut off" "out=$RF_OUT calls=[$(cat "$RF_ARGV" 2>/dev/null)] err=$(cat "$RF_ERR" 2>/dev/null)"
fi

rf_stale_copy "2.4.18+1"
: > "$RF_ARGV"
RF_OUT="$(rf_ensure HMD_AGY_BIN="$RF_ROOT/no-such-agy")"
if [ "$RF_OUT" = "rc=0 staged=1" ] && [ ! -s "$RF_ARGV" ] && ! grep -q 'agy plugin' "$RF_ERR" && grep -q 'STALE-V2418-COPY' "$RF_COPY/agents/coder.md"; then
  ok "with no agy to run (HMD_AGY_BIN unusable) a stale copy is left alone, silently"
else
  bad "a stale copy was not left alone when agy is unavailable" "out=$RF_OUT calls=[$(cat "$RF_ARGV" 2>/dev/null)] err=$(cat "$RF_ERR" 2>/dev/null)"
fi
rm -rf "$RF_ROOT" 2>/dev/null || true

echo "── 9. Hermetic guard: real user configs untouched ────────────────────────────"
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
