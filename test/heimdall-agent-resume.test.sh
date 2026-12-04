#!/usr/bin/env bash
# test/heimdall-agent-resume.test.sh — hermetic acceptance for
# bin/heimdall-agent-resume: turns "N subagents were interrupted by a quota
# kill" into a durable, SendMessage-ready resume payload without redoing any
# already-committed work.
#
# WHAT MUST HOLD, in order of how badly getting it wrong hurts:
#   1. THE INTERRUPTED SET IS EXACT. list/report must include every failed,
#      killed, orphaned or hung agent and EXCLUDE every live, working, done,
#      mailbox or stale one. Getting this wrong either hides a real
#      interruption (silent work loss) or nags about agents that are fine.
#   2. COMMITTED WORK IS NEVER MISTAKEN FOR LOST WORK. An agent whose worktree
#      already has commits ahead of base must have those NAMED as
#      already-done ("DO NOT REDO"), and only its actually-dirty files
#      flagged as at risk. This is the entire point of the tool: a resumed
#      agent must not redo work it already finished.
#   3. QUOTA CLASSIFICATION IS HONEST, NOT GUESSED. `quota.suspected` is
#      true/false only where a real notification summary was classified;
#      null ("unknown") for orphaned/hung, which never got a notification at
#      all. Never inferred from state alone.
#   4. resume-hint STAYS SILENT WHEN THERE IS NOTHING TO DO, and speaks up
#      the moment there is — this is the SessionStart hot path, wired via
#      bin/heimdall-quota-resume's own resume-hint (see its cmd_resume_hint).
#   5. THE HUNG LABEL COUNTS FROM THE LAST TOOL CALL. An agent awaiting a tool
#      result is `hung` only when the transcript's mtime AND the stamp on its last
#      record (its last tool call) are both older than HMD_AGENT_HUNG_SECS.
#      SessionStart once printed "[hung]" for an agent that was making tool calls
#      (docs/analysis/2026-11-20-finished-agents-still-listed.md, item 6).
#   6. A WORKTREE PATH FROM A RECORD IS UNTRUSTED. Git state is read from, and
#      retry bookkeeping written into, only a worktree git itself lists for the
#      repo. A forged agent record or agy record naming an unrelated repo is
#      refused and logged on stderr, and git runs with core.fsmonitor and
#      core.hooksPath neutralised even in a registered worktree.
#
# Hermetic: mirrors test/heimdall-agents.test.sh's fixture shapes exactly
# (this tool shells out to bin/heimdall-agents and must see the real thing),
# and test/quota-resume.test.sh's real-git-repo pattern for the
# committed-vs-dirty checks. No network. HOME never touched — every path
# lives under a mktemp -d workdir.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
AR="$ROOT/bin/heimdall-agent-resume"
AGENTS="$ROOT/bin/heimdall-agents"

[ -x "$AR" ] || { echo "FATAL: $AR not executable" >&2; exit 2; }
[ -x "$AGENTS" ] || { echo "FATAL: $AGENTS not executable" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "FATAL: jq not found" >&2; exit 2; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf "  \033[32mPASS\033[0m %s\n" "$1"; }
bad() { FAIL=$((FAIL+1)); printf "  \033[31mFAIL\033[0m %s\n" "$1"; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hmd-agent-resume-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# --repo must be a REAL, cd-able directory: cmd_report resolves it via
# `cd "$repo" && pwd`, then slugifies THAT resolved (symlink-followed) path
# the identical way bin/heimdall-agents' _slug_for_cwd does
# ("${x//[^A-Za-z0-9]/-}"), to find this repo's own parent-session
# transcripts under <projects>/<slug>/*.jsonl. SLUG must be computed from the
# SAME resolved form, or a macOS /tmp -> /private/tmp symlink hop silently
# breaks the notification lookup.
REPO="$WORK/testproj"
mkdir -p "$REPO"
REPO="$(cd "$REPO" && pwd)"
SLUG="${REPO//[^A-Za-z0-9]/-}"
# REPO is a real git repo: bin/heimdall-agent-resume reads git state only from a worktree git itself lists for it, so the
# fixture worktrees below are registered linked worktrees. .planning/* is ignored so retry bookkeeping never counts as dirty.
git -C "$REPO" init -q -b main >/dev/null 2>&1
git -C "$REPO" config user.email "t@t.example"
git -C "$REPO" config user.name "t"
printf '.planning/*\n' > "$REPO/.gitignore"
git -C "$REPO" add .gitignore
git -C "$REPO" commit -q -m init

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
export HEIMDALL_HOME="$WORK/hmdhome"
mkdir -p "$HEIMDALL_HOME"
# Session alive by default (matches production's common case): only an
# explicit per-call override flips this for the orphaned-agent assertions.
export HMD_AGENT_LIVE_SLUGS="$SLUG"
# R_OVL below deliberately manufactures an `overloaded` cause classification
# (to test the bounded-retry mechanism), which now ALSO fires exactly one
# real outbound call: `heimdall-pressure record` (see "OVERLOAD -> PRESSURE"
# in bin/heimdall-agent-resume's own header). That call writes to
# $HOME/.heimdall/pressure-state.json — pointing the override at a path that
# is never created keeps `[ -x "$PRESSURE_BIN" ]` false, so the call is a
# guaranteed no-op here and this file's own "HOME never touched" contract
# (see header) stays true. The actual pressure-integration behavior is
# covered separately, hermetically, in
# test/heimdall-agent-resume-pressure.test.sh.
export HMD_AGENT_RESUME_PRESSURE_BIN="$WORK/no-heimdall-pressure-here"

set_mtime() {
  local f="$1" e="$2" ts
  touch -d "@$e" "$f" 2>/dev/null && return 0
  ts="$(date -r "$e" +%Y%m%d%H%M.%S 2>/dev/null)" || return 1
  touch -t "$ts" "$f"
}

TOOL_USE_EV='{"type":"assistant","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash","id":"tu_1"}]}}'
END_TURN_EV='{"type":"assistant","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"Report complete."}]}}'

# mk_agent <id> <age_secs> <last:tool|end> [taskKind] [name] — same fixture
# shapes as test/heimdall-agents.test.sh (regular sidecar has NO taskKind
# key; teammate sidecar has NO worktreePath/worktreeBranch keys at all —
# both measured harness shapes, see that file's header).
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
        worktreePath:("/Users/rj/Downloads/heimdall/.claude/worktrees/agent-"+$i),
        worktreeBranch:("worktree-agent-"+$i),
        description:"fixture", toolUseId:"toolu_01FixtureToolUseId00",
        spawnDepth:1, model:"opus"}' > "$m"
  fi
  ln -sf "$j" "$TASKDIR/$id.output"
  set_mtime "$j" $(( NOW - age ))
}

# mk_agent_wt <id> <age> <last> <worktree_path> <worktree_branch> <description>
# — a regular (non-teammate) fixture with a CALLER-CHOSEN worktreePath, so
# the committed-vs-dirty git-plumbing composition can be tested against a
# REAL repo instead of the fixed fake path plain mk_agent() always writes.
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

