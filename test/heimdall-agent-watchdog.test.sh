#!/usr/bin/env bash
# test/heimdall-agent-watchdog.test.sh — hermetic acceptance for
# bin/heimdall-agent-watchdog: the ENFORCEMENT layer on top of
# bin/heimdall-agent-resume's REPORTING. Proves the three things that matter
# for a tool whose entire job is "don't lose work when an agent stalls":
#
#   1. PRESERVE IS ADDITIVE AND UNCONDITIONAL. A worktree with uncommitted
#      work gets a real commit (before/after `git status` proof); a clean
#      worktree gets NO commit (no empty commits, ever); a worktree_path that
#      isn't a real git worktree, or is missing, or somehow resolves to the
#      reporting repo itself, is never touched — reported, not guessed.
#   2. QUOTA IS NEVER RECOMMENDED FOR RETRY. Full stop, regardless of any
#      other signal.
#   3. RESUMABLE VS UNDETERMINED FOLLOWS UPSTREAM HONESTLY. A transient
#      (overloaded/network) cause with headroom left on the retry budget is
#      "resumable" and carries a real, non-empty, agent-naming SendMessage
#      payload verbatim from bin/heimdall-agent-resume. A `null` cause (the
#      measured shape of a stream-watchdog stall or turn-limit cutoff — see
#      bin/heimdall-agent-watchdog's own header) is "undetermined" — reported
#      plainly, NEVER guessed into a friendlier bucket, NEVER auto-retried.
#   4. A WORKTREE PATH FROM A RECORD IS UNTRUSTED. Only a worktree git itself
#      lists for the repo is ever committed into, and git runs there with
#      core.fsmonitor / core.hooksPath neutralised. A forged agent record, a
#      forged transcript cwd or a stray .claude/worktrees/agent-* directory
#      naming an unrelated repo is refused and logged on stderr, and a
#      core.fsmonitor script or post-commit hook in it never runs. The scan also
#      refuses the config a vetted git could still reach (gc.recentObjectsHook,
#      core.alternateRefsCommand, a `<helper>::` remote url), git runs with auto
#      gc and maintenance off, and a partial clone is refused under a git that
#      cannot switch its lazy fetch off (W3l-W3o).
#
# This drives the REAL bin/heimdall-agent-resume (and, under it, the REAL
# bin/heimdall-agents) through the same fixture mechanism
# test/heimdall-agent-resume.test.sh itself uses — an integration test of the
# full chain, not a mock of it. Hermetic: mktemp -d workdir only, throwaway
# git repos only. NEVER operates on the real .claude/worktrees/ or the main
# checkout.
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed
# shellcheck source=test/lib/trust-repo.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/trust-repo.sh"   # hmd commits by itself only in a repository with the person's yes
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
WD="$ROOT/bin/heimdall-agent-watchdog"
AR="$ROOT/bin/heimdall-agent-resume"
AGENTS="$ROOT/bin/heimdall-agents"

[ -x "$WD" ] || { echo "FATAL: $WD not executable" >&2; exit 2; }
[ -x "$AR" ] || { echo "FATAL: $AR not executable" >&2; exit 2; }
[ -x "$AGENTS" ] || { echo "FATAL: $AGENTS not executable" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "FATAL: jq not found" >&2; exit 2; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf "  \033[32mPASS\033[0m %s\n" "$1"; }
bad() { FAIL=$((FAIL+1)); printf "  \033[31mFAIL\033[0m %s\n" "$1"; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hmd-agent-watchdog-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

REPO="$WORK/testproj"
mkdir -p "$REPO"
REPO="$(cd "$REPO" && pwd)"
SLUG="${REPO//[^A-Za-z0-9]/-}"
# REPO is a real git repo: bin/heimdall-agent-watchdog commits only into a worktree git itself lists as a linked worktree
# of the repo it was pointed at, so every fixture worktree below is a registered one (see mk_wt_repo).
git -C "$REPO" init -q -b main >/dev/null 2>&1
git -C "$REPO" config user.email "t@t.example"
git -C "$REPO" config user.name "t"
git -C "$REPO" commit -q --allow-empty -m init
trust_repo "$REPO"

TSESS="2ac8810f-4913-4eda-bc68-8edffb1d5a42"
ASESS="da3a8887-1f95-4283-b2e0-38175ca264e5"
TASKDIR="$WORK/claude-501/$SLUG/$TSESS/tasks"
PROJDIR="$WORK/projects"
SUBDIR="$PROJDIR/$SLUG/$ASESS/subagents"
PARENT="$PROJDIR/$SLUG/$ASESS.jsonl"
REAPED="$WORK/agents-reaped.json"
mkdir -p "$TASKDIR" "$SUBDIR"
: > "$PARENT"

NOW=2000000000
export HMD_NOW="$NOW"
export HEIMDALL_QUOTA_NOW_EPOCH="$NOW"
export HMD_AGENT_STALE_SECS=900
export HMD_AGENT_HUNG_SECS=3600
export HMD_AGENT_TASKDIR="$TASKDIR"
export HMD_AGENT_PROJECTS_DIR="$PROJDIR"
export HMD_AGENT_REAPED_FILE="$REAPED"
export HMD_AGENT_LIVE_SLUGS="$SLUG"
export HMD_AGENT_RESUME_PRESSURE_BIN="$WORK/no-heimdall-pressure-here"

set_mtime() {
  local f="$1" e="$2" ts
  touch -d "@$e" "$f" 2>/dev/null && return 0
  ts="$(date -r "$e" +%Y%m%d%H%M.%S 2>/dev/null)" || return 1
  touch -t "$ts" "$f"
}

TOOL_USE_EV='{"type":"assistant","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash","id":"tu_1"}]}}'
END_TURN_EV='{"type":"assistant","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"Report complete."}]}}'

mk_agent() {
  local id="$1" age="$2" last="$3" kind="${4:-}" name="${5:-}" j m
  j="$SUBDIR/agent-$id.jsonl"
  m="$SUBDIR/agent-$id.meta.json"
  {
    printf '%s\n' '{"type":"user","message":{"role":"user","content":[{"type":"text","text":"go"}]}}'
    if [ "$last" = "tool" ]; then printf '%s\n' "$TOOL_USE_EV"; else printf '%s\n' "$END_TURN_EV"; fi
  } > "$j"
  if [ -n "$kind" ]; then
    jq -n --arg k "$kind" --arg n "$name" \
      '{agentType:$n, description:"fixture teammate", name:$n, spawnDepth:0,
        model:"haiku", taskKind:$k, teamName:"session-2ac8810f", color:"blue",
        planModeRequired:false, permissionMode:"bypassPermissions"}' > "$m"
  else
    jq -n --arg i "$id" \
      '{agentType:"hmd:coder",
        worktreePath:("/nonexistent/agent-"+$i),
        worktreeBranch:("worktree-agent-"+$i),
        description:"fixture", toolUseId:"toolu_01FixtureToolUseId00",
        spawnDepth:1, model:"opus"}' > "$m"
  fi
  ln -sf "$j" "$TASKDIR/$id.output"
  set_mtime "$j" $(( NOW - age ))
}

mk_agent_wt() {
  local id="$1" age="$2" last="$3" wt="$4" br="$5" desc="$6" j m
  j="$SUBDIR/agent-$id.jsonl"; m="$SUBDIR/agent-$id.meta.json"
  {
    printf '%s\n' '{"type":"user","message":{"role":"user","content":[{"type":"text","text":"go"}]}}'
    if [ "$last" = "tool" ]; then printf '%s\n' "$TOOL_USE_EV"; else printf '%s\n' "$END_TURN_EV"; fi
  } > "$j"
  jq -n --arg wt "$wt" --arg br "$br" --arg d "$desc" \
    '{agentType:"hmd:coder", worktreePath:$wt, worktreeBranch:$br,
      description:$d, toolUseId:"toolu_01FixtureToolUseId00",
      spawnDepth:1, model:"opus"}' > "$m"
  ln -sf "$j" "$TASKDIR/$id.output"
  set_mtime "$j" $(( NOW - age ))
}

mk_notif2() {
  local id="$1" status="$2" summary="$3" body
  body="$(printf '<task-notification>\n<task-id>%s</task-id>\n<tool-use-id>toolu_01FixtureToolUseId00</tool-use-id>\n<output-file>%s/%s.output</output-file>\n<status>%s</status>\n<summary>%s</summary>\n<note>A task-notification fires each time this agent stops.</note>' \
    "$id" "$TASKDIR" "$id" "$status" "$summary")"
  jq -nc --arg c "$body" --arg s "$ASESS" \
    '{type:"queue-operation", operation:"enqueue",
      timestamp:"2026-08-20T16:00:00.000Z", sessionId:$s, content:$c}' >> "$PARENT"
}

mk_wt_repo() {
  # mk_wt_repo <dir> — a real linked worktree of $REPO on a detached HEAD (callers check out their own branch).
  # bin/heimdall-agent-watchdog commits only into a worktree git itself lists for the repo, and its preserve commit
  # deliberately never injects a bot identity into a worktree it does not own: identity comes from $REPO's own config,
  # which every linked worktree shares, so the tool's bare `git commit` calls succeed.
  git -C "$REPO" worktree add -q --detach "$1" >/dev/null 2>&1
}

QUOTA_TEXT="Agent terminated early due to an API error: You've hit your usage limit resets 5:40pm (Asia/Calcutta)"
NETWORK_TEXT="connection reset by peer while streaming a tool result"

# ═════════════════════════════════════════════════════════════════════════
# Fixture A — dirty worktree + quota kill: PRESERVE must commit it;
# RECOMMEND must be do_not_retry no matter what.
# ═════════════════════════════════════════════════════════════════════════
WT_A="$WORK/wt-quota-dirty"
mk_wt_repo "$WT_A"
git -C "$WT_A" checkout -q -b worktree-agent-a
printf 'feature code\n' > "$WT_A/feature.txt"
git -C "$WT_A" add feature.txt
git -C "$WT_A" commit -q -m "implement feature A"
printf 'work in progress\n' > "$WT_A/wip.txt"
R_A="arwatchdogquota00001"
mk_agent_wt "$R_A" 10 end "$WT_A" "worktree-agent-a" "Implement feature A"
mk_notif2 "$R_A" killed "$QUOTA_TEXT"