# mk_notif2 <id> <status> <summary> — same queue-operation shape as
# test/heimdall-agents.test.sh's mk_notif(), with a caller-chosen summary so
# the quota classifier has real, distinct text to work on per fixture.
mk_notif2() {
  local id="$1" status="$2" summary="$3" body
  body="$(printf '<task-notification>\n<task-id>%s</task-id>\n<tool-use-id>toolu_01FixtureToolUseId00</tool-use-id>\n<output-file>%s/%s.output</output-file>\n<status>%s</status>\n<summary>%s</summary>\n<note>A task-notification fires each time this agent stops.</note>' \
    "$id" "$TASKDIR" "$id" "$status" "$summary")"
  jq -nc --arg c "$body" --arg s "$ASESS" \
    '{type:"queue-operation", operation:"enqueue",
      timestamp:"2026-08-20T16:00:00.000Z", sessionId:$s, content:$c}' >> "$PARENT"
}

report_field() { # <repo> <id> <jq-filter-on-one-object, e.g. .quota.suspected>
  "$AR" report --json --repo "$1" --id "$2" 2>/dev/null | jq -r ".[0]$3"
}

QUOTA_TEXT="Agent terminated early due to an API error: You've hit your usage limit · resets 5:40pm (Asia/Calcutta)"

# ── control fixtures: must NEVER be reported as interrupted ─────────────────
R_LIVE="arlive00000000000001"
mk_agent "$R_LIVE" 10 end

R_DONE="ardone00000000000002"
mk_agent "$R_DONE" 4000 end
mk_notif2 "$R_DONE" completed "Agent \"fixture\" finished cleanly"

R_MBOX="armbox-0000000000003"
mk_agent "$R_MBOX" 5000 end in_process_teammate mboxfixture

# ═════════════════════════════════════════════════════════════════════════════
# (0) THE HUNG LABEL COUNTS FROM THE LAST TOOL CALL — the SessionStart false flag.
# A world of its own (task dir, projects dir and registry) so the exact counts below stay exact. Every agent here is awaiting a tool result and its transcript's mtime is
# 99999 s old unless said otherwise (the one clock HMD_AGENT_HUNG_SECS=3600 used to be read from); what differs is the stamp on its last record, which is its last tool call.
# ═════════════════════════════════════════════════════════════════════════════
iso_of() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u -r "$1" +%Y-%m-%dT%H:%M:%S.000Z; }

# mk_agent_stamped <id> <mtime_age_secs> <stamp: seconds before NOW (negative = the future) or "bad" = not a date> — mk_agent's awaiting-a-tool-result fixture whose
# last record (the tool_use) carries a timestamp, as every record of a real transcript does.
mk_agent_stamped() {
  local id="$1" mage="$2" stamp="$3" j="$SUBDIR/agent-$1.jsonl" ts
  mk_agent "$id" "$mage" tool
  if [ "$stamp" = bad ]; then ts="not-a-date"; else ts="$(iso_of $(( NOW - stamp )))"; fi
  {
    printf '%s\n' '{"type":"user","message":{"role":"user","content":[{"type":"text","text":"go"}]}}'
    jq -nc --arg t "$ts" '{type:"assistant", timestamp:$t, message:{role:"assistant", stop_reason:"tool_use", content:[{type:"tool_use", name:"Bash", id:"tu_1"}]}}'
  } > "$j"
  set_mtime "$j" $(( NOW - mage ))
}

CLK="$WORK/clock"
CLK_TASKDIR="$CLK/claude-501/$SLUG/$TSESS/tasks"
mkdir -p "$CLK_TASKDIR" "$CLK/projects/$SLUG/$ASESS/subagents"
: > "$CLK/projects/$SLUG/$ASESS.jsonl"
C_FRESH="aclkfresh0000000010"; C_OLD="aclkold000000000011"; C_FUTURE="aclkfuture00000000012"; C_BAD="aclkbad000000000013"; C_TOUCHED="aclktouched00000000014"
(
  SUBDIR="$CLK/projects/$SLUG/$ASESS/subagents"; TASKDIR="$CLK_TASKDIR"
  mk_agent_stamped "$C_FRESH" 99999 30        # last tool call 30 s ago, transcript mtime stale: the false flag
  mk_agent_stamped "$C_OLD" 99999 99999       # both clocks old: a real wedge
  mk_agent_stamped "$C_FUTURE" 99999 -100000  # a stamp from the future proves nothing: the mtime's verdict stands
  mk_agent_stamped "$C_BAD" 99999 bad         # an unreadable stamp proves nothing either
  mk_agent_stamped "$C_TOUCHED" 10 99999      # old stamp, transcript written to 10 s ago: not hung (the mtime still counts)
)
clk_env() { env HMD_AGENT_TASKDIR="$CLK_TASKDIR" HMD_AGENT_PROJECTS_DIR="$CLK/projects" HMD_AGENT_REAPED_FILE="$CLK/reaped.json" "$@"; }
CLK_LIST="$(clk_env "$AGENTS" list --json)"
clk_state() { printf '%s' "$CLK_LIST" | jq -r --arg i "$1" '.[]|select(.id==$i)|.state'; }
[ "$(clk_state "$C_FRESH")" = "working" ] \
  && ok "last tool call 30 s ago on a 99999 s old transcript -> working, not hung" \
  || bad "FALSE FLAG: a last tool call 30 s ago got '$(clk_state "$C_FRESH")', want working"
[ "$(clk_state "$C_OLD")" = "hung" ] \
  && ok "last tool call and transcript both 99999 s old -> hung" \
  || bad "a real wedge got '$(clk_state "$C_OLD")', want hung"
[ "$(clk_state "$C_FUTURE")" = "hung" ] \
  && ok "a last-record stamp from the future does not keep an old agent alive -> hung" \
  || bad "a future stamp got '$(clk_state "$C_FUTURE")', want hung"
[ "$(clk_state "$C_BAD")" = "hung" ] \
  && ok "an unreadable last-record stamp falls back to the mtime -> hung" \
  || bad "an unreadable stamp got '$(clk_state "$C_BAD")', want hung"
[ "$(clk_state "$C_TOUCHED")" = "working" ] \
  && ok "a transcript written to 10 s ago is not hung even with an old stamp (the mtime still counts)" \
  || bad "a fresh mtime got '$(clk_state "$C_TOUCHED")', want working"
CLK_HINT="$(clk_env "$AR" resume-hint --repo "$REPO" 2>/dev/null)"
case "$CLK_HINT" in
  *"$C_OLD  [hung]"*) ok "SessionStart resume-hint still names the real wedge as [hung]" ;;
  *) bad "resume-hint lost the real wedge: $CLK_HINT" ;;
esac
case "$CLK_HINT" in
  *"$C_FRESH"*|*"$C_TOUCHED"*) bad "resume-hint printed an agent that made a tool call seconds ago: $CLK_HINT" ;;
  *) ok "SessionStart resume-hint does not call an agent with a recent tool call hung" ;;
esac

# ═════════════════════════════════════════════════════════════════════════════
# (1) BEFORE any interrupted agent exists: list/report empty, resume-hint SILENT
# ═════════════════════════════════════════════════════════════════════════════
PRE_LIST="$("$AR" list --json --repo "$REPO" 2>/dev/null)"
[ "$(printf '%s' "$PRE_LIST" | jq 'length')" = "0" ] \
  && ok "no interrupted agents yet -> list --json is an empty array" \
  || bad "expected empty list before any interruption, got: $PRE_LIST"