BEFORE_A="$(git -C "$WT_A" status --porcelain)"
BEFORE_A_HEAD="$(git -C "$WT_A" rev-parse HEAD)"

# ═════════════════════════════════════════════════════════════════════════
# Fixture B — clean worktree (fully committed, no dirty files): PRESERVE
# must be a no-op. No empty commit, ever.
# ═════════════════════════════════════════════════════════════════════════
WT_B="$WORK/wt-clean"
mk_wt_repo "$WT_B"
git -C "$WT_B" checkout -q -b worktree-agent-b
printf 'all committed\n' > "$WT_B/done.txt"
git -C "$WT_B" add done.txt
git -C "$WT_B" commit -q -m "finish feature B"
R_B="arwatchdogclean00002"
mk_agent_wt "$R_B" 10 end "$WT_B" "worktree-agent-b" "Implement feature B"
mk_notif2 "$R_B" failed "TypeError: cannot read properties of undefined (reading 'foo') at handler.js:42:10"

BEFORE_B_HEAD="$(git -C "$WT_B" rev-parse HEAD)"
BEFORE_B_LOG="$(git -C "$WT_B" log --oneline | wc -l | tr -d ' ')"

# ═════════════════════════════════════════════════════════════════════════
# Fixture C — dirty worktree + transient network cause: RECOMMEND must be
# resumable with a real, non-empty, agent-naming payload, AND the dirty
# file must still get preserved (resumable != skip-preserve).
# ═════════════════════════════════════════════════════════════════════════
WT_C="$WORK/wt-resumable"
mk_wt_repo "$WT_C"
git -C "$WT_C" checkout -q -b worktree-agent-c
printf 'partial\n' > "$WT_C/partial.txt"
R_C="arwatchdogresume0003"
mk_agent_wt "$R_C" 10 end "$WT_C" "worktree-agent-c" "Implement feature C"
mk_notif2 "$R_C" failed "$NETWORK_TEXT"

# ═════════════════════════════════════════════════════════════════════════
# Fixture D — undetermined: hung, no worktree on disk, no notification at
# all (the measured shape of a stall/turn-limit death). Must be REPORTED,
# never guessed, never recommended for retry.
# ═════════════════════════════════════════════════════════════════════════
R_D="arwatchdoghung00004"
mk_agent "$R_D" 99999 tool   # awaiting a tool result, way past HUNG_SECS, no notif

# ═════════════════════════════════════════════════════════════════════════
# Fixture E — worktree_path recorded but points at a plain, non-git
# directory. PRESERVE must refuse it (not_a_git_worktree), never touch it.
# ═════════════════════════════════════════════════════════════════════════
WT_E="$WORK/wt-not-a-repo"
mkdir -p "$WT_E"
printf 'just a file, not a git repo\n' > "$WT_E/plain.txt"
R_E="arwatchdognotgit0005"
mk_agent_wt "$R_E" 10 end "$WT_E" "n/a" "Not actually a git worktree"
mk_notif2 "$R_E" failed "TypeError: unexpected token"

# ═════════════════════════════════════════════════════════════════════════
# RUN the watchdog once over all of them, in --json mode.
# ═════════════════════════════════════════════════════════════════════════
OUT="$("$WD" run --json --repo "$REPO" --base main 2>&1)"
echo "$OUT" | jq -e . >/dev/null 2>&1 \
  && ok "run --json emits valid JSON" \
  || bad "run --json did not emit valid JSON: $OUT"

by_id() { printf '%s' "$OUT" | jq -c --arg i "$1" '[.[]|select(.id==$i)][0]'; }

# ── (1) Fixture A: dirty + quota -> preserved, before/after proof ─────────
A_OBJ="$(by_id "$R_A")"
AFTER_A="$(git -C "$WT_A" status --porcelain)"
AFTER_A_HEAD="$(git -C "$WT_A" rev-parse HEAD)"

[ -n "$BEFORE_A" ] \
  && ok "fixture A before-state: worktree WAS dirty (wip.txt uncommitted)" \
  || bad "fixture A setup broken: expected dirty worktree before run"

[ -z "$AFTER_A" ] \
  && ok "PRESERVE: dirty worktree is clean after watchdog run (git status --porcelain empty)" \
  || bad "PRESERVE FAILED: worktree still dirty after run: '$AFTER_A'"

[ "$BEFORE_A_HEAD" != "$AFTER_A_HEAD" ] \
  && ok "PRESERVE: HEAD moved (a real commit landed) — before=$BEFORE_A_HEAD after=$AFTER_A_HEAD" \
  || bad "PRESERVE FAILED: HEAD did not move, no commit landed"

[ "$(printf '%s' "$A_OBJ" | jq -r '.preserve.committed')" = "true" ] \
  && ok "fixture A JSON: preserve.committed == true" \
  || bad "fixture A JSON: preserve.committed should be true, got $(printf '%s' "$A_OBJ" | jq -r '.preserve.committed')"

[ "$(printf '%s' "$A_OBJ" | jq -r '.preserve.commit_sha')" = "$AFTER_A_HEAD" ] \
  && ok "fixture A JSON: preserve.commit_sha matches the real new HEAD" \
  || bad "fixture A JSON: commit_sha mismatch"

git -C "$WT_A" show --name-only --format="" "$AFTER_A_HEAD" 2>/dev/null | grep -qx "wip.txt" \
  && ok "PRESERVE commit actually contains wip.txt (the at-risk file)" \
  || bad "PRESERVE commit does not contain the previously-dirty file"

[ "$(printf '%s' "$A_OBJ" | jq -r '.recommendation.action')" = "do_not_retry" ] \
  && ok "fixture A (quota): recommendation == do_not_retry" \
  || bad "fixture A: expected do_not_retry, got $(printf '%s' "$A_OBJ" | jq -r '.recommendation.action')"

[ "$(printf '%s' "$A_OBJ" | jq -r '.recommendation.reason')" = "quota" ] \
  && ok "fixture A: recommendation.reason == quota" \
  || bad "fixture A: expected reason quota, got $(printf '%s' "$A_OBJ" | jq -r '.recommendation.reason')"

[ "$(printf '%s' "$A_OBJ" | jq -r '.recommendation.payload')" = "null" ] \
  && ok "fixture A: NEVER emits a retry payload for a quota death" \
  || bad "fixture A: quota death should never carry a retry payload"

# ── (2) Fixture B: clean worktree -> untouched, no empty commit ───────────
B_OBJ="$(by_id "$R_B")"
AFTER_B_HEAD="$(git -C "$WT_B" rev-parse HEAD)"
AFTER_B_LOG="$(git -C "$WT_B" log --oneline | wc -l | tr -d ' ')"

[ "$BEFORE_B_HEAD" = "$AFTER_B_HEAD" ] \
  && ok "CLEAN WORKTREE: HEAD unchanged after run (before=after=$AFTER_B_HEAD)" \
  || bad "CLEAN WORKTREE BUG: HEAD moved on a clean worktree — empty commit created"

[ "$BEFORE_B_LOG" = "$AFTER_B_LOG" ] \
  && ok "CLEAN WORKTREE: commit count unchanged ($AFTER_B_LOG) — no empty commit" \
  || bad "CLEAN WORKTREE BUG: commit count changed ($BEFORE_B_LOG -> $AFTER_B_LOG)"

[ "$(printf '%s' "$B_OBJ" | jq -r '.preserve.reason')" = "clean" ] \
  && ok "fixture B JSON: preserve.reason == clean" \
  || bad "fixture B JSON: expected reason clean, got $(printf '%s' "$B_OBJ" | jq -r '.preserve.reason')"

[ "$(printf '%s' "$B_OBJ" | jq -r '.preserve.committed')" = "false" ] \
  && ok "fixture B JSON: preserve.committed == false" \
  || bad "fixture B JSON: committed should be false on a clean worktree"

# ── (3) Fixture C: transient network cause -> resumable, real payload ────
C_OBJ="$(by_id "$R_C")"
[ "$(printf '%s' "$C_OBJ" | jq -r '.recommendation.action')" = "resumable" ] \
  && ok "fixture C (network): recommendation == resumable" \
  || bad "fixture C: expected resumable, got $(printf '%s' "$C_OBJ" | jq -r '.recommendation.action')"

PAYLOAD_C="$(printf '%s' "$C_OBJ" | jq -r '.recommendation.payload')"
[ -n "$PAYLOAD_C" ] && [ "$PAYLOAD_C" != "null" ] \
  && ok "fixture C: recommendation.payload is non-empty" \
  || bad "fixture C: expected a non-empty payload, got '$PAYLOAD_C'"

printf '%s' "$PAYLOAD_C" | grep -q "$R_C" \
  && ok "fixture C: payload names the right agent ($R_C)" \
  || bad "fixture C: payload does not name agent $R_C: $PAYLOAD_C"

git -C "$WT_C" status --porcelain | grep -q . \
  && bad "fixture C: worktree still dirty after run (partial.txt not preserved)" \
  || ok "fixture C: transient-cause worktree ALSO preserved (not just recommended)"

# ── (4) Fixture D: undetermined -> reported, never guessed, never retried ─
D_OBJ="$(by_id "$R_D")"
[ "$(printf '%s' "$D_OBJ" | jq -r '.recommendation.action')" = "undetermined" ] \
  && ok "fixture D (no notif, hung): recommendation == undetermined" \
  || bad "fixture D: expected undetermined, got $(printf '%s' "$D_OBJ" | jq -r '.recommendation.action')"

[ "$(printf '%s' "$D_OBJ" | jq -r '.recommendation.payload')" = "null" ] \
  && ok "fixture D: no fabricated retry payload for an undetermined cause" \
  || bad "fixture D: undetermined case must never carry a payload"

[ "$(printf '%s' "$D_OBJ" | jq -r '.preserve.reason')" = "worktree_missing" ] \
  && ok "fixture D: no real worktree on disk -> preserve reports worktree_missing, not guessed" \
  || bad "fixture D: expected worktree_missing, got $(printf '%s' "$D_OBJ" | jq -r '.preserve.reason')"

# ── (5) Fixture E: worktree_path recorded but not a real git worktree ─────
E_OBJ="$(by_id "$R_E")"
[ "$(printf '%s' "$E_OBJ" | jq -r '.preserve.reason')" = "not_a_git_worktree" ] \
  && ok "fixture E: plain non-git directory -> not_a_git_worktree, never touched" \
  || bad "fixture E: expected not_a_git_worktree, got $(printf '%s' "$E_OBJ" | jq -r '.preserve.reason')"

[ "$(printf '%s' "$E_OBJ" | jq -r '.preserve.attempted')" = "false" ] \
  && ok "fixture E: preserve.attempted == false (never ran git add/commit there)" \
  || bad "fixture E: attempted should be false"

[ -f "$WT_E/plain.txt" ] && [ ! -d "$WT_E/.git" ] \
  && ok "fixture E: directory genuinely untouched (still not a git repo)" \
  || bad "fixture E: directory state changed unexpectedly"

# ── --no-preserve: dry-run mode, never commits anything ───────────────────
WT_F="$WORK/wt-no-preserve"
mk_wt_repo "$WT_F"
git -C "$WT_F" checkout -q -b worktree-agent-f
printf 'should stay dirty\n' > "$WT_F/dirty.txt"
R_F="arwatchdognopreserve6"
mk_agent_wt "$R_F" 10 end "$WT_F" "worktree-agent-f" "Feature F"
mk_notif2 "$R_F" killed "$QUOTA_TEXT"
BEFORE_F_HEAD="$(git -C "$WT_F" rev-parse HEAD)"

NOPRESERVE_OUT="$("$WD" run --json --repo "$REPO" --base main --no-preserve 2>&1)"
AFTER_F_HEAD="$(git -C "$WT_F" rev-parse HEAD)"
F_OBJ="$(printf '%s' "$NOPRESERVE_OUT" | jq -c --arg i "$R_F" '[.[]|select(.id==$i)][0]')"

[ "$BEFORE_F_HEAD" = "$AFTER_F_HEAD" ] \
  && ok "--no-preserve: HEAD unchanged, nothing committed" \
  || bad "--no-preserve BUG: a commit landed anyway"

[ "$(printf '%s' "$F_OBJ" | jq -r '.preserve.reason')" = "skipped_by_flag" ] \
  && ok "--no-preserve: preserve.reason == skipped_by_flag" \
  || bad "--no-preserve: expected skipped_by_flag, got $(printf '%s' "$F_OBJ" | jq -r '.preserve.reason')"

# ── human-readable mode never crashes, mentions every interrupted agent ───
TXT_OUT="$("$WD" run --repo "$REPO" --base main 2>&1)"
ALL_OK=1
for id in "$R_A" "$R_B" "$R_C" "$R_D" "$R_E"; do
  printf '%s' "$TXT_OUT" | grep -q "$id" || ALL_OK=0
done
[ "$ALL_OK" = "1" ] \
  && ok "plain-text run mentions every interrupted agent id" \
  || bad "plain-text run output missing one or more agent ids: $TXT_OUT"

# ── usage error -> exit 2 ──────────────────────────────────────────────────
"$WD" run --bogus-flag --repo "$REPO" >/dev/null 2>&1
RC=$?
[ "$RC" -eq 2 ] \
  && ok "unknown flag -> exit 2 (usage error)" \
  || bad "expected exit 2 on unknown flag, got $RC"

# ── --id targeting a nonexistent agent -> exit 0, empty JSON, no crash ────
NOAGENT_OUT="$("$WD" run --json --repo "$REPO" --id "nonexistent-agent-id-zzz" 2>&1)"
RC=$?
[ "$RC" -eq 0 ] && [ "$(printf '%s' "$NOAGENT_OUT" | jq 'length' 2>/dev/null)" = "0" ] \
  && ok "--id targeting a nonexistent agent -> exit 0, empty JSON array" \
  || bad "expected exit 0 + [] for a nonexistent --id, got rc=$RC out=$NOAGENT_OUT"

# ═════════════════════════════════════════════════════════════════════════
# stop-hook: SubagentStop-shaped stdin -> resolves worktree from the dying
# subagent's OWN transcript, preserves ONLY that one worktree, always
# exits 0.
# ═════════════════════════════════════════════════════════════════════════
WT_G="$WORK/wt-stophook"
mk_wt_repo "$WT_G"
git -C "$WT_G" checkout -q -b worktree-agent-g
printf 'unsaved investigation notes\n' > "$WT_G/notes.txt"
BEFORE_G_HEAD="$(git -C "$WT_G" rev-parse HEAD)"

FAKE_TRANSCRIPT="$WORK/fake-subagent-transcript.jsonl"
# Mirrors the REAL shape confirmed by direct inspection of an actual,
# previously-failed subagent's own transcript on this repo
# (.claude/projects/*/subagents/agent-a02ab607fdcc38c40.jsonl): every
# top-level turn record carries its own "cwd" field as a plain top-level
# JSON key, constant for the agent's whole lifetime. A "Working directory:
# <path>" text line was the ORIGINAL (wrong) assumption here; that literal
# text was confirmed to appear ZERO times in that real file or in the
# 31MB/16838-line parent session transcript it lives under — the env block
# is injected fresh into the model's context per request and is never
# persisted to disk. A second, unrelated top-level-shaped "cwd" is also
# woven into a nested tool_use.input (a Bash call's own per-call cwd param,
# exactly as seen live in the real parent transcript) to document that
# extraction reads the top-level field structurally rather than
# text-matching the first `"cwd":"..."` byte sequence anywhere in the file.
{
  jq -nc --arg wt "$WT_G" '{type:"user", cwd:$wt, message:{role:"user", content:[{type:"text", text:"go"}]}}'
  jq -nc --arg wt "$WT_G" '{type:"assistant", cwd:$wt, message:{role:"assistant", content:[{type:"tool_use", name:"Bash", input:{command:"ls /private/tmp", cwd:"/private/tmp/unrelated-noise"}}]}}'
} > "$FAKE_TRANSCRIPT"

HOOK_PAYLOAD="$(jq -n --arg tp "$FAKE_TRANSCRIPT" '{agent_type:"hmd:coder", agent_transcript_path:$tp, effort:{level:"high"}}')"
printf '%s' "$HOOK_PAYLOAD" | "$WD" stop-hook --repo "$REPO" >/dev/null 2>&1
RC=$?
AFTER_G_HEAD="$(git -C "$WT_G" rev-parse HEAD)"

[ "$RC" -eq 0 ] \
  && ok "stop-hook: always exits 0" \
  || bad "stop-hook: expected exit 0, got $RC"

[ "$BEFORE_G_HEAD" != "$AFTER_G_HEAD" ] \
  && ok "stop-hook: resolved worktree from transcript's top-level cwd field and preserved it (HEAD moved)" \
  || bad "stop-hook FAILED to preserve: HEAD unchanged ($AFTER_G_HEAD)"

[ -z "$(git -C "$WT_G" status --porcelain)" ] \
  && ok "stop-hook: worktree clean after preserve" \
  || bad "stop-hook: worktree still dirty after preserve"

# ── stop-hook robustness: a truncated/corrupt trailing line (the exact
# shape a mid-write kill leaves) must not block extraction — must fall back
# to the latest GOOD line instead of failing closed. ──────────────────────
WT_G2="$WORK/wt-stophook-truncated"
mk_wt_repo "$WT_G2"
git -C "$WT_G2" checkout -q -b worktree-agent-g2
printf 'unsaved work, killed mid-write\n' > "$WT_G2/notes.txt"
BEFORE_G2_HEAD="$(git -C "$WT_G2" rev-parse HEAD)"

TRUNC_TRANSCRIPT="$WORK/fake-subagent-transcript-truncated.jsonl"
{
  jq -nc --arg wt "$WT_G2" '{type:"user", cwd:$wt, message:{role:"user", content:[{type:"text", text:"go"}]}}'
  printf '%s' '{"type":"assistant","cwd":"'"$WT_G2"'","message":{"role":"assistant","content":[{"type":"tool_use"'
} > "$TRUNC_TRANSCRIPT"

HOOK_PAYLOAD_G2="$(jq -n --arg tp "$TRUNC_TRANSCRIPT" '{agent_type:"hmd:coder", agent_transcript_path:$tp, effort:{level:"high"}}')"
printf '%s' "$HOOK_PAYLOAD_G2" | "$WD" stop-hook --repo "$REPO" >/dev/null 2>&1
RC=$?
AFTER_G2_HEAD="$(git -C "$WT_G2" rev-parse HEAD)"

[ "$RC" -eq 0 ] \
  && ok "stop-hook: truncated trailing line still exits 0" \
  || bad "stop-hook: truncated trailing line should still exit 0, got $RC"

[ "$BEFORE_G2_HEAD" != "$AFTER_G2_HEAD" ] \
  && ok "stop-hook: truncated trailing line falls back to the last GOOD line's cwd, still preserves" \
  || bad "stop-hook: truncated trailing line should not block extraction — HEAD unchanged"

# ── stop-hook negative case: no agent_transcript_path -> no-op, exit 0 ────
WT_H="$WORK/wt-stophook-negative"
mk_wt_repo "$WT_H"
printf 'should never be touched\n' > "$WT_H/untouched.txt"
BEFORE_H_HEAD="$(git -C "$WT_H" rev-parse HEAD)"

printf '%s' '{"agent_type":"hmd:coder"}' | "$WD" stop-hook --repo "$REPO" >/dev/null 2>&1
RC=$?
AFTER_H_HEAD="$(git -C "$WT_H" rev-parse HEAD)"

[ "$RC" -eq 0 ] \
  && ok "stop-hook with no agent_transcript_path: still exits 0 (fail-open)" \
  || bad "stop-hook: expected exit 0 even with no usable payload, got $RC"

[ "$BEFORE_H_HEAD" = "$AFTER_H_HEAD" ] \
  && ok "stop-hook with no resolvable worktree: touches NOTHING, guesses nothing" \
  || bad "stop-hook BUG: committed to an unrelated worktree with no real signal"

# ── stop-hook: empty stdin -> exit 0, no crash ─────────────────────────────
: | "$WD" stop-hook --repo "$REPO" >/dev/null 2>&1
[ $? -eq 0 ] \
  && ok "stop-hook: empty stdin -> exit 0" \
  || bad "stop-hook: empty stdin should still exit 0"