PRE_HINT="$("$AR" resume-hint --repo "$REPO" 2>/dev/null)"
[ -z "$PRE_HINT" ] \
  && ok "resume-hint: silent when nothing is interrupted (live/done/mailbox only)" \
  || bad "resume-hint should be silent — got: $PRE_HINT"

# ── the interrupted fixtures ──────────────────────────────────────────────────
R_KQ="arkilledquota0000004"
mk_agent "$R_KQ" 10 end
mk_notif2 "$R_KQ" killed "$QUOTA_TEXT"

R_FG="arfailedgeneric00005"
mk_agent "$R_FG" 10 end
mk_notif2 "$R_FG" failed "TypeError: cannot read properties of undefined (reading 'foo') at handler.js:42:10"

R_HUNG="arhungwedged0000006"
mk_agent "$R_HUNG" 99999 tool   # awaiting one tool result, way past HUNG_SECS, NO notif at all

R_ORPH="arorphanedstale0007"
mk_agent "$R_ORPH" 5000 end     # old + no notif: 'stale' while alive, 'orphaned' once session is dead

WT="$WORK/agent-worktree"
git -C "$REPO" worktree add -q -b worktree-agent-rwt "$WT" >/dev/null 2>&1
printf 'feature code\n' > "$WT/feature.txt"
git -C "$WT" add feature.txt
git -C "$WT" commit -q -m "implement feature X"
printf 'work in progress\n' > "$WT/wip.txt"   # left uncommitted, AT RISK
R_WT="arworktreecommits008"
mk_agent_wt "$R_WT" 10 end "$WT" "worktree-agent-rwt" "Implement feature X"
mk_notif2 "$R_WT" killed "$QUOTA_TEXT"

R_NOWT="arnowt-000000000009"
mk_agent "$R_NOWT" 10 end in_process_teammate nowtfixture
mk_notif2 "$R_NOWT" failed "connection refused to internal service"

# ═════════════════════════════════════════════════════════════════════════════
# (2) THE INTERRUPTED SET IS EXACT — default states, alive session.
# ═════════════════════════════════════════════════════════════════════════════
LJ="$("$AR" list --json --repo "$REPO" 2>/dev/null)"
ids_in() { printf '%s' "$1" | jq -r --arg i "$2" '[.[]|select(.id==$i)]|length'; }

[ "$(ids_in "$LJ" "$R_KQ")"   = "1" ] && ok "killed agent present in default interrupted list"    || bad "killed agent missing from list"
[ "$(ids_in "$LJ" "$R_FG")"   = "1" ] && ok "failed agent present in default interrupted list"    || bad "failed agent missing from list"
[ "$(ids_in "$LJ" "$R_HUNG")" = "1" ] && ok "hung agent present in default interrupted list"      || bad "hung agent missing from list"
[ "$(ids_in "$LJ" "$R_WT")"   = "1" ] && ok "killed worktree agent present in default list"       || bad "worktree agent missing from list"
[ "$(ids_in "$LJ" "$R_NOWT")" = "1" ] && ok "failed no-worktree teammate present in default list"  || bad "no-worktree teammate missing from list"

[ "$(ids_in "$LJ" "$R_LIVE")" = "0" ] && ok "EXCLUDE: live agent absent from interrupted list"    || bad "GUARD BROKEN: live agent wrongly listed as interrupted"
[ "$(ids_in "$LJ" "$R_DONE")" = "0" ] && ok "EXCLUDE: done agent absent from interrupted list"    || bad "GUARD BROKEN: done agent wrongly listed as interrupted"
[ "$(ids_in "$LJ" "$R_MBOX")" = "0" ] && ok "EXCLUDE: parked mailbox absent from interrupted list" || bad "GUARD BROKEN: mailbox wrongly listed as interrupted"
[ "$(ids_in "$LJ" "$R_ORPH")" = "0" ] && ok "EXCLUDE: un-notified agent in an ALIVE session is 'stale', not listed" || bad "GUARD BROKEN: stale agent (alive session) wrongly listed as interrupted"

[ "$(printf '%s' "$LJ" | jq 'length')" = "5" ] \
  && ok "exactly 5 interrupted agents counted, no more, no less" \
  || bad "expected exactly 5 interrupted agents, got $(printf '%s' "$LJ" | jq 'length')"

# plain-text list: shows id + description, never crashes
LTXT="$("$AR" list --repo "$REPO" 2>&1)"
printf '%s' "$LTXT" | grep -q "$R_KQ" && printf '%s' "$LTXT" | grep -q "fixture" \
  && ok "plain-text list shows the killed agent id and its description" \
  || bad "plain-text list missing id/description for killed agent"

# ═════════════════════════════════════════════════════════════════════════════
# (3) THE ORPHANED CASE — only surfaces once the owning session is provably dead
# ═════════════════════════════════════════════════════════════════════════════
# shellcheck disable=SC2034  # exercised for exit status only
ORPH_ALONE="$(HMD_AGENT_LIVE_SLUGS="" "$AR" list --json --repo "$REPO" --id-unused 2>/dev/null || true)"
ORPH_REPORT="$(HMD_AGENT_LIVE_SLUGS="" "$AR" report --json --repo "$REPO" --id "$R_ORPH" 2>/dev/null)"
[ "$(printf '%s' "$ORPH_REPORT" | jq -r '.[0].state')" = "orphaned" ] \
  && ok "dead session -> un-notified stale agent reclassifies to orphaned" \
  || bad "expected orphaned in a dead session, got '$(printf '%s' "$ORPH_REPORT" | jq -r '.[0].state')'"
[ "$(printf '%s' "$ORPH_REPORT" | jq -r '.[0].quota.suspected')" = "null" ] \
  && ok "orphaned agent: quota.suspected is null (no notification ever existed to classify)" \
  || bad "orphaned agent quota.suspected should be null, got '$(printf '%s' "$ORPH_REPORT" | jq -r '.[0].quota.suspected')'"

# ═════════════════════════════════════════════════════════════════════════════
# (4) QUOTA CLASSIFICATION HONESTY — true/false/null, never guessed from state
# ═════════════════════════════════════════════════════════════════════════════
[ "$(report_field "$REPO" "$R_KQ" .quota.suspected)" = "true" ] \
  && ok "killed + real quota-phrase summary -> quota.suspected = true" \
  || bad "expected quota.suspected=true for killed quota agent, got '$(report_field "$REPO" "$R_KQ" .quota.suspected)'"
[ "$(report_field "$REPO" "$R_KQ" .quota.reset_local)" = "5:40pm" ] \
  && ok "quota classification carries the real reset_local (5:40pm)" \
  || bad "reset_local wrong, got '$(report_field "$REPO" "$R_KQ" .quota.reset_local)'"
[ "$(report_field "$REPO" "$R_KQ" .quota.reset_tz)" = "Asia/Calcutta" ] \
  && ok "quota classification carries the real reset_tz (Asia/Calcutta)" \
  || bad "reset_tz wrong, got '$(report_field "$REPO" "$R_KQ" .quota.reset_tz)'"

[ "$(report_field "$REPO" "$R_FG" .quota.suspected)" = "false" ] \
  && ok "failed + generic stack-trace summary -> quota.suspected = false (a real failure, not a quota window)" \
  || bad "expected quota.suspected=false for generic failure, got '$(report_field "$REPO" "$R_FG" .quota.suspected)'"