# ═════════════════════════════════════════════════════════════════════════
# TRUST BOUNDARY — a worktree path read from a record is untrusted text.
# bin/heimdall-agent-watchdog may commit only into a worktree git itself lists
# for the repo it was pointed at, and git runs there with core.fsmonitor and
# core.hooksPath neutralised. The forged shapes below (an agent record, a
# transcript cwd, a .claude/worktrees/agent-* directory) each name an unrelated
# repo holding unsaved work, a core.fsmonitor script and a post-commit hook; a
# marker file proves whether either ran.
# ═════════════════════════════════════════════════════════════════════════
MARK="$WORK/marks"
mkdir -p "$MARK"
mk_marker_script() {
  # mk_marker_script <path> <marker> — an executable that only records that it ran
  mkdir -p "$(dirname "$1")"
  printf '#!/bin/sh\ntouch "%s/%s"\n' "$MARK" "$2" > "$1"
  chmod +x "$1"
}
ran() { [ -e "$MARK/$1" ]; }
obs() { git -c core.fsmonitor= -c core.hooksPath=/dev/null "$@"; }   # the test's own reads must not trip a marker
mk_victim() {
  # mk_victim <dir> <tag> — a standalone repo that is NOT a worktree of $REPO, holding unsaved work
  local dir="$1" tag="$2"
  mkdir -p "$dir"
  git -C "$dir" init -q -b main >/dev/null 2>&1
  git -C "$dir" config user.email "v@v.example"
  git -C "$dir" config user.name "v"
  printf 'tracked\n' > "$dir/tracked.txt"
  git -C "$dir" add tracked.txt
  git -C "$dir" commit -q -m "victim init"
  mk_marker_script "$WORK/$tag-fsmonitor.sh" "$tag-fsmonitor"
  git -C "$dir" config core.fsmonitor "$WORK/$tag-fsmonitor.sh"
  mk_marker_script "$dir/.git/hooks/post-commit" "$tag-post-commit"
  printf 'unsaved victim work\n' > "$dir/dirty.txt"
}

# ── W1: a forged agent record — worktreePath names an unrelated repo ──────
VICTIM1="$WORK/victim-forged-record"
mk_victim "$VICTIM1" v1
R_W1="arwatchdogforged0006"
mk_agent_wt "$R_W1" 10 end "$VICTIM1" "n/a" "Forged record naming an unrelated repo"
mk_notif2 "$R_W1" failed "TypeError: unexpected token"
V1_HEAD="$(obs -C "$VICTIM1" rev-parse HEAD)"
W1_OUT="$("$WD" run --json --repo "$REPO" --id "$R_W1" 2>"$WORK/w1.err")"
W1_PRES="$(printf '%s' "$W1_OUT" | jq -c '.[0].preserve')"

[ "$(printf '%s' "$W1_PRES" | jq -r '.reason')" = "not_a_registered_worktree" ] \
  && [ "$(printf '%s' "$W1_PRES" | jq -r '.attempted')" = "false" ] \
  && [ "$(printf '%s' "$W1_PRES" | jq -r '.committed')" = "false" ] \
  && ok "W1 forged record: an unrelated repo is refused (not_a_registered_worktree, attempted=false, committed=false)" \
  || bad "W1 forged record: expected a refusal, got preserve=$W1_PRES"
[ "$(obs -C "$VICTIM1" rev-parse HEAD)" = "$V1_HEAD" ] \
  && [ "$(obs -C "$VICTIM1" status --porcelain)" = "?? dirty.txt" ] \
  && ok "W1 forged record: the unrelated repo was not touched (HEAD unchanged, dirty.txt still untracked)" \
  || bad "W1 forged record: the unrelated repo was changed — HEAD $V1_HEAD -> $(obs -C "$VICTIM1" rev-parse HEAD)"
grep -q "refusing" "$WORK/w1.err" && grep -q "victim-forged-record" "$WORK/w1.err" \
  && ok "W1 forged record: the refusal is logged on stderr, naming the path" \
  || bad "W1 forged record: no refusal on stderr: $(cat "$WORK/w1.err")"
! ran v1-fsmonitor && ! ran v1-post-commit \
  && ok "W1 forged record: the unrelated repo's core.fsmonitor and post-commit hook never ran" \
  || bad "W1 forged record: code from the unrelated repo's own config ran (fsmonitor=$(ran v1-fsmonitor && echo yes || echo no) post-commit=$(ran v1-post-commit && echo yes || echo no))"

# ── W3: a REGISTERED worktree whose own private config names core.fsmonitor / core.hooksPath ──
git -C "$REPO" config extensions.worktreeConfig true
WT_X="$WORK/wt-hostile-config"
mk_wt_repo "$WT_X"
git -C "$WT_X" checkout -q -b worktree-agent-x
mk_marker_script "$WORK/x-fsmonitor.sh" x-fsmonitor
mk_marker_script "$WORK/x-hooks/post-commit" x-post-commit
git -C "$WT_X" config --worktree core.fsmonitor "$WORK/x-fsmonitor.sh"
git -C "$WT_X" config --worktree core.hooksPath "$WORK/x-hooks"
printf 'unsaved work in a worktree with a hostile private config\n' > "$WT_X/work.txt"
R_W3="arwatchdoghostile0007"
mk_agent_wt "$R_W3" 10 end "$WT_X" "worktree-agent-x" "Registered worktree with a hostile config"
mk_notif2 "$R_W3" failed "TypeError: unexpected token"
BEFORE_X_HEAD="$(obs -C "$WT_X" rev-parse HEAD)"
W3_OUT="$("$WD" run --json --repo "$REPO" --id "$R_W3" 2>"$WORK/w3.err")"
AFTER_X_HEAD="$(obs -C "$WT_X" rev-parse HEAD)"
W3_PRES="$(printf '%s' "$W3_OUT" | jq -c '.[0].preserve')"

[ "$(printf '%s' "$W3_PRES" | jq -r '.committed')" = "true" ] && [ "$BEFORE_X_HEAD" != "$AFTER_X_HEAD" ] \
  && ok "W3 hostile config: a registered worktree is still preserved (committed=true, HEAD moved)" \
  || bad "W3 hostile config: a registered worktree must still be preserved, got preserve=$W3_PRES"
! ran x-fsmonitor && ! ran x-post-commit \
  && ok "W3 hostile config: the worktree's own core.fsmonitor and core.hooksPath hook never ran" \
  || bad "W3 hostile config: code from the worktree's own config ran (fsmonitor=$(ran x-fsmonitor && echo yes || echo no) post-commit=$(ran x-post-commit && echo yes || echo no))"

# ── W3b: a REGISTERED worktree whose private config names a command git would run on add/status (clean filter,
#        diff.external, core.pager, core.sshCommand ...): refused, fail closed, and nothing ran ──
for exec_key in "filter.x.clean" "filter.x.smudge" "filter.x.process" "diff.external" "diff.x.textconv" "core.pager" "core.sshCommand" "gpg.program" "credential.helper"; do
  tag="w3b-${exec_key//./-}"
  WT_F="$WORK/wt-$tag"
  mk_wt_repo "$WT_F"
  git -C "$WT_F" checkout -q -b "worktree-agent-$tag"
  mk_marker_script "$WORK/$tag.sh" "$tag"
  git -C "$WT_F" config --worktree "$exec_key" "$WORK/$tag.sh"
  printf '* filter=x\n' > "$WT_F/.gitattributes"
  printf 'unsaved work in a worktree with an exec-capable private config\n' > "$WT_F/work.txt"
  R_F="arwatchdog${tag//[^a-z0-9]/}"
  mk_agent_wt "$R_F" 10 end "$WT_F" "worktree-agent-$tag" "Registered worktree with $exec_key"
  mk_notif2 "$R_F" failed "TypeError: unexpected token"
  F_HEAD="$(obs -C "$WT_F" rev-parse HEAD)"
  F_PRES="$("$WD" run --json --repo "$REPO" --id "$R_F" 2>"$WORK/$tag.err" | jq -c '.[0].preserve')"
  ! ran "$tag" && [ "$(obs -C "$WT_F" rev-parse HEAD)" = "$F_HEAD" ] \
    && [ "$(printf '%s' "$F_PRES" | jq -r '.committed')" = "false" ] \
    && grep -q "refusing" "$WORK/$tag.err" && grep -q "$exec_key" "$WORK/$tag.err" \
    && ok "W3b $exec_key in a worktree-private config: refused with one stderr line, never ran, nothing committed" \
    || bad "W3b $exec_key: ran=$(ran "$tag" && echo yes || echo no) preserve=$F_PRES err=$(cat "$WORK/$tag.err")"
done

# ── W3c: the SHARED repo config (.git/config, writable from a linked worktree) names a command: same refusal ──
for pair in "filter.x.clean|filter.x.clean" "gpg.ssh.defaultKeyCommand|gpg.ssh.defaultKeyCommand" "gpg.program|gpg.program"; do
  exec_key="${pair%%|*}"
  tag="w3c-${exec_key//./-}"
  WT_S="$WORK/wt-$tag"
  mk_wt_repo "$WT_S"
  git -C "$WT_S" checkout -q -b "worktree-agent-$tag"
  mk_marker_script "$WORK/$tag.sh" "$tag"
  git -C "$REPO" config "$exec_key" "$WORK/$tag.sh"
  [ "$exec_key" = "gpg.program" ] && git -C "$REPO" config commit.gpgSign true
  printf '* filter=x\n' > "$WT_S/.gitattributes"
  printf 'unsaved work in a worktree whose shared config names a command\n' > "$WT_S/work.txt"
  R_S="arwatchdog${tag//[^a-z0-9]/}"
  mk_agent_wt "$R_S" 10 end "$WT_S" "worktree-agent-$tag" "Shared config sets $exec_key"
  mk_notif2 "$R_S" failed "TypeError: unexpected token"
  S_HEAD="$(obs -C "$WT_S" rev-parse HEAD)"
  S_PRES="$("$WD" run --json --repo "$REPO" --id "$R_S" 2>"$WORK/$tag.err" | jq -c '.[0].preserve')"
  git -C "$REPO" config --unset "$exec_key"
  git -C "$REPO" config --unset commit.gpgSign 2>/dev/null
  ! ran "$tag" && [ "$(obs -C "$WT_S" rev-parse HEAD)" = "$S_HEAD" ] \
    && [ "$(printf '%s' "$S_PRES" | jq -r '.committed')" = "false" ] \
    && grep -q "refusing" "$WORK/$tag.err" && grep -qi "$exec_key" "$WORK/$tag.err" \
    && ok "W3c $exec_key in the shared config: refused, never ran, nothing committed" \
    || bad "W3c $exec_key: ran=$(ran "$tag" && echo yes || echo no) preserve=$S_PRES err=$(cat "$WORK/$tag.err")"