[ "$(report_field "$REPO" "$R_HUNG" .quota.suspected)" = "null" ] \
  && ok "hung agent: quota.suspected is null (never notified, no signal to classify)" \
  || bad "hung agent quota.suspected should be null, got '$(report_field "$REPO" "$R_HUNG" .quota.suspected)'"

# FALSIFIER: two different agents' quota classification differ (proves the
# classifier reads each agent's OWN notification text, not a hardcoded value).
[ "$(report_field "$REPO" "$R_KQ" .quota.suspected)" != "$(report_field "$REPO" "$R_FG" .quota.suspected)" ] \
  && ok "FALSIFIER: quota classification differs per-agent (true vs false) — not hardcoded" \
  || bad "FALSIFIER FAILED: quota classification looks constant across different agents"

# ═════════════════════════════════════════════════════════════════════════════
# (5) COMMITTED WORK IS NEVER MISTAKEN FOR LOST WORK — real git-repo composition
# ═════════════════════════════════════════════════════════════════════════════
[ "$(report_field "$REPO" "$R_WT" .resume_brief.available)" = "true" ] \
  && ok "worktree agent: resume-brief composition available" \
  || bad "expected resume_brief.available=true, got '$(report_field "$REPO" "$R_WT" .resume_brief.available)'"
[ "$(report_field "$REPO" "$R_WT" .resume_brief.ahead_of_base)" = "1" ] \
  && ok "resume-brief: exactly 1 commit already landed ahead of base (must not be redone)" \
  || bad "ahead_of_base wrong, got '$(report_field "$REPO" "$R_WT" .resume_brief.ahead_of_base)'"
[ "$(report_field "$REPO" "$R_WT" .resume_brief.dirty)" = "1" ] \
  && ok "resume-brief: exactly 1 uncommitted file (the actually-at-risk one)" \
  || bad "dirty count wrong, got '$(report_field "$REPO" "$R_WT" .resume_brief.dirty)'"
[ "$(report_field "$REPO" "$R_WT" '.resume_brief.dirty_files[0]')" = "wip.txt" ] \
  && ok "resume-brief: names the actual dirty file (wip.txt)" \
  || bad "dirty_files wrong, got '$(report_field "$REPO" "$R_WT" '.resume_brief.dirty_files')'"

PAYLOAD_WT="$(report_field "$REPO" "$R_WT" .payload)"
printf '%s' "$PAYLOAD_WT" | grep -q "DO NOT REDO" \
  && ok "payload explicitly warns not to redo the already-committed commit" \
  || bad "payload missing the DO NOT REDO warning"
printf '%s' "$PAYLOAD_WT" | grep -q "wip.txt" \
  && ok "payload names the at-risk dirty file" \
  || bad "payload missing the dirty filename"
printf '%s' "$PAYLOAD_WT" | grep -q "Implement feature X" \
  && ok "payload carries the agent's own task description" \
  || bad "payload missing task description"
printf '%s' "$PAYLOAD_WT" | grep -q "Resume from this state" \
  && ok "payload ends with the resume-not-restart instruction" \
  || bad "payload missing the resume-not-restart closing line"

# ── worktree recorded but the agent has none / it no longer exists on disk ──
[ "$(report_field "$REPO" "$R_NOWT" .worktree_path)" = "null" ] \
  && ok "teammate shape: worktree_path is JSON null (no worktree keys recorded at all)" \
  || bad "expected null worktree_path for teammate, got '$(report_field "$REPO" "$R_NOWT" .worktree_path)'"
[ "$(report_field "$REPO" "$R_NOWT" .resume_brief)" = "null" ] \
  && ok "no worktree recorded -> resume_brief is JSON null (never a fabricated brief)" \
  || bad "expected null resume_brief for no-worktree agent"
printf '%s' "$(report_field "$REPO" "$R_NOWT" .payload)" | grep -q "No isolated worktree recorded" \
  && ok "payload for a no-worktree agent says so plainly" \
  || bad "payload for no-worktree agent missing the plain-language explanation"

# R_KQ's meta.json (plain mk_agent) always records a worktreePath that was
# never actually created on disk — the "recorded but gone/never materialized"
# case, mechanically identical to a worktree that WAS reaped after spawn.
[ "$(report_field "$REPO" "$R_KQ" .resume_brief.available)" = "false" ] \
  && ok "recorded-but-nonexistent worktree -> resume_brief.available = false" \
  || bad "expected resume_brief.available=false for a nonexistent worktree path"
printf '%s' "$(report_field "$REPO" "$R_KQ" .resume_brief.reason)" | grep -qi "no longer exists" \
  && ok "reason names the worktree as gone, never silently fabricates git facts" \
  || bad "resume_brief.reason did not explain the missing worktree"

# ═════════════════════════════════════════════════════════════════════════════
# (6) --id NEVER BYPASSES THE STATES GATE
# ═════════════════════════════════════════════════════════════════════════════
IDBYPASS="$("$AR" report --json --repo "$REPO" --id "$R_MBOX" 2>/dev/null)"
[ "$(printf '%s' "$IDBYPASS" | jq 'length')" = "0" ] \
  && ok "--id on a non-interrupted agent (mailbox) still returns empty — states gate is not bypassed" \
  || bad "GUARD BROKEN: --id bypassed the states filter for a mailbox agent"

# ═════════════════════════════════════════════════════════════════════════════
# (7) FALSIFIER — --states is load-bearing, not decorative.
# ═════════════════════════════════════════════════════════════════════════════
DEFAULT_HAS_DONE="$(ids_in "$LJ" "$R_DONE")"
OVERRIDE_LIST="$("$AR" list --json --repo "$REPO" --states "done" 2>/dev/null)"
OVERRIDE_HAS_DONE="$(ids_in "$OVERRIDE_LIST" "$R_DONE")"
[ "$DEFAULT_HAS_DONE" = "0" ] && [ "$OVERRIDE_HAS_DONE" = "1" ] \
  && ok "FALSIFIER: --states done excludes-by-default then includes-on-override — the filter is real" \
  || bad "FALSIFIER FAILED: --states override had no effect (default=$DEFAULT_HAS_DONE override=$OVERRIDE_HAS_DONE)"

# ═════════════════════════════════════════════════════════════════════════════
# (8) resume-hint SPEAKS UP once real interruptions exist
# ═════════════════════════════════════════════════════════════════════════════
POST_HINT="$("$AR" resume-hint --repo "$REPO" 2>/dev/null)"
[ -n "$POST_HINT" ] \
  && ok "resume-hint: speaks up once interrupted agents exist" \
  || bad "resume-hint should be non-empty now"
printf '%s' "$POST_HINT" | grep -q "INTERRUPTED SUBAGENT" \
  && ok "resume-hint names the situation explicitly" \
  || bad "resume-hint missing the INTERRUPTED SUBAGENT header"
printf '%s' "$POST_HINT" | grep -q "$R_KQ" \
  && ok "resume-hint names the specific interrupted agent id" \
  || bad "resume-hint did not name $R_KQ"
printf '%s' "$POST_HINT" | grep -q "heimdall-agent-resume report" \
  && ok "resume-hint points at the full report command" \
  || bad "resume-hint missing the pointer to the full report"