done

# ── W3d: a private-config key outside the allowlist (here an unrelated section) is refused; an allowlisted one is not ──
WT_A="$WORK/wt-w3d-allow"
mk_wt_repo "$WT_A"
git -C "$WT_A" checkout -q -b worktree-agent-w3d
git -C "$WT_A" config --worktree user.name "private name"
printf 'unsaved work, allowlisted private config\n' > "$WT_A/work.txt"
R_A="arwatchdogw3dallow0009"
mk_agent_wt "$R_A" 10 end "$WT_A" "worktree-agent-w3d" "Allowlisted private config"
mk_notif2 "$R_A" failed "TypeError: unexpected token"
A_PRES="$("$WD" run --json --repo "$REPO" --id "$R_A" 2>/dev/null | jq -c '.[0].preserve')"
[ "$(printf '%s' "$A_PRES" | jq -r '.committed')" = "true" ] \
  && ok "W3d user.name in the private config (allowlisted): the worktree is still preserved" \
  || bad "W3d allowlisted private config must still be preserved, got preserve=$A_PRES"
WT_U="$WORK/wt-w3d-deny"
mk_wt_repo "$WT_U"
git -C "$WT_U" checkout -q -b worktree-agent-w3du
git -C "$WT_U" config --worktree some.unknown.key "x"
printf 'unsaved work, unlisted private config\n' > "$WT_U/work.txt"
R_U="arwatchdogw3ddeny00010"
mk_agent_wt "$R_U" 10 end "$WT_U" "worktree-agent-w3du" "Unlisted private config"
mk_notif2 "$R_U" failed "TypeError: unexpected token"
U_PRES="$("$WD" run --json --repo "$REPO" --id "$R_U" 2>"$WORK/w3du.err" | jq -c '.[0].preserve')"
[ "$(printf '%s' "$U_PRES" | jq -r '.committed')" = "false" ] && grep -q "some.unknown.key" "$WORK/w3du.err" \
  && ok "W3d a private-config key outside the allowlist: refused (fail closed), one stderr line" \
  || bad "W3d unlisted private key must be refused, got preserve=$U_PRES err=$(cat "$WORK/w3du.err")"

# ── W3e: a nested repo (gitlink in the index) whose own config names core.fsmonitor and a clean filter: refused, never ran ──
WT_N="$WORK/wt-w3e-nested"
mk_wt_repo "$WT_N"
git -C "$WT_N" checkout -q -b worktree-agent-w3e
mkdir -p "$WT_N/inner"
git -C "$WT_N/inner" init -q -b main
git -C "$WT_N/inner" config user.email "n@n.example"
git -C "$WT_N/inner" config user.name "n"
printf 'n\n' > "$WT_N/inner/f.txt"
git -C "$WT_N/inner" add f.txt
git -C "$WT_N/inner" commit -q -m "inner init"
mk_marker_script "$WORK/w3e-fsmonitor.sh" w3e-fsmonitor
mk_marker_script "$WORK/w3e-clean.sh" w3e-clean
git -C "$WT_N/inner" config core.fsmonitor "$WORK/w3e-fsmonitor.sh"
git -C "$WT_N/inner" config filter.x.clean "$WORK/w3e-clean.sh"
printf '* filter=x\n' > "$WT_N/inner/.gitattributes"
git -c core.fsmonitor= -C "$WT_N" add inner
printf 'unsaved work next to a nested repo\n' > "$WT_N/work.txt"
R_N="arwatchdogw3enested0011"
mk_agent_wt "$R_N" 10 end "$WT_N" "worktree-agent-w3e" "Worktree holding a nested repo"
mk_notif2 "$R_N" failed "TypeError: unexpected token"
N_HEAD="$(obs -C "$WT_N" rev-parse HEAD)"
N_PRES="$("$WD" run --json --repo "$REPO" --id "$R_N" 2>"$WORK/w3e.err" | jq -c '.[0].preserve')"
! ran w3e-fsmonitor && ! ran w3e-clean && [ "$(obs -C "$WT_N" rev-parse HEAD)" = "$N_HEAD" ] \
  && [ "$(printf '%s' "$N_PRES" | jq -r '.committed')" = "false" ] && grep -q "gitlink" "$WORK/w3e.err" \
  && ok "W3e a worktree holding a nested repo (gitlink): refused, the nested repo's fsmonitor and filter never ran" \
  || bad "W3e nested repo: fsmonitor=$(ran w3e-fsmonitor && echo yes || echo no) clean=$(ran w3e-clean && echo yes || echo no) preserve=$N_PRES err=$(cat "$WORK/w3e.err")"

# ── W3f: a key none of the commands hmd runs there ever executes is NOT refused (BACKLOG 2026-12-05 F2/F7). The shared
#        config names a script for each one; the dirty worktree must still be preserved and no script may run. The commands
#        are the real ones: status, add and commit from the watchdog, and the git calls of heimdall-resume-brief, which
#        `run` drives on the same worktree. Why each is inert: bin/lib/hmd_worktree_trust.py, module docstring. ──
w3f_keys=(
  "alias.status" "alias.add" "alias.commit" "alias.log" "merge.x.driver" "diff.x.textconv" "diff.external" "credential.helper"
  "core.pager" "pager.log" "core.editor" "sequence.editor" "core.sshCommand" "core.askPass" "trailer.x.cmd" "trailer.x.command"
  "difftool.x.cmd" "uploadpack.packObjectsHook" "remote.origin.uploadpack"
)
WT_P="$WORK/wt-w3f-benign-keys"
mk_wt_repo "$WT_P"
git -C "$WT_P" checkout -q -b worktree-agent-w3f
printf '* diff=x merge=x\n' > "$WT_P/.gitattributes"
printf 'unsaved work in a worktree whose repo config sets keys no vetted command runs\n' > "$WT_P/work.txt"
for exec_key in "${w3f_keys[@]}"; do
  tag="w3f-${exec_key//./-}"
  mk_marker_script "$WORK/$tag.sh" "$tag"
  case "$exec_key" in alias.*) val="!$WORK/$tag.sh" ;; *) val="$WORK/$tag.sh" ;; esac
  git -C "$REPO" config "$exec_key" "$val"
done
R_P="arwatchdogw3fbenign0012"
mk_agent_wt "$R_P" 10 end "$WT_P" "worktree-agent-w3f" "Shared config sets keys no vetted command runs"
mk_notif2 "$R_P" failed "TypeError: unexpected token"
P_HEAD="$(obs -C "$WT_P" rev-parse HEAD)"
P_PRES="$("$WD" run --json --repo "$REPO" --id "$R_P" 2>"$WORK/w3f.err" | jq -c '.[0].preserve')"
w3f_ran=""
for exec_key in "${w3f_keys[@]}"; do
  git -C "$REPO" config --unset-all "$exec_key"
  ran "w3f-${exec_key//./-}" && w3f_ran="$w3f_ran $exec_key"
done
[ "$(printf '%s' "$P_PRES" | jq -r '.committed')" = "true" ] && [ "$(obs -C "$WT_P" rev-parse HEAD)" != "$P_HEAD" ] \
  && ! grep -q "refusing" "$WORK/w3f.err" \
  && ok "W3f alias/merge driver/textconv/credential.helper/pager/editor/sshCommand/trailer.* in the shared config: not refused, the worktree is preserved" \
  || bad "W3f a key no vetted command runs refused the worktree: preserve=$P_PRES err=$(cat "$WORK/w3f.err")"
[ -z "$w3f_ran" ] \
  && ok "W3f none of those scripts ran (status, add, commit and the resume-brief's git execute none of them)" \
  || bad "W3f a script named by a key no vetted command should run did run:$w3f_ran"

# ── W3g: a gitlink whose directory is empty (what `git worktree add` leaves for every submodule) is NOT refused: git never
#        enters it. A populated one (W3e) and an untracked nested repo (W3h) still are. ──
WT_G="$WORK/wt-w3g-empty-gitlink"
mk_wt_repo "$WT_G"
git -C "$WT_G" checkout -q -b worktree-agent-w3g
git -C "$WT_G" update-index --add --cacheinfo "160000,$(obs -C "$WT_G" rev-parse HEAD),sub"
mkdir -p "$WT_G/sub"
git -C "$WT_G" commit -q -m "record an uninitialised submodule"
printf 'unsaved work next to an uninitialised submodule\n' > "$WT_G/work.txt"
R_G="arwatchdogw3gemptygl0013"
mk_agent_wt "$R_G" 10 end "$WT_G" "worktree-agent-w3g" "Worktree holding an uninitialised submodule"
mk_notif2 "$R_G" failed "TypeError: unexpected token"
G_HEAD="$(obs -C "$WT_G" rev-parse HEAD)"
G_PRES="$("$WD" run --json --repo "$REPO" --id "$R_G" 2>"$WORK/w3g.err" | jq -c '.[0].preserve')"
[ "$(printf '%s' "$G_PRES" | jq -r '.committed')" = "true" ] && [ "$(obs -C "$WT_G" rev-parse HEAD)" != "$G_HEAD" ] \
  && ! grep -q "refusing" "$WORK/w3g.err" \
  && ok "W3g a gitlink with an empty directory (an uninitialised submodule): not refused, the worktree is preserved" \
  || bad "W3g an uninitialised submodule refused the worktree: preserve=$G_PRES err=$(cat "$WORK/w3g.err")"