# ═════════════════════════════════════════════════════════════════════════════
# (9) DEGRADED HONESTY / USAGE CONTRACT — never crash, exit codes as documented
# ═════════════════════════════════════════════════════════════════════════════
BOGUS="$("$AR" list --json --repo "/no/such/path/xyz-does-not-exist" 2>/dev/null)"; BRC=$?
[ "$BRC" = "0" ] && [ "$(printf '%s' "$BOGUS" | jq -r 'type' 2>/dev/null)" = "array" ] \
  && ok "unreachable --repo path degrades to a valid (likely empty) JSON array, never crashes" \
  || bad "unreachable --repo broke list --json (rc=$BRC out=$BOGUS)"

"$AR" bogus-subcommand >/dev/null 2>"$WORK/ar_err.$$"; UNK_RC=$?
UNK_ERR="$(cat "$WORK/ar_err.$$" 2>/dev/null)"; rm -f "$WORK/ar_err.$$"
[ "$UNK_RC" = "2" ] && printf '%s' "$UNK_ERR" | grep -qi "unknown subcommand" \
  && ok "unknown subcommand exits 2 with a named error on stderr" \
  || bad "unknown subcommand contract broken (rc=$UNK_RC err=$UNK_ERR)"

HELP_OUT="$("$AR" help 2>&1)"; HELP_RC=$?
[ "$HELP_RC" = "0" ] && printf '%s' "$HELP_OUT" | grep -qi "heimdall-agent-resume" \
  && ok "help exits 0 and identifies itself" \
  || bad "help contract broken (rc=$HELP_RC)"

# ═════════════════════════════════════════════════════════════════════════════
# (10) CAUSE CLASSIFICATION — overloaded / quota / network / context-overflow /
#      unknown, each fixtured with real notification text, proving the
#      classifier routes each to the correct retry_now verdict. The single
#      most load-bearing property: a genuine failure (unknown) must NEVER be
#      marked retry_now=true — see the FALSIFIER below.
# ═════════════════════════════════════════════════════════════════════════════

# -- quota: cause.class mirrors quota.suspected exactly, no second detector --
[ "$(report_field "$REPO" "$R_KQ" .cause.class)" = "quota" ] \
  && ok "killed + quota-phrase summary -> cause.class = quota (mirrors quota.suspected)" \
  || bad "expected cause.class=quota for R_KQ, got '$(report_field "$REPO" "$R_KQ" .cause.class)'"
[ "$(report_field "$REPO" "$R_KQ" .cause.retry_now)" = "false" ] \
  && ok "quota cause -> retry_now=false (retry is useless until the reset time)" \
  || bad "expected cause.retry_now=false for quota, got '$(report_field "$REPO" "$R_KQ" .cause.retry_now)'"

# -- unknown/genuine failure: the generic stack-trace summary, no transient signal --
[ "$(report_field "$REPO" "$R_FG" .cause.class)" = "unknown" ] \
  && ok "generic stack-trace summary -> cause.class = unknown (no transient signal)" \
  || bad "expected cause.class=unknown for R_FG, got '$(report_field "$REPO" "$R_FG" .cause.class)'"
[ "$(report_field "$REPO" "$R_FG" .cause.retry_now)" = "false" ] \
  && ok "FALSIFIER: a genuine/unknown failure is NEVER marked retry_now=true" \
  || bad "FALSIFIER FAILED: unknown-cause agent was marked retry_now=true — would auto-retry a real bug"

# -- no signal at all (orphaned/hung): cause.class is JSON null, never a guess --
[ "$(report_field "$REPO" "$R_HUNG" .cause.class)" = "null" ] \
  && ok "hung agent (no notification ever fired): cause.class is null, not a guessed value" \
  || bad "expected cause.class=null for hung agent, got '$(report_field "$REPO" "$R_HUNG" .cause.class)'"
[ "$(report_field "$REPO" "$R_HUNG" .cause.retry_now)" = "false" ] \
  && ok "no-signal cause -> retry_now=false (fail open: never recommend a retry with no evidence)" \
  || bad "expected cause.retry_now=false with no signal, got '$(report_field "$REPO" "$R_HUNG" .cause.retry_now)'"

# -- network: reuses R_NOWT's existing "connection refused" text, no worktree --
[ "$(report_field "$REPO" "$R_NOWT" .cause.class)" = "network" ] \
  && ok "'connection refused to internal service' -> cause.class = network" \
  || bad "expected cause.class=network for R_NOWT, got '$(report_field "$REPO" "$R_NOWT" .cause.class)'"
[ "$(report_field "$REPO" "$R_NOWT" .cause.retry_now)" = "true" ] \
  && ok "network cause -> retry_now=true (transient, safe to retry)" \
  || bad "expected cause.retry_now=true for network, got '$(report_field "$REPO" "$R_NOWT" .cause.retry_now)'"
[ "$(report_field "$REPO" "$R_NOWT" .cause.attempts)" = "null" ] \
  && ok "network cause with no worktree recorded -> attempts is null (nothing to bound against)" \
  || bad "expected cause.attempts=null for a no-worktree network agent, got '$(report_field "$REPO" "$R_NOWT" .cause.attempts)'"

# -- context overflow: the task's own quoted real-world example --
R_CTX="arctxoverflow0000011"
mk_agent "$R_CTX" 10 end
mk_notif2 "$R_CTX" failed "Prompt is too long · automatic compaction failed"
[ "$(report_field "$REPO" "$R_CTX" .cause.class)" = "context_overflow" ] \
  && ok "'Prompt is too long · automatic compaction failed' -> cause.class = context_overflow" \
  || bad "expected cause.class=context_overflow for R_CTX, got '$(report_field "$REPO" "$R_CTX" .cause.class)'"
[ "$(report_field "$REPO" "$R_CTX" .cause.retry_now)" = "false" ] \
  && ok "context_overflow -> retry_now=false (identical prompt would overflow again — needs narrower scope, not a retry)" \
  || bad "expected cause.retry_now=false for context_overflow, got '$(report_field "$REPO" "$R_CTX" .cause.retry_now)'"

# -- overloaded, and the bounded-retry-with-backoff mechanism (needs a real worktree) --
WT2="$WORK/agent-worktree-overload"
git -C "$REPO" worktree add -q -b worktree-agent-rovl "$WT2" >/dev/null 2>&1
R_OVL="arboverloaded00000010"
mk_agent_wt "$R_OVL" 10 end "$WT2" "worktree-agent-rovl" "Retry-bounding fixture"
OVERLOAD_TEXT='Agent terminated early due to an API error: 529 {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}'
mk_notif2 "$R_OVL" killed "$OVERLOAD_TEXT"

OVL_A1="$(HMD_AGENT_RESUME_MAX_ATTEMPTS=2 "$AR" report --json --repo "$REPO" --id "$R_OVL" 2>/dev/null)"
[ "$(printf '%s' "$OVL_A1" | jq -r '.[0].cause.class')" = "overloaded" ] \
  && ok "529/overloaded_error summary -> cause.class = overloaded" \
  || bad "expected cause.class=overloaded for R_OVL, got: $(printf '%s' "$OVL_A1" | jq -c '.[0].cause')"
[ "$(printf '%s' "$OVL_A1" | jq -r '.[0].cause.retry_now')" = "true" ] && [ "$(printf '%s' "$OVL_A1" | jq -r '.[0].cause.attempts')" = "1" ] \
  && ok "overloaded, attempt 1/2: retry_now=true, attempts=1" \
  || bad "attempt 1 wrong: $(printf '%s' "$OVL_A1" | jq -c '.[0].cause')"

OVL_A2="$(HMD_AGENT_RESUME_MAX_ATTEMPTS=2 "$AR" report --json --repo "$REPO" --id "$R_OVL" 2>/dev/null)"
[ "$(printf '%s' "$OVL_A2" | jq -r '.[0].cause.retry_now')" = "true" ] && [ "$(printf '%s' "$OVL_A2" | jq -r '.[0].cause.attempts')" = "2" ] \
  && ok "overloaded, attempt 2/2: still retry_now=true (cap not exceeded yet)" \
  || bad "attempt 2 wrong: $(printf '%s' "$OVL_A2" | jq -c '.[0].cause')"

OVL_A3="$(HMD_AGENT_RESUME_MAX_ATTEMPTS=2 "$AR" report --json --repo "$REPO" --id "$R_OVL" 2>/dev/null)"
[ "$(printf '%s' "$OVL_A3" | jq -r '.[0].cause.retry_now')" = "false" ] && [ "$(printf '%s' "$OVL_A3" | jq -r '.[0].cause.attempts_exhausted')" = "true" ] \
  && ok "FALSIFIER: 3rd attempt against a cap of 2 flips to retry_now=false, attempts_exhausted=true — retries are bounded, not infinite" \
  || bad "FALSIFIER FAILED: retry cap did not stop a 3rd attempt: $(printf '%s' "$OVL_A3" | jq -c '.[0].cause')"

git -C "$WT2" commit -q --allow-empty -m "progress landed"
OVL_A4="$(HMD_AGENT_RESUME_MAX_ATTEMPTS=2 "$AR" report --json --repo "$REPO" --id "$R_OVL" 2>/dev/null)"
[ "$(printf '%s' "$OVL_A4" | jq -r '.[0].cause.retry_now')" = "true" ] && [ "$(printf '%s' "$OVL_A4" | jq -r '.[0].cause.attempts')" = "1" ] \
  && ok "a real commit landing on the worktree resets the attempt counter to 1 (forward progress, not a stuck loop)" \
  || bad "expected attempts to reset after a new commit, got: $(printf '%s' "$OVL_A4" | jq -c '.[0].cause')"

[ "$(report_field "$REPO" "$R_OVL" .resume_brief.dirty)" = "0" ] \
  && ok "retry-bookkeeping file (.planning/RESUME-ATTEMPTS.json) is gitignored — never inflates this worktree's own dirty count" \
  || bad "bookkeeping file leaked into dirty count: $(report_field "$REPO" "$R_OVL" .resume_brief.dirty)"

# -- a bare 429/rate-limit death classifies overloaded too, with IDENTICAL
#    retry semantics to a genuine 529/overloaded_error death (falsifier (c):
#    proving 429 was NOT silently made non-retryable when the pressure-
#    forward gate was narrowed to genuine-overload text only — see
#    test/heimdall-agent-resume-pressure.test.sh for the pressure-side proof
#    that this SAME text correctly records no pressure event) --
R_RL="arratelimit0000012"
mk_agent "$R_RL" 10 end in_process_teammate ratelimitfixture
mk_notif2 "$R_RL" failed "Agent terminated early due to an API error: 429 Too Many Requests · rate limit exceeded, retry after 20s"
[ "$(report_field "$REPO" "$R_RL" .cause.class)" = "overloaded" ] \
  && ok "bare 429/rate-limit summary -> cause.class = overloaded (same bucket as 529, on purpose)" \
  || bad "expected cause.class=overloaded for R_RL, got '$(report_field "$REPO" "$R_RL" .cause.class)'"
[ "$(report_field "$REPO" "$R_RL" .cause.retry_now)" = "true" ] \
  && ok "FALSIFIER (c): 429 cause -> retry_now=true, unchanged (not silently made non-retryable)" \
  || bad "FALSIFIER FAILED: 429 cause retry_now should be true, got '$(report_field "$REPO" "$R_RL" .cause.retry_now)'"

# -- the payload text itself carries the cause + action, human-readable --
PAYLOAD_OVL="$(report_field "$REPO" "$R_OVL" .payload)"
printf '%s' "$PAYLOAD_OVL" | grep -q "^Cause: overloaded" \
  && ok "payload names the cause explicitly (overloaded)" \
  || bad "payload missing the Cause: line for overloaded"

PAYLOAD_FG="$(report_field "$REPO" "$R_FG" .payload)"
printf '%s' "$PAYLOAD_FG" | grep -qi "do not auto-retry" \
  && ok "payload for an unknown/genuine failure explicitly says not to auto-retry" \
  || bad "payload for a genuine failure missing the do-not-auto-retry instruction"

# ═════════════════════════════════════════════════════════════════════════════
# (11) reinitiate-plan — unified Claude + Agy continuation plan + resume-hint
# ═════════════════════════════════════════════════════════════════════════════
AGY_DIR="$HEIMDALL_HOME/agy-subagents"
mkdir -p "$AGY_DIR" "$REPO/.planning"

AGY_WT="$WORK/agy-worktree"
git -C "$REPO" worktree add -q -b agy-feature-branch "$AGY_WT" >/dev/null 2>&1
printf 'agy work\n' > "$AGY_WT/agy.txt"
git -C "$AGY_WT" add agy.txt
git -C "$AGY_WT" commit -q -m "agy landed commit"
printf 'agy dirty\n' > "$AGY_WT/agy-wip.txt"

REPO_REAL="$(cd "$REPO" && pwd -P)"

jq -n --arg repo "$REPO_REAL" --arg wt "$AGY_WT" \
  '{id:"agy-sub-1", subagent_conversation_id:"11111111-2222-3333-4444-555555555555",
    session_id:"agy-sess-A", role:"coder", description:"Implement layer 2",
    prompt:"Build reinitiate-plan", repo:$repo, worktree_path:$wt, worktree_branch:"agy-feature-branch",
    status:"interrupted_quota"}' > "$AGY_DIR/agy-sub-1.json"

jq -n --arg repo "$REPO_REAL" \
  '{id:"agy-sub-2", session_id:"agy-sess-B", role:"verifier",
    description:"Verify layer 2", repo:$repo, status:"interrupted"}' > "$AGY_DIR/agy-sub-2.json"

jq -n --arg repo "$REPO_REAL" \
  '{id:"agy-done-3", session_id:"agy-sess-A", role:"lint",
    description:"Finished lint", repo:$repo, status:"completed"}' > "$AGY_DIR/agy-done-3.json"

jq -n \
  '{id:"agy-other-4", session_id:"agy-sess-A", role:"coder",
    description:"Other repo", repo:"/tmp/some-other-repo-xyz", status:"active"}' > "$AGY_DIR/agy-other-4.json"