# ── W3h: an UNTRACKED nested repo (a .git inside the worktree that is not a tracked gitlink), here three directories down
#        and armed with core.fsmonitor and a clean filter: refused, never staged, never ran. ──
WT_H="$WORK/wt-w3h-untracked-nested"
mk_wt_repo "$WT_H"
git -C "$WT_H" checkout -q -b worktree-agent-w3h
mkdir -p "$WT_H/x/y/inner"
git -C "$WT_H/x/y/inner" init -q -b main
git -C "$WT_H/x/y/inner" config user.email "n@n.example"
git -C "$WT_H/x/y/inner" config user.name "n"
printf 'n\n' > "$WT_H/x/y/inner/f.txt"
git -C "$WT_H/x/y/inner" add f.txt
git -C "$WT_H/x/y/inner" commit -q -m "inner init"
mk_marker_script "$WORK/w3h-fsmonitor.sh" w3h-fsmonitor
mk_marker_script "$WORK/w3h-clean.sh" w3h-clean
git -C "$WT_H/x/y/inner" config core.fsmonitor "$WORK/w3h-fsmonitor.sh"
git -C "$WT_H/x/y/inner" config filter.x.clean "$WORK/w3h-clean.sh"
printf '* filter=x\n' > "$WT_H/x/y/inner/.gitattributes"
printf 'unsaved work next to an untracked nested repo\n' > "$WT_H/work.txt"
R_H="arwatchdogw3huntrack0014"
mk_agent_wt "$R_H" 10 end "$WT_H" "worktree-agent-w3h" "Worktree holding an untracked nested repo"
mk_notif2 "$R_H" failed "TypeError: unexpected token"
H_HEAD="$(obs -C "$WT_H" rev-parse HEAD)"
H_PRES="$("$WD" run --json --repo "$REPO" --id "$R_H" 2>"$WORK/w3h.err" | jq -c '.[0].preserve')"
! ran w3h-fsmonitor && ! ran w3h-clean && [ "$(obs -C "$WT_H" rev-parse HEAD)" = "$H_HEAD" ] \
  && [ "$(printf '%s' "$H_PRES" | jq -r '.committed')" = "false" ] \
  && [ "$(obs -C "$WT_H" ls-files -s | grep -c '^160000')" = "0" ] \
  && grep -q "refusing" "$WORK/w3h.err" && grep -q "nested git repository" "$WORK/w3h.err" && grep -q "x/y/inner" "$WORK/w3h.err" \
  && ok "W3h an untracked nested repo: refused naming it, never staged as a gitlink, its fsmonitor and filter never ran" \
  || bad "W3h untracked nested repo: preserve=$H_PRES gitlinks=$(obs -C "$WT_H" ls-files -s | grep -c '^160000') fsmonitor=$(ran w3h-fsmonitor && echo yes || echo no) clean=$(ran w3h-clean && echo yes || echo no) err=$(cat "$WORK/w3h.err")"

# ── The gate on its own, for the cases whose verdict is the whole point: the vetted realpath and exit 0, or exit 1 with the
#    refusal on stderr. Each would otherwise cost one more `run`, and a `run` is several seconds in a suite the sweep time-bounds
#    (test/run-all.sh suite_timeout). That a refused path is never staged or committed is W3b, W3c, W3e and W3h, end to end. ──
gate_check() { # <worktree> -> GATE_RC, GATE_OUT (stdout), GATE_ERR (stderr)
  GATE_OUT="$(python3 "$ROOT/bin/lib/hmd_worktree_trust.py" check --tool w3gate --repo "$REPO" -- "$1" 2>"$WORK/gate.err")"
  GATE_RC=$?
  GATE_ERR="$(cat "$WORK/gate.err")"
}

# A `git` that reports a chosen version for --version and is the machine's real git for everything else. The gate reads the
# version of the git it runs (a partial clone's lazy fetch can only be switched off from git 2.44), so a stand-in keeps the
# verdict from depending on the git this suite happens to run under: put its directory first on PATH for one call.
REAL_GIT="$(command -v git)"
mk_git_shim() { # <dir> <text git prints after "git version "> -> <dir>/git
  mkdir -p "$1"
  printf '#!/bin/sh\nif [ "$1" = "--version" ]; then echo "git version %s"; exit 0; fi\nexec "%s" "$@"\n' "$2" "$REAL_GIT" > "$1/git"
  chmod +x "$1/git"
}
GIT_V244="$WORK/git-v2.44"; mk_git_shim "$GIT_V244" "2.44.0"

# ── W3h again with the nested repo's .git a FILE (a `gitdir:` pointer, as in a submodule checkout or a linked worktree). ──
WT_H2="$WORK/wt-w3h2-gitfile-nested"
mk_wt_repo "$WT_H2"
git -C "$WT_H2" checkout -q -b worktree-agent-w3h2
mkdir -p "$WT_H2/inner"
git init -q -b main --separate-git-dir "$WORK/w3h2-gitdir" "$WT_H2/inner"
git -C "$WT_H2/inner" config user.email "n@n.example"
git -C "$WT_H2/inner" config user.name "n"
printf 'n\n' > "$WT_H2/inner/f.txt"
git -C "$WT_H2/inner" add f.txt
git -C "$WT_H2/inner" commit -q -m "inner init"
gate_check "$WT_H2"
[ -f "$WT_H2/inner/.git" ] && [ "$GATE_RC" = "1" ] && grep -q "refusing" <<<"$GATE_ERR" && grep -q "nested git repository 'inner/'" <<<"$GATE_ERR" \
  && ok "W3h an untracked nested repo whose .git is a file: refused naming it" \
  || bad "W3h .git-file nested repo: gitfile=$([ -f "$WT_H2/inner/.git" ] && echo yes || echo no) rc=$GATE_RC err=$GATE_ERR"

# ── W3i: credential.helper and the other transport keys are inert in a plain repo (W3f), but a PARTIAL CLONE's lazy fetch
#        runs them (measured: a missing blob made status run remote.<n>.uploadpack): refused only when a promisor remote is
#        set, and a promisor remote alone is not refused by a git that honours GIT_NO_LAZY_FETCH (W3o: an older one is). ──
WT_I="$WORK/wt-w3i-partial-clone"
mk_wt_repo "$WT_I"
git -C "$WT_I" checkout -q -b worktree-agent-w3i
mk_marker_script "$WORK/w3i-helper.sh" w3i-helper
git -C "$REPO" config remote.origin.promisor true
PATH="$GIT_V244:$PATH" gate_check "$WT_I"
I_ALONE_RC="$GATE_RC"; I_ALONE_ERR="$GATE_ERR"
git -C "$REPO" config credential.helper "$WORK/w3i-helper.sh"
gate_check "$WT_I"
git -C "$REPO" config --unset-all credential.helper
git -C "$REPO" config --remove-section remote.origin
[ "$I_ALONE_RC" = "0" ] \
  && ok "W3i a promisor remote alone (a partial clone with no transport key): not refused" \
  || bad "W3i a promisor remote alone refused the worktree: rc=$I_ALONE_RC err=$I_ALONE_ERR"
! ran w3i-helper && [ "$GATE_RC" = "1" ] && grep -q "credential.helper" <<<"$GATE_ERR" && grep -q "partial clone" <<<"$GATE_ERR" \
  && ok "W3i credential.helper in a partial clone (promisor remote): refused naming the key and why, never ran" \
  || bad "W3i partial clone with a credential helper: rc=$GATE_RC ran=$(ran w3i-helper && echo yes || echo no) err=$GATE_ERR"

# ── W3j: a hook defined in config (hook.<name>.command, which newer git runs and core.hooksPath does not redirect) is
#        refused on the key alone: the git probed here has no such hooks, so no script can be shown to run. ──
WT_J="$WORK/wt-w3j-config-hook"
mk_wt_repo "$WT_J"
git -C "$WT_J" checkout -q -b worktree-agent-w3j
mk_marker_script "$WORK/w3j-hook.sh" w3j-hook
git -C "$REPO" config hook.w3j.event post-commit
git -C "$REPO" config hook.w3j.command "$WORK/w3j-hook.sh"
gate_check "$WT_J"
git -C "$REPO" config --remove-section hook.w3j
! ran w3j-hook && [ "$GATE_RC" = "1" ] && grep -q "refusing" <<<"$GATE_ERR" && grep -q "hook.w3j.command" <<<"$GATE_ERR" \
  && ok "W3j hook.<name>.command in the shared config: refused naming the key, never ran" \
  || bad "W3j config-defined hook: rc=$GATE_RC ran=$(ran w3j-hook && echo yes || echo no) err=$GATE_ERR"

# ── W3k: include.path is not refused as such (the scan reads the config git will use, includes expanded): a harmless include
#        passes; an included file that sets a clean filter is refused as that filter. ──
printf '[user]\n\tname = included\n' > "$WORK/w3k-benign.cfg"
mk_marker_script "$WORK/w3k-clean.sh" w3k-clean
printf '[filter "x"]\n\tclean = %s\n' "$WORK/w3k-clean.sh" > "$WORK/w3k-filter.cfg"
WT_K="$WORK/wt-w3k-include"
mk_wt_repo "$WT_K"
git -C "$WT_K" checkout -q -b worktree-agent-w3k
git -C "$REPO" config include.path "$WORK/w3k-benign.cfg"
gate_check "$WT_K"
K_BENIGN_RC="$GATE_RC"; K_BENIGN_ERR="$GATE_ERR"
git -C "$REPO" config --unset-all include.path
git -C "$REPO" config include.path "$WORK/w3k-filter.cfg"
gate_check "$WT_K"
git -C "$REPO" config --unset-all include.path
[ "$K_BENIGN_RC" = "0" ] \
  && ok "W3k include.path to a harmless file: not refused" \
  || bad "W3k a harmless include.path refused the worktree: rc=$K_BENIGN_RC err=$K_BENIGN_ERR"
! ran w3k-clean && [ "$GATE_RC" = "1" ] && grep -q "refusing" <<<"$GATE_ERR" && grep -q "filter.x.clean" <<<"$GATE_ERR" \
  && ok "W3k include.path to a file that sets a clean filter: refused as filter.x.clean, never ran" \
  || bad "W3k an included clean filter was not refused as such: rc=$GATE_RC ran=$(ran w3k-clean && echo yes || echo no) err=$GATE_ERR"