jq -n --arg repo "$REPO" --argjson det "$NOW" --argjson rst "$((NOW + 600))" \
  '{schema:"hmd-quota-stop@1", repo:$repo, branch:"main", head_sha:"abc1234",
    detected_epoch:$det, resolved:true, reset_epoch:$rst, status:"waiting"}' \
  > "$REPO/.planning/QUOTA-STOP.json"

PLAN_CLOSED="$("$AR" reinitiate-plan --repo "$REPO" --now "$NOW" --json 2>/dev/null)"; PRC=$?
[ "$PRC" = "0" ] && ok "reinitiate-plan --json exits 0" || bad "reinitiate-plan exited $PRC"

[ "$(printf '%s' "$PLAN_CLOSED" | jq '[.[] | select(.id == "agy-done-3" or .id == "agy-other-4")] | length')" = "0" ] \
  && ok "reinitiate-plan excludes completed and other-repo agy subagents" \
  || bad "reinitiate-plan leaked excluded agy subagents: $PLAN_CLOSED"

[ "$(printf '%s' "$PLAN_CLOSED" | jq -r '.[] | select(.id == "'"$R_WT"'") | .harness')" = "claude" ] \
  && [ "$(printf '%s' "$PLAN_CLOSED" | jq -r '.[] | select(.id == "'"$R_WT"'") | .ahead_of_base')" = "1" ] \
  && [ "$(printf '%s' "$PLAN_CLOSED" | jq -r '.[] | select(.id == "'"$R_WT"'") | .dirty_files[0]')" = "wip.txt" ] \
  && [ "$(printf '%s' "$PLAN_CLOSED" | jq -r '.[] | select(.id == "'"$R_WT"'") | .quota_window_open')" = "false" ] \
  && [ "$(printf '%s' "$PLAN_CLOSED" | jq -r '.[] | select(.id == "'"$R_WT"'") | .reinitiate_method')" = "send_message_or_respawn" ] \
  && ok "reinitiate-plan includes Claude worktree agent with ahead_of_base, dirty_files, quota_window_open=false, send_message_or_respawn" \
  || bad "reinitiate-plan Claude entry wrong: $(printf '%s' "$PLAN_CLOSED" | jq -c '.[] | select(.id == "'"$R_WT"'")')"

[ "$(printf '%s' "$PLAN_CLOSED" | jq -r '.[] | select(.id == "agy-sub-1") | .harness')" = "agy" ] \
  && [ "$(printf '%s' "$PLAN_CLOSED" | jq -r '.[] | select(.id == "agy-sub-1") | .subagent_conversation_id')" = "11111111-2222-3333-4444-555555555555" ] \
  && [ "$(printf '%s' "$PLAN_CLOSED" | jq -r '.[] | select(.id == "agy-sub-1") | .prompt')" = "Build reinitiate-plan" ] \
  && [ "$(printf '%s' "$PLAN_CLOSED" | jq -r '.[] | select(.id == "agy-sub-1") | .ahead_of_base')" = "1" ] \
  && [ "$(printf '%s' "$PLAN_CLOSED" | jq -r '.[] | select(.id == "agy-sub-1") | .dirty_files[0]')" = "agy-wip.txt" ] \
  && [ "$(printf '%s' "$PLAN_CLOSED" | jq -r '.[] | select(.id == "agy-sub-1") | .reinitiate_method')" = "send_message_or_respawn" ] \
  && [ "$(printf '%s' "$PLAN_CLOSED" | jq -r '.[] | select(.id == "agy-sub-2") | .reinitiate_method')" = "respawn" ] \
  && ok "reinitiate-plan includes Agy subagents with conversation_id, prompt, live git brief, and method" \
  || bad "reinitiate-plan Agy entries wrong: $(printf '%s' "$PLAN_CLOSED" | jq -c '[.[] | select(.harness == "agy")]')"

PLAN_OPEN="$("$AR" reinitiate-plan --repo "$REPO" --now "$((NOW + 601))" --json 2>/dev/null)"
[ "$(printf '%s' "$PLAN_OPEN" | jq -r '.[] | select(.id == "agy-sub-1") | .quota_window_open')" = "true" ] \
  && [ "$(printf '%s' "$PLAN_OPEN" | jq -r '.[] | select(.id == "'"$R_WT"'") | .quota_window_open')" = "true" ] \
  && ok "reinitiate-plan flips quota_window_open=true once now >= reset_epoch" \
  || bad "quota_window_open did not flip: $PLAN_OPEN"

PLAN_SESS="$("$AR" reinitiate-plan --repo "$REPO" --session "agy-sess-A" --now "$((NOW + 601))" --json 2>/dev/null)"
[ "$(printf '%s' "$PLAN_SESS" | jq '[.[] | select(.harness == "agy")] | length')" = "1" ] \
  && [ "$(printf '%s' "$PLAN_SESS" | jq -r '[.[] | select(.harness == "agy")][0].id')" = "agy-sub-1" ] \
  && ok "--session filters agy subagents to the requested session" \
  || bad "--session filter wrong: $PLAN_SESS"

PLAN_TXT="$("$AR" reinitiate-plan --repo "$REPO" --now "$((NOW + 601))" 2>/dev/null)"
printf '%s' "$PLAN_TXT" | grep -q "11111111-2222-3333-4444-555555555555" \
  && printf '%s' "$PLAN_TXT" | grep -q "SendMessage" \
  && printf '%s' "$PLAN_TXT" | grep -q "agy-feature-branch" \
  && ok "plain-text reinitiate-plan includes conversation ID, SendMessage/send_message guidance, and preserved branch" \
  || bad "plain-text reinitiate-plan missing expected text: $PLAN_TXT"

EMPTY_REPO="$WORK/empty-repo"
mkdir -p "$EMPTY_REPO" "$WORK/empty-taskdir" "$WORK/empty-projects"
EMPTY_PLAN="$(HMD_AGENT_TASKDIR="$WORK/empty-taskdir" HMD_AGENT_PROJECTS_DIR="$WORK/empty-projects" "$AR" reinitiate-plan --repo "$EMPTY_REPO" 2>/dev/null)"
[ "$EMPTY_PLAN" = "no interrupted agents to re-initiate" ] \
  && ok "empty repo prints 'no interrupted agents to re-initiate'" \
  || bad "empty repo plan output wrong: '$EMPTY_PLAN'"

AGY_ONLY_REPO="$WORK/agy-only-repo"
mkdir -p "$AGY_ONLY_REPO"
AGY_ONLY_REAL="$(cd "$AGY_ONLY_REPO" && pwd -P)"
jq -n --arg repo "$AGY_ONLY_REAL" \
  '{id:"agy-only-1", subagent_conversation_id:"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
    role:"coder", description:"Solo agy interrupted task", repo:$repo, status:"interrupted_quota"}' \
  > "$AGY_DIR/agy-only-1.json"
AGY_HINT="$(HMD_AGENT_TASKDIR="$WORK/empty-taskdir" HMD_AGENT_PROJECTS_DIR="$WORK/empty-projects" "$AR" resume-hint --repo "$AGY_ONLY_REPO" 2>/dev/null)"
printf '%s' "$AGY_HINT" | grep -q "agy-only-1" \
  && printf '%s' "$AGY_HINT" | grep -q "reinitiate-plan" \
  && ok "resume-hint surfaces interrupted agy subagents and points to reinitiate-plan" \
  || bad "resume-hint missed agy subagent: '$AGY_HINT'"