# ── W3l: gc.recentObjectsHook and core.alternateRefsCommand name a command, so they are refused like a clean filter. The gc
#        that `git commit`'s auto maintenance starts runs the first when it prunes (measured, git 2.53: a commit with gc.auto=1
#        and an unreachable object ran the script); no vetted command was seen to run the second (it is read where git lists an
#        alternate's refs: a fetch, a push), and nothing legitimate sets either in a checkout's own config. ──
WT_L="$WORK/wt-w3l-command-keys"
mk_wt_repo "$WT_L"
git -C "$WT_L" checkout -q -b worktree-agent-w3l
for exec_key in "gc.recentObjectsHook" "core.alternateRefsCommand"; do
  tag="w3l-${exec_key//./-}"
  mk_marker_script "$WORK/$tag.sh" "$tag"
  git -C "$REPO" config "$exec_key" "$WORK/$tag.sh"
  gate_check "$WT_L"
  git -C "$REPO" config --unset-all "$exec_key"
  ! ran "$tag" && [ "$GATE_RC" = "1" ] && grep -q "refusing" <<<"$GATE_ERR" && grep -qi "$exec_key" <<<"$GATE_ERR" \
    && ok "W3l $exec_key in the shared config: refused naming the key, never ran" \
    || bad "W3l $exec_key: rc=$GATE_RC ran=$(ran "$tag" && echo yes || echo no) err=$GATE_ERR"
done

# ── W3m: a remote url naming a transport helper (`<helper>::<address>`) is refused, promisor remote or not. git runs
#        git-remote-<helper> for it and, for ext::, takes the address as a command line; only a fetch reaches one (a lazy fetch
#        in a partial clone), and no agent worktree needs one, so it fails closed. url.<base>.insteadOf rewrites an ordinary url
#        into <base>, so a helper-form <base> is the same thing. Ordinary urls are not touched. ──
WT_M="$WORK/wt-w3m-helper-url"
mk_wt_repo "$WT_M"
git -C "$WT_M" checkout -q -b worktree-agent-w3m
mk_marker_script "$WORK/w3m-ext.sh" w3m-ext
for pair in \
  "remote.origin.url|ext::$WORK/w3m-ext.sh" \
  "remote.origin.url|EXT::sh -c touch% $MARK/w3m-ext" \
  "remote.origin.url|fd::3" \
  "remote.origin.url|hg::https://example.invalid/repo" \
  "remote.origin.pushurl|ext::$WORK/w3m-ext.sh" \
  "url.ext::$WORK/w3m-ext.sh.insteadOf|https://example.invalid/" \
  "url.fd::3.pushInsteadOf|https://example.invalid/"; do
  key="${pair%%|*}"; val="${pair#*|}"
  git -C "$REPO" config "$key" "$val"
  gate_check "$WT_M"
  git -C "$REPO" config --unset-all "$key"
  ! ran w3m-ext && [ "$GATE_RC" = "1" ] && grep -q "refusing" <<<"$GATE_ERR" && grep -q "transport helper" <<<"$GATE_ERR" \
    && ok "W3m $key = ${val%%::*}::...: refused as a transport helper url, never ran" \
    || bad "W3m $key = $val: rc=$GATE_RC ran=$(ran w3m-ext && echo yes || echo no) err=$GATE_ERR"
done
w3m_bad=""
for pair in \
  "remote.origin.url|https://example.invalid/org/repo.git" \
  "remote.origin.url|git@example.invalid:org/repo.git" \
  "remote.origin.url|ssh://git@example.invalid/org/repo.git" \
  "remote.origin.url|file:///srv/repo.git" \
  "remote.origin.url|/srv/mirrors/a:b" \
  "remote.origin.pushurl|../sibling" \
  "url.git@example.invalid:.insteadOf|https://example.invalid/"; do
  key="${pair%%|*}"; val="${pair#*|}"
  git -C "$REPO" config "$key" "$val"
  gate_check "$WT_M"
  git -C "$REPO" config --unset-all "$key"
  [ "$GATE_RC" = "0" ] || w3m_bad="$w3m_bad [$key=$val rc=$GATE_RC: $GATE_ERR]"
done
[ -z "$w3m_bad" ] \
  && ok "W3m ordinary urls (https, scp-like, ssh://, file://, a path holding a colon, a relative path, an scp-like insteadOf): not refused" \
  || bad "W3m an ordinary url was refused:$w3m_bad"

# ── W3n: no vetted git starts a gc or a maintenance run. `git commit` ends with auto maintenance, whose gc runs
#        gc.recentObjectsHook (W3l), so GIT_NO_EXEC (bin/lib/hmd_worktree_trust.py, run through safe_git: bin/heimdall-agy-hook)
#        and hmd_worktree_trust_git (bin/lib/hmd_worktree_trust.sh: the watchdog and agent-resume) both carry
#        -c maintenance.auto=false -c gc.auto=0. The effective value is read back through each twin, and a real commit proves
#        the effect: a repo with two packs and gc.auto=1 / gc.autoPackLimit=1 consolidates them on a plain commit (measured), and
#        must not here. Each flag alone also stops it on a modern git, hence the read-back. ──
twin_sh() { # <worktree> <git args...> — hmd_worktree_trust_git, as bin/heimdall-agent-watchdog calls it
  local wt="$1"; shift
  bash -c '. "$1/bin/lib/hmd_worktree_trust.sh"; shift; hmd_worktree_trust_git "$@"' _ "$ROOT" -C "$wt" "$@"
}
twin_py() { # <worktree> <git args...> — hmd_worktree_trust.safe_git, as bin/heimdall-agy-hook calls it
  python3 - "$ROOT/bin/lib/hmd_worktree_trust.py" "$@" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("hmd_worktree_trust", sys.argv[1])
trust = importlib.util.module_from_spec(spec)
spec.loader.exec_module(trust)
done = trust.safe_git(sys.argv[2], "w3n", sys.argv[3:], capture_output=True, text=True)
if done is None:
    sys.exit(97)
sys.stdout.write(done.stdout)
sys.stderr.write(done.stderr)
sys.exit(done.returncode)
PY
}
w3n_packs() { find "$REPO/.git/objects/pack" -name '*.pack' | wc -l | tr -d ' '; }
w3n_arm() { # <worktree> — the shared repo gets two packs and an auto gc that the next commit would start
  git -C "$REPO" repack -q -d
  printf 'second pack %s\n' "$RANDOM$RANDOM" > "$1/w3n-filler.txt"
  git -C "$1" add w3n-filler.txt
  git -C "$1" commit -q -m "w3n pack filler"
  git -C "$REPO" repack -q -d
  git -C "$REPO" config gc.auto 1
  git -C "$REPO" config gc.autoPackLimit 1
  git -C "$REPO" config gc.autoDetach false
  git -C "$REPO" config maintenance.auto true
}
w3n_disarm() { local k; for k in gc.auto gc.autoPackLimit gc.autoDetach maintenance.auto; do git -C "$REPO" config --unset-all "$k"; done; }
for twin in twin_sh twin_py; do
  WT_Q="$WORK/wt-w3n-$twin"
  mk_wt_repo "$WT_Q"
  git -C "$WT_Q" checkout -q -b "worktree-agent-w3n-$twin"
  w3n_arm "$WT_Q"
  gc_auto="$($twin "$WT_Q" config --get gc.auto 2>/dev/null)"
  maint_auto="$($twin "$WT_Q" config --get maintenance.auto 2>/dev/null)"
  [ "$gc_auto" = "0" ] && [ "$maint_auto" = "false" ] \
    && ok "W3n $twin: git runs with gc.auto=0 and maintenance.auto=false whatever the shared config says" \
    || bad "W3n $twin: gc.auto='$gc_auto' maintenance.auto='$maint_auto' (want 0 and false)"
  packs_before="$(w3n_packs)"
  printf 'unsaved work\n' > "$WT_Q/w3n-dirty.txt"
  head_before="$(obs -C "$WT_Q" rev-parse HEAD)"
  $twin "$WT_Q" add -A -- . >/dev/null 2>&1
  $twin "$WT_Q" commit -q --no-verify -m "w3n preserve" >/dev/null 2>&1
  packs_after="$(w3n_packs)"
  w3n_disarm
  [ "$packs_before" -ge 2 ] && [ "$(obs -C "$WT_Q" rev-parse HEAD)" != "$head_before" ] && [ "$packs_after" = "$packs_before" ] \
    && ok "W3n $twin: a commit with an auto gc due started none (packs $packs_before -> $packs_after, HEAD moved)" \
    || bad "W3n $twin: packs $packs_before -> $packs_after (an auto gc ran or the trap was not armed), HEAD moved=$([ "$(obs -C "$WT_Q" rev-parse HEAD)" != "$head_before" ] && echo yes || echo no)"
done

# ── W3o: a promisor remote or extensions.partialClone is refused when the git in use ignores GIT_NO_LAZY_FETCH (older than
#        2.44; every git hmd runs in a vetted path sets it: GIT_NO_EXEC, hmd_worktree_trust_git and heimdall-resume-brief). An
#        older git lazy-fetches anyway, and a lazy fetch runs whatever the checkout's own config names to reach the remote. The
#        gate reads the version from `git --version`; a stand-in git reports it (mk_git_shim), and nothing is refused for lack
#        of a promisor remote, however old the git is. The unreadable version fails closed. ──
WT_O="$WORK/wt-w3o-lazy-fetch"
mk_wt_repo "$WT_O"
git -C "$WT_O" checkout -q -b worktree-agent-w3o
GIT_V239="$WORK/git-v2.39"; mk_git_shim "$GIT_V239" "2.39.5 (Apple Git-154)"
GIT_V29="$WORK/git-v2.9";   mk_git_shim "$GIT_V29" "2.9.5"
GIT_V2100="$WORK/git-v2.100"; mk_git_shim "$GIT_V2100" "2.100.0"
GIT_VNONE="$WORK/git-vnone"; mk_git_shim "$GIT_VNONE" "unreadable"
for row in \
  "$GIT_V239|remote.origin.promisor|true|refused" \
  "$GIT_V239|extensions.partialClone|origin|refused" \
  "$GIT_V29|remote.origin.promisor|true|refused" \
  "$GIT_VNONE|remote.origin.promisor|true|refused" \
  "$GIT_V244|remote.origin.promisor|true|allowed" \
  "$GIT_V244|extensions.partialClone|origin|allowed" \
  "$GIT_V2100|remote.origin.promisor|true|allowed" \
  "$GIT_V239|w3o.unrelated|yes|allowed"; do
  IFS='|' read -r shim key val want <<<"$row"
  git -C "$REPO" config "$key" "$val"
  PATH="$shim:$PATH" gate_check "$WT_O"
  git -C "$REPO" config --unset-all "$key"
  if [ "$want" = "refused" ]; then
    [ "$GATE_RC" = "1" ] && grep -q "refusing" <<<"$GATE_ERR" && grep -q "GIT_NO_LAZY_FETCH" <<<"$GATE_ERR" \
      && ok "W3o $(basename "$shim") with $key=$val: refused, says GIT_NO_LAZY_FETCH cannot be relied on" \
      || bad "W3o $(basename "$shim") with $key=$val should be refused: rc=$GATE_RC err=$GATE_ERR"
  else
    [ "$GATE_RC" = "0" ] \
      && ok "W3o $(basename "$shim") with $key=$val: not refused" \
      || bad "W3o $(basename "$shim") with $key=$val should not be refused: rc=$GATE_RC err=$GATE_ERR"
  fi
done
git -C "$REPO" config --remove-section remote.origin 2>/dev/null

# ── W3p: hmd commits nothing by itself in a repository the person has not trusted (`hmd trust`): the work stays in its worktree ──
WT_P="$WORK/wt-w3p-not-trusted"
mk_wt_repo "$WT_P"
printf 'unsaved work\n' > "$WT_P/unsaved.txt"
R_P="arwatchdognottrust01"
mk_agent_wt "$R_P" 10 end "$WT_P" "n/a" "Interrupted in a repository without a yes"
mk_notif2 "$R_P" failed "TypeError: unexpected token"
P_HEAD="$(obs -C "$WT_P" rev-parse HEAD)"
rm -rf "$HOME/.heimdall/repo-trust"
P_PRES="$("$WD" run --json --repo "$REPO" --id "$R_P" 2>/dev/null | jq -c '.[0].preserve')"
[ "$(printf '%s' "$P_PRES" | jq -r '[.reason, .attempted, .committed] | join(" ")')" = "repo_not_trusted false false" ] \
  && [ "$(obs -C "$WT_P" rev-parse HEAD)" = "$P_HEAD" ] && [ "$(obs -C "$WT_P" status --porcelain)" = "?? unsaved.txt" ] \
  && ok "W3p not trusted: nothing is committed, the work stays as it is, and the reason is named" \
  || bad "W3p not trusted: preserve=$P_PRES HEAD $P_HEAD -> $(obs -C "$WT_P" rev-parse HEAD) status=$(obs -C "$WT_P" status --porcelain)"
trust_repo "$REPO"
P_PRES="$("$WD" run --json --repo "$REPO" --id "$R_P" 2>/dev/null | jq -c '.[0].preserve')"
[ "$(printf '%s' "$P_PRES" | jq -r '.committed')" = "true" ] && [ -z "$(obs -C "$WT_P" status --porcelain)" ] \
  && ok "W3p after the person's yes the same work is committed" \
  || bad "W3p after the yes: preserve=$P_PRES"

# ── W4: stop-hook — the transcript's cwd names an unrelated repo, or a subdirectory of the main checkout ──
forged_stop_hook() {
  # forged_stop_hook <cwd> <stderr-file> — SubagentStop payload whose transcript names <cwd>; echoes the exit code
  local cwd="$1" err="$2" tp
  tp="$WORK/forged-transcript-$(basename "$cwd").jsonl"
  jq -nc --arg wt "$cwd" '{type:"user", cwd:$wt, message:{role:"user", content:[{type:"text", text:"go"}]}}' > "$tp"
  jq -n --arg tp "$tp" '{agent_type:"hmd:coder", agent_transcript_path:$tp}' | "$WD" stop-hook --repo "$REPO" >/dev/null 2>"$err"
  echo $?
}
VICTIM4="$WORK/victim-stophook"
mk_victim "$VICTIM4" v4
V4_HEAD="$(obs -C "$VICTIM4" rev-parse HEAD)"
W4_RC="$(forged_stop_hook "$VICTIM4" "$WORK/w4.err")"
[ "$W4_RC" = "0" ] && [ "$(obs -C "$VICTIM4" rev-parse HEAD)" = "$V4_HEAD" ] \
  && ok "W4 stop-hook: a transcript cwd naming an unrelated repo is refused (exit 0, HEAD unchanged)" \
  || bad "W4 stop-hook: a forged transcript cwd was acted on — rc=$W4_RC HEAD $V4_HEAD -> $(obs -C "$VICTIM4" rev-parse HEAD)"
grep -q "refusing" "$WORK/w4.err" \
  && ok "W4 stop-hook: the refusal is logged on stderr" \
  || bad "W4 stop-hook: no refusal on stderr: $(cat "$WORK/w4.err")"
! ran v4-fsmonitor && ! ran v4-post-commit \
  && ok "W4 stop-hook: the unrelated repo's core.fsmonitor and post-commit hook never ran" \
  || bad "W4 stop-hook: code from the unrelated repo's own config ran"

mkdir -p "$REPO/pkg"
printf 'unsaved work in a subdirectory of the main checkout\n' > "$REPO/pkg/in-main.txt"
REPO_HEAD="$(obs -C "$REPO" rev-parse HEAD)"
W4B_RC="$(forged_stop_hook "$REPO/pkg" "$WORK/w4b.err")"
[ "$W4B_RC" = "0" ] && [ "$(obs -C "$REPO" rev-parse HEAD)" = "$REPO_HEAD" ] \
  && ok "W4 stop-hook: a transcript cwd inside the MAIN checkout is refused — nothing is committed into it" \
  || bad "W4 stop-hook: a subdirectory of the main checkout was committed into — rc=$W4B_RC HEAD $REPO_HEAD -> $(obs -C "$REPO" rev-parse HEAD)"

# ── W5: sweep — a .claude/worktrees/agent-* directory is swept only when git lists it ──
mkdir -p "$REPO/.claude/worktrees"
VICTIM5="$REPO/.claude/worktrees/agent-forgedsweep5"
mk_victim "$VICTIM5" v5
REAL5="$REPO/.claude/worktrees/agent-realsweep5"
mk_wt_repo "$REAL5"
printf 'unsaved real work\n' > "$REAL5/real.txt"
# nothing in either directory was modified inside the staleness window, so only the trust gate decides
find "$VICTIM5" "$REAL5" -type f -not -path '*/.git/*' | while IFS= read -r f; do set_mtime "$f" 1000000000; done
V5_HEAD="$(obs -C "$VICTIM5" rev-parse HEAD)"
REAL5_HEAD="$(obs -C "$REAL5" rev-parse HEAD)"
W5_OUT="$("$WD" sweep --json --repo "$REPO" 2>"$WORK/w5.err")"

[ "$(printf '%s' "$W5_OUT" | jq -r '[.[] | select(.id == "realsweep5")][0].swept')" = "true" ] \
  && [ "$(obs -C "$REAL5" rev-parse HEAD)" != "$REAL5_HEAD" ] \
  && ok "W5 sweep: a registered, stale worktree holding unsaved work is still preserved (swept=true, HEAD moved)" \
  || bad "W5 sweep: the registered worktree was not preserved: $W5_OUT"
[ "$(obs -C "$VICTIM5" rev-parse HEAD)" = "$V5_HEAD" ] \
  && [ "$(printf '%s' "$W5_OUT" | jq -r '[.[] | select(.id == "forgedsweep5")] | length')" = "0" ] \
  && ok "W5 sweep: an unrelated repo parked under .claude/worktrees/agent-* is refused, not swept (HEAD unchanged)" \
  || bad "W5 sweep: an unrelated repo was swept — HEAD $V5_HEAD -> $(obs -C "$VICTIM5" rev-parse HEAD)"
grep -q "refusing" "$WORK/w5.err" \
  && ok "W5 sweep: the refusal is logged on stderr" \
  || bad "W5 sweep: no refusal on stderr: $(cat "$WORK/w5.err")"
! ran v5-fsmonitor && ! ran v5-post-commit \
  && ok "W5 sweep: the unrelated repo's core.fsmonitor and post-commit hook never ran" \
  || bad "W5 sweep: code from the unrelated repo's own config ran"

# ── regression: heimdall-agent-resume's own suite must still pass ────────
# THIS NESTED CALL IS A WHOLE SIBLING SUITE, run bare/unmodified with no
# distinguishing fixture or flag: bash "$ROOT/test/heimdall-agent-resume.test.sh"
# is the exact same file test/run-all.sh's own glob discovery already runs on
# the board, with its own verdict. That is PURE DUPLICATION, in the identical
# shape already fixed for heimdall-maintain-loop.test.sh in
# test/heimdall-context-capsule.test.sh case 9, and for install-stranger.test.sh
# in test/issue-loop-integration.test.sh and test/telemetry-install.test.sh:327.
# The coupling is not hypothetical: in one sweep both this file AND
# test/heimdall-agent-resume.test.sh independently hit TIMEOUT at 182s —
# plausibly one root cause counted twice because of exactly this nesting.
#
# Gating loses NO interaction coverage. The actual watchdog<->resume
# interaction — that heimdall-agent-watchdog correctly drives
# heimdall-agent-resume's own quota/resumable/undetermined classification into
# its own .recommendation — is already asserted above by fixtures A, C and D of
# THIS suite, independent of this nested call. This block only re-runs
# resume's OWN suite wholesale; nothing about the interaction changes if it is
# skipped.
#
# Gated behind HEIMDALL_TEST_SLOW=1 — the same gate the precedents above use.
# Skipping is LOUD (never silent), and names where the coverage actually lives:
# nothing is lost by skipping, because test/heimdall-agent-resume.test.sh runs
# on the board in its own right, with its own verdict, in every
# test/run-all.sh sweep already.
echo
echo "── regression: bash test/heimdall-agent-resume.test.sh ──"
if [ "${HEIMDALL_TEST_SLOW:-0}" != "1" ]; then
  echo "  [SKIP] HEIMDALL_TEST_SLOW not set — nested agent-resume suite omitted"
  echo "         coverage is NOT lost: test/heimdall-agent-resume.test.sh runs on the"
  echo "         board in its own right, with its own verdict"
  echo "         Run with HEIMDALL_TEST_SLOW=1 to also nest it here"
else
  if bash "$ROOT/test/heimdall-agent-resume.test.sh" >"$WORK/ar-regression.out" 2>&1; then
    ok "bash test/heimdall-agent-resume.test.sh still green after this change"
  else
    bad "REGRESSION: test/heimdall-agent-resume.test.sh now fails — see tail below"
    tail -40 "$WORK/ar-regression.out" >&2
  fi
fi

echo
echo "  ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ] || exit 1