# ═════════════════════════════════════════════════════════════════════════════
# (12) TRUST BOUNDARY — a worktree path read from a record is untrusted text.
# bin/heimdall-agent-resume may read git state from, and write retry bookkeeping
# into, only a worktree git itself lists for the repo it was pointed at, and git
# runs there with core.fsmonitor and core.hooksPath neutralised. A marker file
# proves whether a core.fsmonitor script ran.
# ═════════════════════════════════════════════════════════════════════════════
MARK="$WORK/marks"
mkdir -p "$MARK"
mk_marker_script() {
  # mk_marker_script <path> <marker> — an executable that only records that it ran
  printf '#!/bin/sh\ntouch "%s/%s"\n' "$MARK" "$2" > "$1"
  chmod +x "$1"
}
ran() { [ -e "$MARK/$1" ]; }

VICTIM="$WORK/victim-repo"
mkdir -p "$VICTIM"
git -C "$VICTIM" init -q -b main >/dev/null 2>&1
git -C "$VICTIM" config user.email "v@v.example"
git -C "$VICTIM" config user.name "v"
printf 'tracked\n' > "$VICTIM/tracked.txt"
git -C "$VICTIM" add tracked.txt
git -C "$VICTIM" commit -q -m "victim init"
mk_marker_script "$WORK/victim-fsmonitor.sh" victim-fsmonitor
git -C "$VICTIM" config core.fsmonitor "$WORK/victim-fsmonitor.sh"
printf 'unsaved victim work\n' > "$VICTIM/dirty.txt"

# R1: a forged agent record (meta.json worktreePath) names that unrelated repo. An overload cause is the one that writes
# <worktree>/.planning/RESUME-ATTEMPTS.json, so it also proves nothing is written into it.
R_FORGED="arforgedrecord00013"
mk_agent_wt "$R_FORGED" 10 end "$VICTIM" "worktree-agent-forged" "Forged record naming an unrelated repo"
mk_notif2 "$R_FORGED" killed "$OVERLOAD_TEXT"
FORGED_REP="$("$AR" report --json --repo "$REPO" --id "$R_FORGED" 2>"$WORK/forged.err")"
[ "$(printf '%s' "$FORGED_REP" | jq -r '.[0].resume_brief.available')" = "false" ] \
  && printf '%s' "$FORGED_REP" | jq -r '.[0].resume_brief.reason' | grep -q "registered" \
  && ok "R1 forged record: no git facts are read from a repo git does not list as a worktree (brief unavailable, reason names it)" \
  || bad "R1 forged record: expected an unavailable brief, got: $(printf '%s' "$FORGED_REP" | jq -c '.[0].resume_brief')"
[ ! -e "$VICTIM/.planning" ] && [ "$(printf '%s' "$FORGED_REP" | jq -r '.[0].cause.attempts')" = "null" ] \
  && ok "R1 forged record: no retry bookkeeping is written into it (no .planning/, cause.attempts null)" \
  || bad "R1 forged record: retry bookkeeping reached the unrelated repo: attempts=$(printf '%s' "$FORGED_REP" | jq -r '.[0].cause.attempts') .planning=$([ -e "$VICTIM/.planning" ] && echo present || echo absent)"
! ran victim-fsmonitor \
  && ok "R1 forged record: the unrelated repo's core.fsmonitor never ran" \
  || bad "R1 forged record: the unrelated repo's core.fsmonitor ran"
grep -q "refusing" "$WORK/forged.err" \
  && ok "R1 forged record: the refusal is logged on stderr" \
  || bad "R1 forged record: no refusal on stderr: $(cat "$WORK/forged.err")"

# R2: a forged agy record (agy-subagents/*.json worktree_path) names the same repo. reinitiate-plan takes a live brief of
# every agy worktree, so a recorded path git does not list must yield no commit sha and no dirty files, and run nothing.
rm -f "$MARK/victim-fsmonitor"
jq -n --arg repo "$REPO_REAL" --arg wt "$VICTIM" \
  '{id:"agy-forged-9", session_id:"agy-sess-F", role:"coder", description:"Forged agy record",
    repo:$repo, worktree_path:$wt, worktree_branch:"main", status:"interrupted"}' > "$AGY_DIR/agy-forged-9.json"
FORGED_PLAN="$("$AR" reinitiate-plan --repo "$REPO" --now "$NOW" --json 2>"$WORK/forged-plan.err")"
FP="$(printf '%s' "$FORGED_PLAN" | jq -c '[.[] | select(.id == "agy-forged-9")][0]')"
[ "$(printf '%s' "$FP" | jq -r '.commit_sha')" = "null" ] \
  && [ "$(printf '%s' "$FP" | jq -c '.dirty_files')" = "[]" ] \
  && [ "$(printf '%s' "$FP" | jq -r '.ahead_of_base')" = "0" ] \
  && ok "R2 forged agy record: no live brief is taken from an unrelated repo (commit_sha null, no dirty files, ahead 0)" \
  || bad "R2 forged agy record: a brief was taken from the unrelated repo: $FP"
! ran victim-fsmonitor \
  && ok "R2 forged agy record: the unrelated repo's core.fsmonitor never ran" \
  || bad "R2 forged agy record: the unrelated repo's core.fsmonitor ran"
grep -q "refusing" "$WORK/forged-plan.err" \
  && ok "R2 forged agy record: the refusal is logged on stderr" \
  || bad "R2 forged agy record: no refusal on stderr: $(cat "$WORK/forged-plan.err")"

# R3: a REGISTERED worktree is still read in full, but its own private config (extensions.worktreeConfig) names a
# core.fsmonitor script. git runs with core.fsmonitor and core.hooksPath neutralised, so it never runs.
git -C "$REPO" config extensions.worktreeConfig true
WT_HX="$WORK/agent-worktree-hostile"
git -C "$REPO" worktree add -q -b worktree-agent-rhx "$WT_HX" >/dev/null 2>&1
mk_marker_script "$WORK/hx-fsmonitor.sh" hx-fsmonitor
git -C "$WT_HX" config --worktree core.fsmonitor "$WORK/hx-fsmonitor.sh"
printf 'unsaved work\n' > "$WT_HX/hx.txt"
R_HX="arhostileconfig00014"
mk_agent_wt "$R_HX" 10 end "$WT_HX" "worktree-agent-rhx" "Registered worktree with a hostile private config"
mk_notif2 "$R_HX" killed "$QUOTA_TEXT"
HX_REP="$("$AR" report --json --repo "$REPO" --id "$R_HX" 2>/dev/null)"
[ "$(printf '%s' "$HX_REP" | jq -r '.[0].resume_brief.available')" = "true" ] \
  && [ "$(printf '%s' "$HX_REP" | jq -r '.[0].resume_brief.dirty')" = "1" ] \
  && ok "R3 hostile config: a registered worktree is still read in full (brief available, 1 dirty file)" \
  || bad "R3 hostile config: a registered worktree must still be read, got: $(printf '%s' "$HX_REP" | jq -c '.[0].resume_brief')"
! ran hx-fsmonitor \
  && ok "R3 hostile config: the worktree's own core.fsmonitor never ran" \
  || bad "R3 hostile config: the worktree's own core.fsmonitor ran"

echo
echo "  ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ] || exit 1
