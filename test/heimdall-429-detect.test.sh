#!/usr/bin/env bash
# test/heimdall-429-detect.test.sh -- hermetic tests for
# hooks/heimdall-429-detect.sh, the mechanical SubagentStop/Stop 429 detector
# that closes task brief brief-1788288873-84149's gap: an in-process
# Agent-tool spawn's 429 reaches the ORCHESTRATOR only as a task-notification,
# never a hook, so nothing ever called bin/heimdall-429-mark's reactive
# marker for that path (see docs/analysis/2026-08-29-fallback-did-not-fire-
# rootcause.md, .planning/skills/subagent-stop-delivery-scope.md). Every fix
# upstream of this (PHASE 1-4 in bin/heimdall-session-usage,
# bin/heimdall-fallback's PHASE-4 read) already existed and already worked;
# this hook is the missing WRITE side.
#
# THE SIGNAL UNDER TEST: Claude Code writes a structural, closed-enum record
# into a transcript JSONL on any failed model call --
#   {"isApiErrorMessage":true,"error":"rate_limit","apiErrorStatus":429,...}
# -- reached via agent_transcript_path (SubagentStop) or transcript_path
# (Stop). SubagentStop/Stop's own TOP-LEVEL payload fields carry no
# stop-reason/error-type of any kind (confirmed against the official hooks
# reference and this repo's 2026-08-25 hook-delivery spike) -- only the
# transcript proves it.
#
# FALSIFIABLE CLAIMS TESTED (never a heuristic -- structural match only):
#  1. hooks.json is valid JSON; SubagentStop and Stop each carry exactly one
#     entry invoking heimdall-429-detect.sh (found by BEHAVIOUR, never index)
#     -- and their PRE-EXISTING owners (heimdall-metric-hook,
#     heimdall-metric-reminder.sh, heimdall-claim-check) are still present:
#     this hook must ADD, never replace.
#  2. hooks/heimdall-429-detect.sh is executable and parses (bash -n).
#  3. real 429 via agent_transcript_path -> marker written, reason exactly
#     reflects hook_event_name=SubagentStop.
#  4. real 429 via transcript_path fallback (Stop shape, no
#     agent_transcript_path key) -> marker written, reason exactly reflects
#     hook_event_name=Stop.
#  5. clean/normal completion (no isApiErrorMessage records at all) -> no
#     marker.
#  6. non-429 API error (server_error/529) -> no marker (never a heuristic
#     that "any API error" means rate-limited).
#  7. non-429 API error (oauth_org_not_allowed/403) -> no marker.
#  8. STALE 429 record (older than the recency window) -> no marker.
#  9. malformed/garbage stdin -> exit 0, no marker, no crash.
# 10. missing/nonexistent transcript path -> exit 0, no marker.
# 11. both transcript-path fields absent -> exit 0, no marker.
# 12. transcript path is a directory, not a file -> exit 0, no marker.
# 13. unreadable transcript file (chmod 000) -> exit 0, no marker.
# 14. jq unavailable on PATH -> exit 0, no marker (fails open).
# 15. multiple records (stale 429 + fresh 529 + ordinary tool error + fresh
#     429, in that order) -> still correctly marks on the one genuine fresh
#     429, undistracted by noise.
# 16. HMD_429_MARK_BIN override is honored -- proves the hook NEVER
#     reimplements the marker itself, it only ever shells out to
#     bin/heimdall-429-mark's own `mark --reason <slug>` contract.
# 17. HMD_429_DETECT_WINDOW_SECS override is honored (widens the window
#     enough to mark on an otherwise-stale record).
# 18. HMD_429_DETECT_TRANSCRIPT_TAIL_BYTES override is honored (shrinking it
#     enough to miss a record the default tail size would have found, with a
#     same-fixture default-settings baseline proving it isn't just broken).
#
# TIER 3 (2026-09-06): parent-transcript PROSE scan, the one exception to
# "structural only" -- classified via the real bin/lib/quota_stop.py
# classifier, never a bash/jq substring match. Closes the gap where seven
# real subagent-death 429s left NO structural record anywhere and the only
# trace was PROSE in the orchestrator's own Stop-triggered transcript (180
# accumulated occurrences measured via a direct grep against a real session
# jsonl).
# 19. FRESH prose-only 429 -- the REAL verbatim hour-only string ("resets
#     2pm", no minutes), zero structural record anywhere -- writes a marker
#     via the Stop path, reason carries the -prose suffix.
# 20. FRESH prose-only 429 with a minutes-present reset clause also writes a
#     marker (no regression against the hour-only fix).
# 21. STALE prose-only 429 (older than the recency window) -> no marker --
#     the single most important case given 180 already-accumulated
#     historical occurrences: recency is enforced per CANDIDATE LINE, not
#     just once per hook invocation.
# 22. Prose anchor present, reset clause absent -> no marker (the
#     classifier's reset-clause requirement holds all the way through the
#     hook, not just at the classify() level).
# 23. 529/overload prose (no quota anchor at all) -> no marker.
# 24. SubagentStop path (agent_transcript_path present) never runs the Tier
#     3 prose scan, even given byte-identical fresh prose content -- a dying
#     subagent's own transcript cannot structurally contain a
#     task-notification about itself, so this stays Stop-only.
# 25. HMD_QUOTA_STOP_PY override is honored -- a fake classifier is actually
#     invoked (proven by a sentinel file), and the hook honors its "unknown"
#     verdict rather than silently falling back to the real classifier.
# 26. Tier 3 is strictly last-resort: a fresh STRUCTURAL 429 alongside an
#     unrelated fresh PROSE 429 in the same transcript marks via Tier 1
#     (reason has no -prose suffix) -- tier order is real, not incidental.
#
# PROVENANCE (2026-12-04): WHERE a limit message sits decides whether it is a
# limit. INCIDENT 2026-12-03: .planning/QUOTA-STOP.json (reset_tz
# "Not/ARealZone") was written from a `"type":"user"` transcript line -- a Bash
# tool_result ("LINT-OK") whose toolUseResult.bashEditDiff carried the fixture
# text test/quota-resume.test.sh and test/heimdall-quota-advisor.test.sh both
# hold. The session had only cat/grep/diffed those files; Tier 3 classified
# every raw transcript line containing the phrase, so READING a file was
# indistinguishable from HITTING the limit and the auto-continue machinery
# fired. Real transcripts (measured 2026-12-04 over ~1,900 phrase-bearing
# records) carry the phrase in user tool_results, toolUseResults, user turns,
# the model's own prose and tool inputs, attachments and hook output -- and
# only in two shapes that are a genuine stop: an assistant record Claude Code
# itself flags `isApiErrorMessage:true`, and a `status=failed`
# task-notification whose <summary> carries it.
# 34-44. each NON-genuine record shape bearing a fresh, well-formed limit
#     message writes NO marker and NO QUOTA-STOP.json: the incident's own
#     user/tool_result replay (34), a cat'd file (35), a Read result (36), a
#     typed user turn (37), assistant prose quoting it (38), a Write tool_use
#     input (39), a hook-output attachment (40), a user message queued
#     mid-turn (41), a COMPLETED task-notification quoting it (42), a FAILED
#     one quoting it outside <summary> (43), and the bare agy-shaped assistant
#     record case 31 used to treat as a stop (44).
# 45. a GENUINE API-error record in its REAL shape (message is an object whose
#     content[] holds the text) marks AND records QUOTA-STOP.json with the
#     reset parsed -- Tier 1 used to reduce such a record to the bare word
#     "rate_limit", so the stop never carried its reset time.
# 46. a GENUINE failed task-notification still marks (Tier 3) and records the
#     <summary> text, not the raw JSONL line.
# 47. spurious lines after the genuine notification cannot crowd it out of
#     Tier 3's bounded candidate window.
# 48-51. bin/lib/quota_stop.py `transcript-record` (the shared matcher's
#     record-provenance contract): genuine API-error and failed notification
#     -> exit 0 with the extracted text; a user tool_result and non-JSON
#     input -> exit 1, genuine=false.
#
# 52-58. Tier 1 reads RECORDS, not text (2026-12-05): it asks bin/lib/quota_stop.py `transcript-stop` -- the Tier 3 allowlist
#     plus a recency rule. 52: a 429 that a later real assistant turn of the SAME thread followed was recovered from (no
#     marker, no QUOTA-STOP.json); falsifiers -- the later turn is another thread's, <synthetic>, or has no model -- leave
#     it a stop. 53: agy [ERROR_MESSAGE, PLANNER_RESPONSE] is recovered, [PLANNER_RESPONSE, ERROR_MESSAGE] is a stop.
#     54: a tool step's own string error, a statusCode 429 or an error OBJECT is no stop. 55-58: rate-limits.json only
#     ENRICHES a genuine stop of its own backend (agy needs its own stamp, Claude's snapshot may be unstamped) and an
#     exhausted file alone never creates a stop.
#
# Usage: bash test/heimdall-429-detect.test.sh   (exit 0 = all guarantees hold)
set -uo pipefail

# Diagnostic tracing (added alongside the hook's trace_emit) now defaults ON
# and writes to ${HEIMDALL_HOME:-$HOME/.heimdall} -- but every run_hook-style
# subshell below does `unset HEIMDALL_HOME` for its OWN hermeticity (never
# touch the real marker file), which would otherwise leave tracing pointed
# straight at the real $HOME/.heimdall. This suite tests marking behaviour,
# never tracing behaviour (that lives in
# test/heimdall-429-detect-trace.test.sh, which DOES sandbox HEIMDALL_HOME
# for every trace assertion) -- so tracing is simply turned off here, in one
# place, rather than threading a sandboxed HEIMDALL_HOME through six subshells
# that have no other reason to need one.
export HMD_429_DETECT_TRACE=0

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
HOOKS="$REPO/hooks/hooks.json"
HOOK_SRC="$REPO/hooks/heimdall-429-detect.sh"
MARK_SRC="$REPO/bin/heimdall-429-mark"
QUOTA_STOP_SRC="$REPO/bin/lib/quota_stop.py"

PASS=0; FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL+1)); }

echo "heimdall-429-detect harness  repo=$REPO"
echo "--------------------------------------------------------------------"

if ! command -v jq >/dev/null 2>&1; then
  echo "  jq is required for this test" >&2
  exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo "  python3 is required for this test" >&2
  exit 1
fi
if [ ! -f "$HOOKS" ]; then
  echo "  missing $HOOKS" >&2
  exit 1
fi

# --- 1. hooks.json is valid JSON ---------------------------------------------
if jq . "$HOOKS" >/dev/null 2>&1; then
  ok "hooks.json is valid JSON"
else
  bad "hooks.json is not valid JSON -- nothing below is meaningful"
  echo "--------------------------------------------------------------------"
  echo "RESULT: $PASS passed, $((FAIL+1)) failed"
  exit 1
fi

# --- wiring, found by BEHAVIOUR never array index ----------------------------
for EVENT in SubagentStop Stop; do
  N=$(jq -r --arg e "$EVENT" '
    [(.hooks[$e] // [])[]
     | select(any(.hooks[]?; .command != null and (.command | contains("heimdall-429-detect.sh"))))]
    | length' "$HOOKS")
  if [ "$N" = "1" ]; then
    ok "$EVENT carries exactly one entry invoking heimdall-429-detect.sh"
  else
    bad "$EVENT: expected exactly 1 matching entry, found $N"
  fi
done

# collateral: this hook must ADD, never REPLACE, the pre-existing owners.
OWNS_METRIC=$(jq -r '
  [(.hooks.SubagentStop // [])[]
   | select(any(.hooks[]?; .command != null and (.command | contains("heimdall-metric-hook"))))]
  | length' "$HOOKS")
[ "$OWNS_METRIC" = "1" ] && ok "SubagentStop still carries its pre-existing heimdall-metric-hook entry" \
  || bad "SubagentStop's pre-existing heimdall-metric-hook entry was lost or duplicated ($OWNS_METRIC)"

OWNS_REMINDER=$(jq -r '
  [(.hooks.Stop // [])[]
   | select(any(.hooks[]?; .command != null and (.command | contains("heimdall-metric-reminder.sh"))))]
  | length' "$HOOKS")
[ "$OWNS_REMINDER" = "1" ] && ok "Stop still carries its pre-existing heimdall-metric-reminder.sh entry" \
  || bad "Stop's pre-existing heimdall-metric-reminder.sh entry was lost or duplicated ($OWNS_REMINDER)"

OWNS_CLAIM=$(jq -r '
  [(.hooks.Stop // [])[]
   | select(any(.hooks[]?; .command != null and (.command | contains("heimdall-claim-check"))))]
  | length' "$HOOKS")
[ "$OWNS_CLAIM" = "1" ] && ok "Stop still carries its pre-existing heimdall-claim-check entry" \
  || bad "Stop's pre-existing heimdall-claim-check entry was lost or duplicated ($OWNS_CLAIM)"

if [ ! -x "$HOOK_SRC" ]; then
  bad "hooks/heimdall-429-detect.sh is not executable -- cannot prove end-to-end"
  echo "--------------------------------------------------------------------"
  echo "RESULT: $PASS passed, $((FAIL+1)) failed"
  exit 1
fi
bash -n "$HOOK_SRC" && ok "hooks/heimdall-429-detect.sh parses (bash -n)" || bad "hooks/heimdall-429-detect.sh has a syntax error"

# --- extract the exact command strings hooks.json actually runs -------------
SUBAGENTSTOP_CMD_FILE="$(mktemp "${TMPDIR:-/tmp}/hmd-429-detect-cmd-sas.XXXXXX")"
STOP_CMD_FILE="$(mktemp "${TMPDIR:-/tmp}/hmd-429-detect-cmd-stop.XXXXXX")"
jq -r '
  [(.hooks.SubagentStop // [])[]
   | select(any(.hooks[]?; .command != null and (.command | contains("heimdall-429-detect.sh"))))]
  | .[0].hooks[0].command' "$HOOKS" > "$SUBAGENTSTOP_CMD_FILE"
jq -r '
  [(.hooks.Stop // [])[]
   | select(any(.hooks[]?; .command != null and (.command | contains("heimdall-429-detect.sh"))))]
  | .[0].hooks[0].command' "$HOOKS" > "$STOP_CMD_FILE"

[ -s "$SUBAGENTSTOP_CMD_FILE" ] && ok "SubagentStop entry has a non-empty command" || bad "SubagentStop entry command is empty"
[ -s "$STOP_CMD_FILE" ] && ok "Stop entry has a non-empty command" || bad "Stop entry command is empty"

# --- sandbox: a fake plugin install (hooks/ + bin/) --------------------------
SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/heimdall-429-detect.XXXXXX")"
trap 'chmod -R u+w "$SANDBOX" 2>/dev/null || true; rm -rf "$SANDBOX"' EXIT

PLUGIN="$SANDBOX/plugin"
PROJECT="$SANDBOX/project"
TRANSCRIPTS="$SANDBOX/transcripts"
mkdir -p "$PLUGIN/hooks" "$PLUGIN/bin/lib" "$PROJECT" "$TRANSCRIPTS"

cp "$HOOK_SRC" "$PLUGIN/hooks/heimdall-429-detect.sh"
cp "$MARK_SRC" "$PLUGIN/bin/heimdall-429-mark"
cp "$QUOTA_STOP_SRC" "$PLUGIN/bin/lib/quota_stop.py"
[ -f "$PLUGIN/bin/lib/quota_stop.py" ] || { echo "FATAL: quota_stop.py failed to stage into sandbox" >&2; exit 1; }
chmod +x "$PLUGIN/hooks/heimdall-429-detect.sh" "$PLUGIN/bin/heimdall-429-mark"

MARKER="$SANDBOX/429-marker.json"

# The hook labels a recorded stop with HMD_BACKEND when it is set (an hmd session exports claude-code) and only otherwise
# detects the backend from the payload; the snapshot enrichment of cases 29 and 55-58 is vetted against that label. An
# ambient value would decide every case, so it is cleared, and the cases that need one set it themselves.
unset HMD_BACKEND

iso_ts_offset() {
  # $1 = signed seconds offset from now (e.g. -10 = 10s ago). Delegates to
  # python3 exactly like test/heimdall-429-mark.test.sh's own case 9/12
  # fixtures, sidestepping BSD `date -v` vs GNU `date -d` divergence -- the
  # same reason the detector itself computes age entirely inside jq.
  python3 -c "import time,sys; print(time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(time.time()+float(sys.argv[1]))))" "$1"
}

run_hook() {
  # $1 = payload json (stdin). $2 = "Stop" to route through the Stop-array
  # wrapper instead of SubagentStop's (default). export inside this subshell
  # so the wrapper's own CLAUDE_PLUGIN_ROOT lookup sees it -- a `VAR=val \`
  # pipeline prefix would only scope to `printf`, never reach `bash
  # "$cmdfile"` (same caveat test/heimdall-metric-hook.test.sh documents for
  # its own run_hook()).
  local cmdfile="$SUBAGENTSTOP_CMD_FILE"
  [ "${2:-}" = "Stop" ] && cmdfile="$STOP_CMD_FILE"
  (
    cd "$SANDBOX" || exit 1
    unset HEIMDALL_HOME
    export CLAUDE_PLUGIN_ROOT="$PLUGIN"
    export CLAUDE_PROJECT_DIR="$PROJECT"
    export HEIMDALL_429_MARKER_FILE="$MARKER"
    printf '%s' "$1" | bash "$cmdfile" > /dev/null 2> "$SANDBOX/stderr.log"
  )
}

marker_exists() { [ -f "$MARKER" ]; }
marker_reason() { python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('reason',''))" "$MARKER" 2>/dev/null || true; }
reset_marker() { rm -f "$MARKER"; }

# --- fixture transcripts ------------------------------------------------------
FRESH_429_TS=$(iso_ts_offset -10)
STALE_429_TS=$(iso_ts_offset -999999)
FRESH_529_TS=$(iso_ts_offset -10)
FRESH_403_TS=$(iso_ts_offset -10)

write_fresh_429() {
  cat > "$1" <<EOF
{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"ls"}}]}}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"file1.txt","is_error":false}]}}
{"isApiErrorMessage":true,"error":"rate_limit","apiErrorStatus":429,"requestId":"req_test_fresh_429","timestamp":"$FRESH_429_TS"}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"DONE"}]}}
EOF
}
write_stale_429() {
  cat > "$1" <<EOF
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"working"}]}}
{"isApiErrorMessage":true,"error":"rate_limit","apiErrorStatus":429,"requestId":"req_test_stale_429","timestamp":"$STALE_429_TS"}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"DONE"}]}}
EOF
}
write_clean() {
  cat > "$1" <<EOF
{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_2","name":"Bash","input":{"command":"npm test"}}]}}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_2","content":"12 passing","is_error":false}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"DONE. 12 passing."}]}}
EOF
}
write_fresh_529() {
  cat > "$1" <<EOF
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"working"}]}}
{"isApiErrorMessage":true,"error":"server_error","apiErrorStatus":529,"requestId":"req_test_529","timestamp":"$FRESH_529_TS"}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"DONE"}]}}
EOF
}
write_fresh_403() {
  cat > "$1" <<EOF
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"working"}]}}
{"isApiErrorMessage":true,"error":"oauth_org_not_allowed","apiErrorStatus":403,"requestId":"req_test_403","timestamp":"$FRESH_403_TS"}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"DONE"}]}}
EOF
}
write_mixed() {
  cat > "$1" <<EOF
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"working"}]}}
{"isApiErrorMessage":true,"error":"rate_limit","apiErrorStatus":429,"requestId":"req_test_old_429","timestamp":"$STALE_429_TS"}
{"isApiErrorMessage":true,"error":"server_error","apiErrorStatus":529,"requestId":"req_test_mixed_529","timestamp":"$FRESH_529_TS"}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_3","content":"Exit code 1","is_error":true}]}}
{"isApiErrorMessage":true,"error":"rate_limit","apiErrorStatus":429,"requestId":"req_test_mixed_fresh_429","timestamp":"$FRESH_429_TS"}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"DONE"}]}}
EOF
}

MALFORMED_TRANSCRIPT="$TRANSCRIPTS/malformed.jsonl"
printf 'not json at all {{{\nrandom garbage line\n' > "$MALFORMED_TRANSCRIPT"

FRESH_429_TRANSCRIPT="$TRANSCRIPTS/fresh-429.jsonl";  write_fresh_429 "$FRESH_429_TRANSCRIPT"
STALE_429_TRANSCRIPT="$TRANSCRIPTS/stale-429.jsonl";  write_stale_429 "$STALE_429_TRANSCRIPT"
CLEAN_TRANSCRIPT="$TRANSCRIPTS/clean.jsonl";           write_clean "$CLEAN_TRANSCRIPT"
FRESH_529_TRANSCRIPT="$TRANSCRIPTS/fresh-529.jsonl";  write_fresh_529 "$FRESH_529_TRANSCRIPT"
FRESH_403_TRANSCRIPT="$TRANSCRIPTS/fresh-403.jsonl";  write_fresh_403 "$FRESH_403_TRANSCRIPT"
MIXED_TRANSCRIPT="$TRANSCRIPTS/mixed.jsonl";           write_mixed "$MIXED_TRANSCRIPT"

# --- Tier 3 fixtures: PROSE-ONLY transcripts, zero structural records at all,
# shaped exactly like a real queue-operation task-notification (the same
# shape test/heimdall-agent-resume.test.sh's mk_notif2() already models for
# this repo's real parent-transcript records).
write_prose_transcript() {
  # $1 = output path, $2 = timestamp (ISO), $3 = summary text, $4 = task id
  local path="$1" ts="$2" summary="$3" id="$4" body
  body="$(printf '<task-notification>\n<task-id>%s</task-id>\n<tool-use-id>toolu_01FixtureToolUseId00</tool-use-id>\n<output-file>%s/%s.output</output-file>\n<status>failed</status>\n<summary>%s</summary>\n<note>A task-notification fires each time this agent stops.</note>' \
    "$id" "$TRANSCRIPTS" "$id" "$summary")"
  jq -nc --arg c "$body" --arg s "test-session-fixture" --arg ts "$ts" \
    '{type:"queue-operation", operation:"enqueue", timestamp:$ts, sessionId:$s, content:$c}' > "$path"
}

PROSE_FRESH_TS=$(iso_ts_offset -10)
PROSE_STALE_TS=$(iso_ts_offset -999999)

# REAL verbatim production string (2026-09-06): hour-only reset, no ":MM" --
# the exact shape that was silently un-classifiable before the quota_stop.py
# RESET_RE fix landed.
FRESH_PROSE_429_SUMMARY="Agent terminated early due to an API error: You've hit your session limit · resets 2pm (Asia/Calcutta)"
FRESH_PROSE_MINUTES_SUMMARY="Agent terminated early due to an API error: You've hit your usage limit · resets 5:40pm (Asia/Calcutta)"
PROSE_NO_RESET_SUMMARY="Agent terminated early due to an API error: You've hit your session limit for this billing period."
PROSE_529_SUMMARY="Agent terminated early due to an API error: 529 Overloaded, please retry your request"

FRESH_PROSE_429_TRANSCRIPT="$TRANSCRIPTS/fresh-prose-429.jsonl"
write_prose_transcript "$FRESH_PROSE_429_TRANSCRIPT" "$PROSE_FRESH_TS" "$FRESH_PROSE_429_SUMMARY" "task-fresh-prose-429"

STALE_PROSE_429_TRANSCRIPT="$TRANSCRIPTS/stale-prose-429.jsonl"
write_prose_transcript "$STALE_PROSE_429_TRANSCRIPT" "$PROSE_STALE_TS" "$FRESH_PROSE_429_SUMMARY" "task-stale-prose-429"

FRESH_PROSE_MINUTES_TRANSCRIPT="$TRANSCRIPTS/fresh-prose-minutes.jsonl"
write_prose_transcript "$FRESH_PROSE_MINUTES_TRANSCRIPT" "$PROSE_FRESH_TS" "$FRESH_PROSE_MINUTES_SUMMARY" "task-fresh-prose-minutes"

PROSE_NO_RESET_TRANSCRIPT="$TRANSCRIPTS/prose-no-reset.jsonl"
write_prose_transcript "$PROSE_NO_RESET_TRANSCRIPT" "$PROSE_FRESH_TS" "$PROSE_NO_RESET_SUMMARY" "task-prose-no-reset"

PROSE_529_TRANSCRIPT="$TRANSCRIPTS/prose-529.jsonl"
write_prose_transcript "$PROSE_529_TRANSCRIPT" "$PROSE_FRESH_TS" "$PROSE_529_SUMMARY" "task-prose-529"

# A fresh STRUCTURAL 429 alongside an unrelated fresh PROSE 429 in the same
# file -- Tier 1 must win; Tier 3 must never even be consulted once Tier 1
# already found a match (tier order is real, not incidental).
write_structural_plus_prose() {
  local path="$1" prose_body
  write_fresh_429 "$path"
  prose_body="$(printf '<task-notification>\n<task-id>task-mixed-tier</task-id>\n<tool-use-id>toolu_01FixtureToolUseId00</tool-use-id>\n<output-file>%s/task-mixed-tier.output</output-file>\n<status>failed</status>\n<summary>%s</summary>\n<note>A task-notification fires each time this agent stops.</note>' \
    "$TRANSCRIPTS" "$FRESH_PROSE_429_SUMMARY")"
  jq -nc --arg c "$prose_body" --arg s "test-session-fixture" --arg ts "$PROSE_FRESH_TS" \
    '{type:"queue-operation", operation:"enqueue", timestamp:$ts, sessionId:$s, content:$c}' >> "$path"
}
STRUCTURAL_PLUS_PROSE_TRANSCRIPT="$TRANSCRIPTS/structural-plus-prose.jsonl"
write_structural_plus_prose "$STRUCTURAL_PLUS_PROSE_TRANSCRIPT"

# --- 3. real 429 via agent_transcript_path -> marker written -----------------
reset_marker
PAYLOAD=$(jq -cn --arg tp "$FRESH_429_TRANSCRIPT" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp, last_assistant_message:"DONE"}')
run_hook "$PAYLOAD" SubagentStop
if marker_exists; then
  ok "real 429 via agent_transcript_path writes a marker"
  R=$(marker_reason)
  [ "$R" = "subagentstop-transcript-429" ] && ok "marker reason exactly reflects hook_event_name=SubagentStop (got: $R)" \
    || bad "marker reason mismatch for SubagentStop (got: $R)"
else
  bad "real 429 via agent_transcript_path did NOT write a marker"
fi

# --- 4. real 429 via transcript_path fallback (Stop shape) -------------------
reset_marker
PAYLOAD=$(jq -cn --arg tp "$FRESH_429_TRANSCRIPT" '{hook_event_name:"Stop", transcript_path:$tp, last_assistant_message:"DONE"}')
run_hook "$PAYLOAD" Stop
if marker_exists; then
  ok "real 429 via transcript_path (Stop shape, no agent_transcript_path key) writes a marker"
  R=$(marker_reason)
  [ "$R" = "stop-transcript-429" ] && ok "marker reason exactly reflects hook_event_name=Stop (got: $R)" \
    || bad "marker reason mismatch for Stop (got: $R)"
else
  bad "real 429 via transcript_path fallback did NOT write a marker"
fi

# --- 5. clean completion -> no marker -----------------------------------------
reset_marker
PAYLOAD=$(jq -cn --arg tp "$CLEAN_TRANSCRIPT" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp, last_assistant_message:"DONE"}')
run_hook "$PAYLOAD"
marker_exists && bad "clean transcript incorrectly wrote a marker" \
  || ok "clean transcript (no isApiErrorMessage records) writes no marker"

# --- 6. non-429 API error (server_error/529) -> no marker ---------------------
reset_marker
PAYLOAD=$(jq -cn --arg tp "$FRESH_529_TRANSCRIPT" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp}')
run_hook "$PAYLOAD"
marker_exists && bad "server_error/529 incorrectly wrote a marker (rate_limit-only rule violated)" \
  || ok "server_error/529 (fresh, real API error) writes no marker -- never a heuristic"

# --- 7. non-429 API error (oauth_org_not_allowed/403) -> no marker ------------
reset_marker
PAYLOAD=$(jq -cn --arg tp "$FRESH_403_TRANSCRIPT" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp}')
run_hook "$PAYLOAD"
marker_exists && bad "oauth_org_not_allowed/403 incorrectly wrote a marker" \
  || ok "oauth_org_not_allowed/403 (fresh, real API error) writes no marker"

# --- 8. STALE 429 (outside recency window) -> no marker -----------------------
reset_marker
PAYLOAD=$(jq -cn --arg tp "$STALE_429_TRANSCRIPT" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp}')
run_hook "$PAYLOAD"
marker_exists && bad "stale 429 (999999s old) incorrectly wrote a marker -- recency bound violated" \
  || ok "stale 429 outside the default recency window writes no marker"

# --- 9. malformed/garbage stdin -> exit 0, no marker, no crash ----------------
reset_marker
RC=0
run_hook 'not-json-at-all {{{' || RC=$?
[ "$RC" -eq 0 ] && ok "malformed stdin exits 0" || bad "malformed stdin exited $RC, expected 0"
marker_exists && bad "malformed stdin incorrectly wrote a marker" || ok "malformed stdin writes no marker"

# --- 10. missing/nonexistent transcript path -> exit 0, no marker ------------
reset_marker
PAYLOAD=$(jq -cn --arg tp "$TRANSCRIPTS/does-not-exist.jsonl" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp}')
RC=0
run_hook "$PAYLOAD" || RC=$?
[ "$RC" -eq 0 ] && ok "nonexistent transcript path exits 0" || bad "nonexistent transcript path exited $RC, expected 0"
marker_exists && bad "nonexistent transcript path incorrectly wrote a marker" || ok "nonexistent transcript path writes no marker"

# --- 11. both transcript-path fields absent -> exit 0, no marker -------------
reset_marker
PAYLOAD=$(jq -cn '{hook_event_name:"SubagentStop", last_assistant_message:"DONE"}')
RC=0
run_hook "$PAYLOAD" || RC=$?
[ "$RC" -eq 0 ] && ok "payload with neither transcript-path field exits 0" || bad "no-transcript-field payload exited $RC, expected 0"
marker_exists && bad "no-transcript-field payload incorrectly wrote a marker" || ok "payload with neither transcript-path field writes no marker"

# --- 12. transcript path is a directory, not a file -> exit 0, no marker -----
reset_marker
PAYLOAD=$(jq -cn --arg tp "$TRANSCRIPTS" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp}')
RC=0
run_hook "$PAYLOAD" || RC=$?
[ "$RC" -eq 0 ] && ok "transcript path that is a directory exits 0" || bad "directory transcript path exited $RC, expected 0"
marker_exists && bad "directory transcript path incorrectly wrote a marker" || ok "transcript path that is a directory writes no marker"

# --- 13. unreadable transcript file (chmod 000) -> exit 0, no marker --------
if [ "$(id -u)" = "0" ]; then
  echo "  SKIP unreadable-file case: running as root, permission bits are not enforced"
else
  reset_marker
  UNREADABLE="$TRANSCRIPTS/unreadable.jsonl"
  write_fresh_429 "$UNREADABLE"
  chmod 000 "$UNREADABLE"
  PAYLOAD=$(jq -cn --arg tp "$UNREADABLE" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp}')
  RC=0
  run_hook "$PAYLOAD" || RC=$?
  [ "$RC" -eq 0 ] && ok "unreadable transcript file exits 0" || bad "unreadable transcript file exited $RC, expected 0"
  marker_exists && bad "unreadable transcript file incorrectly wrote a marker" || ok "unreadable transcript file (chmod 000) writes no marker"
  chmod 644 "$UNREADABLE"
fi

# --- 14. jq unavailable on PATH -> exit 0, no marker (fails open) ------------
reset_marker
NOJQ_DIR="$SANDBOX/nojq-path"
mkdir -p "$NOJQ_DIR"
for tool in bash sh cat tail tr dirname readlink mktemp basename env; do
  p=$(command -v "$tool" 2>/dev/null) && ln -sf "$p" "$NOJQ_DIR/$tool" 2>/dev/null
done
PAYLOAD=$(jq -cn --arg tp "$FRESH_429_TRANSCRIPT" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp}')
RC=0
( cd "$SANDBOX" && unset HEIMDALL_HOME && export CLAUDE_PLUGIN_ROOT="$PLUGIN" CLAUDE_PROJECT_DIR="$PROJECT" HEIMDALL_429_MARKER_FILE="$MARKER" PATH="$NOJQ_DIR"; printf '%s' "$PAYLOAD" | bash "$SUBAGENTSTOP_CMD_FILE" >/dev/null 2>&1 ) || RC=$?
[ "$RC" -eq 0 ] && ok "jq unavailable on PATH exits 0" || bad "jq-unavailable case exited $RC, expected 0"
marker_exists && bad "jq-unavailable case incorrectly wrote a marker" || ok "jq unavailable on PATH writes no marker (fails open)"

# --- 14b. python3 absent (jq present) -> Tier 1 still detects via its jq-only path (BACKLOG F4) ---
# A fake mark bin records the call: the real one is a python3 script, so only the hook's own detection is under test.
NOPY_DIR="$SANDBOX/nopy-path"
mkdir -p "$NOPY_DIR"
for tool in bash sh cat tail tr dirname readlink mktemp basename env jq grep sed head date rm; do
  p=$(command -v "$tool" 2>/dev/null) && ln -sf "$p" "$NOPY_DIR/$tool" 2>/dev/null
done
NOPY_MARK="$SANDBOX/nopy-mark.sh"
NOPY_SENTINEL="$SANDBOX/nopy-mark-called.txt"
printf '#!/bin/sh\nprintf "%%s" "$*" > "%s"\n' "$NOPY_SENTINEL" > "$NOPY_MARK"
chmod +x "$NOPY_MARK"
nopy_run() {
  rm -f "$NOPY_SENTINEL"
  ( cd "$SANDBOX" && unset HEIMDALL_HOME && export CLAUDE_PLUGIN_ROOT="$PLUGIN" CLAUDE_PROJECT_DIR="$PROJECT" HEIMDALL_429_MARKER_FILE="$MARKER" HMD_429_MARK_BIN="$NOPY_MARK" PATH="$NOPY_DIR"; printf '%s' "$1" | bash "$SUBAGENTSTOP_CMD_FILE" >/dev/null 2>&1 )
}
PATH="$NOPY_DIR" command -v python3 >/dev/null 2>&1 && bad "14b fixture leaked python3 onto the stripped PATH"
NOPY_RC=0
nopy_run "$(jq -cn --arg tp "$FRESH_429_TRANSCRIPT" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp}')" || NOPY_RC=$?
[ "$NOPY_RC" -eq 0 ] && ok "python3 absent exits 0" || bad "python3-absent case exited $NOPY_RC, expected 0"
[ -s "$NOPY_SENTINEL" ] && ok "python3 absent: Tier 1 still marks a fresh structural 429 (jq-only path)" || bad "python3 absent: fresh 429 was not marked"
NOPY_RC=0
nopy_run "$(jq -cn --arg tp "$STALE_429_TRANSCRIPT" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp}')" || NOPY_RC=$?
[ "$NOPY_RC" -eq 0 ] && [ ! -s "$NOPY_SENTINEL" ] && ok "python3 absent: a stale 429 is not marked (window kept)" || bad "python3 absent: stale 429 marked or exit $NOPY_RC"
NOPY_RC=0
nopy_run "$(jq -cn --arg tp "$CLEAN_TRANSCRIPT" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp}')" || NOPY_RC=$?
[ "$NOPY_RC" -eq 0 ] && [ ! -s "$NOPY_SENTINEL" ] && ok "python3 absent: a clean transcript is not marked" || bad "python3 absent: clean transcript marked or exit $NOPY_RC"

# --- 15. multiple records, only one fresh 429 mixed with noise -> marks -----
reset_marker
PAYLOAD=$(jq -cn --arg tp "$MIXED_TRANSCRIPT" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp}')
run_hook "$PAYLOAD"
marker_exists && ok "mixed transcript (stale 429 + fresh 529 + ordinary tool error + fresh 429) correctly marks on the genuine fresh 429" \
  || bad "mixed transcript failed to mark despite a genuine fresh 429 present"

# --- 16. HMD_429_MARK_BIN override is honored --------------------------------
reset_marker
FAKE_MARK_BIN="$SANDBOX/fake-mark-bin.sh"
FAKE_MARK_SENTINEL="$SANDBOX/fake-mark-called.txt"
rm -f "$FAKE_MARK_SENTINEL"
cat > "$FAKE_MARK_BIN" <<FAKEEOF
#!/usr/bin/env bash
printf '%s\n' "\$*" > "$FAKE_MARK_SENTINEL"
exit 0
FAKEEOF
chmod +x "$FAKE_MARK_BIN"
PAYLOAD=$(jq -cn --arg tp "$FRESH_429_TRANSCRIPT" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp}')
( cd "$SANDBOX" && unset HEIMDALL_HOME && export CLAUDE_PLUGIN_ROOT="$PLUGIN" CLAUDE_PROJECT_DIR="$PROJECT" HEIMDALL_429_MARKER_FILE="$MARKER" HMD_429_MARK_BIN="$FAKE_MARK_BIN"; printf '%s' "$PAYLOAD" | bash "$SUBAGENTSTOP_CMD_FILE" >/dev/null 2>&1 )
if [ -f "$FAKE_MARK_SENTINEL" ]; then
  ok "HMD_429_MARK_BIN override is honored -- the override binary was invoked, not the real one"
  ARGS=$(cat "$FAKE_MARK_SENTINEL")
  case "$ARGS" in
    "mark --reason subagentstop-transcript-429") ok "override invoked with the exact 'mark --reason <slug>' shape it always uses (got: $ARGS)" ;;
    *) bad "override invoked with unexpected args: $ARGS" ;;
  esac
else
  bad "HMD_429_MARK_BIN override was NOT invoked -- env var ignored"
fi
marker_exists && bad "HMD_429_MARK_BIN case: real marker file unexpectedly written (override should have replaced the real mark tool)" \
  || ok "HMD_429_MARK_BIN case: real marker file correctly untouched (fake binary intercepted the call)"

# --- 17. HMD_429_DETECT_WINDOW_SECS override is honored ----------------------
reset_marker
PAYLOAD=$(jq -cn --arg tp "$STALE_429_TRANSCRIPT" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp}')
( cd "$SANDBOX" && unset HEIMDALL_HOME && export CLAUDE_PLUGIN_ROOT="$PLUGIN" CLAUDE_PROJECT_DIR="$PROJECT" HEIMDALL_429_MARKER_FILE="$MARKER" HMD_429_DETECT_WINDOW_SECS=100000000; printf '%s' "$PAYLOAD" | bash "$SUBAGENTSTOP_CMD_FILE" >/dev/null 2>&1 )
marker_exists && ok "HMD_429_DETECT_WINDOW_SECS override widens the recency window -- an otherwise-stale 429 now marks" \
  || bad "HMD_429_DETECT_WINDOW_SECS override had no effect -- stale record still not marked"

# --- 18. HMD_429_DETECT_TRANSCRIPT_TAIL_BYTES override is honored ------------
# Baseline: the SAME transcript marks under default tail-byte settings...
reset_marker
PAYLOAD=$(jq -cn --arg tp "$FRESH_429_TRANSCRIPT" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp}')
run_hook "$PAYLOAD"
if marker_exists; then
  ok "baseline: fresh-429 transcript marks under default tail-byte window (sanity check for case 18)"
else
  bad "baseline for case 18 unexpectedly failed to mark -- cannot proceed with tail-byte override check"
fi
# ...but a tiny override that can't reach the record misses it.
reset_marker
( cd "$SANDBOX" && unset HEIMDALL_HOME && export CLAUDE_PLUGIN_ROOT="$PLUGIN" CLAUDE_PROJECT_DIR="$PROJECT" HEIMDALL_429_MARKER_FILE="$MARKER" HMD_429_DETECT_TRANSCRIPT_TAIL_BYTES=5; printf '%s' "$PAYLOAD" | bash "$SUBAGENTSTOP_CMD_FILE" >/dev/null 2>&1 )
if marker_exists; then
  bad "HMD_429_DETECT_TRANSCRIPT_TAIL_BYTES=5 still marked -- override had no effect on the bounded read"
else
  ok "HMD_429_DETECT_TRANSCRIPT_TAIL_BYTES=5 correctly misses the record (override genuinely bounds the read)"
fi

# --- 19. FRESH prose-only 429 (real hour-only string, zero structural record) -
reset_marker
PAYLOAD=$(jq -cn --arg tp "$FRESH_PROSE_429_TRANSCRIPT" '{hook_event_name:"Stop", transcript_path:$tp, last_assistant_message:"done"}')
run_hook "$PAYLOAD" Stop
if marker_exists; then
  ok "FRESH prose-only 429 (real hour-only 'resets 2pm' string, zero structural record anywhere) writes a marker"
  R=$(marker_reason)
  [ "$R" = "stop-prose-transcript-429" ] && ok "marker reason exactly reflects the -prose tier (got: $R)" \
    || bad "marker reason mismatch for Tier 3 prose match (got: $R)"
else
  bad "FRESH prose-only 429 did NOT write a marker -- the Tier 3 gap is not actually closed"
fi

# --- 20. FRESH prose-only 429, minutes-present reset -> marker written -------
reset_marker
PAYLOAD=$(jq -cn --arg tp "$FRESH_PROSE_MINUTES_TRANSCRIPT" '{hook_event_name:"Stop", transcript_path:$tp}')
run_hook "$PAYLOAD" Stop
marker_exists && ok "FRESH prose-only 429 (minutes-present reset clause) also writes a marker (no regression)" \
  || bad "FRESH prose-only 429 (minutes-present) failed to mark"

# --- 21. STALE prose-only 429 -> NO marker (180 accumulated records) --------
reset_marker
PAYLOAD=$(jq -cn --arg tp "$STALE_PROSE_429_TRANSCRIPT" '{hook_event_name:"Stop", transcript_path:$tp}')
run_hook "$PAYLOAD" Stop
marker_exists && bad "STALE prose-only 429 incorrectly wrote a marker -- with 180 accumulated historical occurrences this is the most dangerous possible failure" \
  || ok "STALE prose-only 429 (999999s old) writes no marker -- recency is enforced per candidate line, not just once per hook call"

# --- 22. prose anchor present, NO reset clause -> NO marker ------------------
reset_marker
PAYLOAD=$(jq -cn --arg tp "$PROSE_NO_RESET_TRANSCRIPT" '{hook_event_name:"Stop", transcript_path:$tp}')
run_hook "$PAYLOAD" Stop
marker_exists && bad "prose anchor-only (no reset clause) incorrectly wrote a marker" \
  || ok "prose anchor-only (no reset clause) writes no marker -- the classifier's reset-clause requirement holds through the hook"

# --- 23. 529/overload prose -> NO marker -------------------------------------
reset_marker
PAYLOAD=$(jq -cn --arg tp "$PROSE_529_TRANSCRIPT" '{hook_event_name:"Stop", transcript_path:$tp}')
run_hook "$PAYLOAD" Stop
marker_exists && bad "529/overload prose incorrectly wrote a marker" \
  || ok "529/overload prose (no quota anchor at all) writes no marker"

# --- 24. SubagentStop path never runs the Tier 3 prose scan ------------------
reset_marker
PAYLOAD=$(jq -cn --arg tp "$FRESH_PROSE_429_TRANSCRIPT" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp}')
run_hook "$PAYLOAD" SubagentStop
marker_exists && bad "SubagentStop path incorrectly ran the Tier 3 prose scan (should be Stop-only)" \
  || ok "SubagentStop path does not run the Tier 3 prose scan even given byte-identical fresh prose (agent_transcript_path present, correctly Stop-gated)"

# --- 25. HMD_QUOTA_STOP_PY override is honored -------------------------------
reset_marker
FAKE_QUOTA_STOP_PY="$SANDBOX/fake-quota-stop.py"
FAKE_QUOTA_STOP_SENTINEL="$SANDBOX/fake-quota-stop-called.txt"
rm -f "$FAKE_QUOTA_STOP_SENTINEL"
cat > "$FAKE_QUOTA_STOP_PY" <<FAKEPYEOF
import sys
open("$FAKE_QUOTA_STOP_SENTINEL", "w").write("called")
print('{"class": "unknown"}')
sys.exit(1)
FAKEPYEOF
PAYLOAD=$(jq -cn --arg tp "$FRESH_PROSE_429_TRANSCRIPT" '{hook_event_name:"Stop", transcript_path:$tp}')
( cd "$SANDBOX" && unset HEIMDALL_HOME && export CLAUDE_PLUGIN_ROOT="$PLUGIN" CLAUDE_PROJECT_DIR="$PROJECT" HEIMDALL_429_MARKER_FILE="$MARKER" HMD_QUOTA_STOP_PY="$FAKE_QUOTA_STOP_PY"; printf '%s' "$PAYLOAD" | bash "$STOP_CMD_FILE" >/dev/null 2>&1 )
if [ -f "$FAKE_QUOTA_STOP_SENTINEL" ]; then
  ok "HMD_QUOTA_STOP_PY override is honored -- the override classifier was actually invoked"
else
  bad "HMD_QUOTA_STOP_PY override was NOT invoked -- env var ignored"
fi
marker_exists && bad "HMD_QUOTA_STOP_PY override case: marker written despite the override reporting 'unknown' -- verdict ignored downstream" \
  || ok "HMD_QUOTA_STOP_PY override case: no marker written, matching the override's honest 'unknown' verdict"

# --- 26. Tier 3 is strictly last-resort (structural + unrelated prose) ------
reset_marker
PAYLOAD=$(jq -cn --arg tp "$STRUCTURAL_PLUS_PROSE_TRANSCRIPT" '{hook_event_name:"Stop", transcript_path:$tp}')
run_hook "$PAYLOAD" Stop
if marker_exists; then
  R=$(marker_reason)
  [ "$R" = "stop-transcript-429" ] && ok "structural 429 alongside an unrelated fresh prose 429 marks via Tier 1, never Tier 3 (got: $R)" \
    || bad "tier-order violated -- expected stop-transcript-429, got: $R"
else
  bad "structural+prose transcript failed to mark at all"
fi

# --- collateral: every other live hook event still present -------------------
for EVENT in UserPromptSubmit PreToolUse PostToolUse SessionStart SessionEnd; do
  N=$(jq -r --arg e "$EVENT" '(.hooks[$e] // []) | length' "$HOOKS")
  if [ "${N:-0}" -ge 1 ]; then
    ok "$EVENT still registered ($N entr$([ "$N" = 1 ] && echo y || echo ies))"
  else
    bad "$EVENT lost all entries"
  fi
done

# --- 27-33: Antigravity shapes + automatic Stop recording + SubagentStop watchdog ---
AGY_PROJ="$SANDBOX/agy-project"
mkdir -p "$AGY_PROJ"
git -C "$AGY_PROJ" init -q -b main >/dev/null 2>&1
git -C "$AGY_PROJ" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
cp "$REPO/bin/heimdall-quota-resume" "$PLUGIN/bin/heimdall-quota-resume"
chmod +x "$PLUGIN/bin/heimdall-quota-resume"

# 27. agy created_at + string ERROR_MESSAGE -> marks AND writes QUOTA-STOP.json
reset_marker
rm -rf "$AGY_PROJ/.planning"
AGY_HOME="$SANDBOX/agy-home-27"
AGY_ERR_TR="$TRANSCRIPTS/agy-error-msg.jsonl"
jq -nc --arg ts "$FRESH_429_TS" \
  '{type:"ERROR_MESSAGE", created_at:$ts, error:"RESOURCE_EXHAUSTED (code 429): Individual quota reached. Resets in 2h44m."}' > "$AGY_ERR_TR"
PAYLOAD=$(jq -cn --arg tp "$AGY_ERR_TR" '{hookEventName:"Stop", conversationId:"conv-agy-27", transcriptPath:$tp}')
(
  cd "$SANDBOX" || exit 1
  export HEIMDALL_HOME="$AGY_HOME" CLAUDE_PLUGIN_ROOT="$PLUGIN" CLAUDE_PROJECT_DIR="$AGY_PROJ" HEIMDALL_429_MARKER_FILE="$MARKER"
  printf '%s' "$PAYLOAD" | bash "$STOP_CMD_FILE" >/dev/null 2>"$SANDBOX/stderr-27.log"
)
if marker_exists && [ -f "$AGY_PROJ/.planning/QUOTA-STOP.json" ] \
   && [ "$(jq -r '.status' "$AGY_PROJ/.planning/QUOTA-STOP.json")" = "waiting" ] \
   && [ "$(jq -r '.reset_local' "$AGY_PROJ/.planning/QUOTA-STOP.json")" = "in 2h44m" ] \
   && [ "$(jq -r '.session_id' "$AGY_PROJ/.planning/QUOTA-STOP.json")" = "conv-agy-27" ]; then
  ok "agy created_at + string ERROR_MESSAGE marks 429 and auto-records QUOTA-STOP.json"
else
  bad "agy ERROR_MESSAGE auto-record failed — marker=$(marker_exists && echo yes || echo no) state=$(cat "$AGY_PROJ/.planning/QUOTA-STOP.json" 2>/dev/null)"
fi

# 28. Short duration (< HMD_QUOTA_MIN_RECORD_WAIT_S=15) marks 429 but does NOT record QUOTA-STOP.json
reset_marker
rm -rf "$AGY_PROJ/.planning"
AGY_SHORT_TR="$TRANSCRIPTS/agy-short-msg.jsonl"
jq -nc --arg ts "$FRESH_429_TS" \
  '{type:"ERROR_MESSAGE", created_at:$ts, error:"RESOURCE_EXHAUSTED (code 429): Individual quota reached. Resets in 5s."}' > "$AGY_SHORT_TR"
PAYLOAD=$(jq -cn --arg tp "$AGY_SHORT_TR" '{hookEventName:"Stop", conversationId:"conv-agy-28", transcriptPath:$tp}')
(
  cd "$SANDBOX" || exit 1
  export HEIMDALL_HOME="$AGY_HOME" CLAUDE_PLUGIN_ROOT="$PLUGIN" CLAUDE_PROJECT_DIR="$AGY_PROJ" HEIMDALL_429_MARKER_FILE="$MARKER"
  printf '%s' "$PAYLOAD" | bash "$STOP_CMD_FILE" >/dev/null 2>&1
)
if marker_exists && [ ! -f "$AGY_PROJ/.planning/QUOTA-STOP.json" ]; then
  ok "short duration (5s < 15s min) marks 429 without recording QUOTA-STOP.json"
else
  bad "short duration guard failed — marker=$(marker_exists && echo yes || echo no) state_exists=$([ -f "$AGY_PROJ/.planning/QUOTA-STOP.json" ] && echo yes || echo no)"
fi

# 29. Stop structural 429 without duration + rate-limits.json fallback -> auto-records QUOTA-STOP.json.
# An agy stop only trusts a snapshot STAMPED for agy (an unstamped one is the Claude statusline's account snapshot: case 56).
reset_marker
rm -rf "$AGY_PROJ/.planning"
RL_HOME="$SANDBOX/agy-home-29"
mkdir -p "$RL_HOME"
NOW_29="$(python3 -c 'import time; print(int(time.time()))')"
jq -n --argjson ra "$((NOW_29 + 1800))" --argjson obs "$NOW_29" \
  '{source:"agy", observed_at:$obs, five_hour:{used_percentage:99.8, resets_at:$ra}}' > "$RL_HOME/rate-limits.json"
AGY_NODUR_TR="$TRANSCRIPTS/agy-nodur.jsonl"
jq -nc --arg ts "$FRESH_429_TS" \
  '{created_at:$ts, error:{code:429, status:"RESOURCE_EXHAUSTED", message:"quota exceeded"}}' > "$AGY_NODUR_TR"
PAYLOAD=$(jq -cn --arg tp "$AGY_NODUR_TR" '{hookEventName:"Stop", conversationId:"conv-agy-29", transcriptPath:$tp}')
(
  cd "$SANDBOX" || exit 1
  export HEIMDALL_HOME="$RL_HOME" CLAUDE_PLUGIN_ROOT="$PLUGIN" CLAUDE_PROJECT_DIR="$AGY_PROJ" HEIMDALL_429_MARKER_FILE="$MARKER" HEIMDALL_QUOTA_NOW_EPOCH="$NOW_29"
  printf '%s' "$PAYLOAD" | bash "$STOP_CMD_FILE" >/dev/null 2>&1
)
if marker_exists && [ -f "$AGY_PROJ/.planning/QUOTA-STOP.json" ] \
   && [ "$(jq -r '.reset_epoch' "$AGY_PROJ/.planning/QUOTA-STOP.json")" = "$((NOW_29 + 1800))" ] \
   && [ "$(jq -r '.session_id' "$AGY_PROJ/.planning/QUOTA-STOP.json")" = "conv-agy-29" ]; then
  ok "Stop structural 429 without duration falls back to rate-limits.json and records QUOTA-STOP.json"
else
  bad "Stop rate-limits fallback failed — marker=$(marker_exists && echo yes || echo no) state=$(cat "$AGY_PROJ/.planning/QUOTA-STOP.json" 2>/dev/null)"
fi

# 30. HMD_AUTO_CONTINUE_RECORD=0 suppresses QUOTA-STOP.json while keeping marker
reset_marker
rm -rf "$AGY_PROJ/.planning"
PAYLOAD=$(jq -cn --arg tp "$AGY_ERR_TR" '{hookEventName:"Stop", conversationId:"conv-agy-30", transcriptPath:$tp}')
(
  cd "$SANDBOX" || exit 1
  export HEIMDALL_HOME="$AGY_HOME" CLAUDE_PLUGIN_ROOT="$PLUGIN" CLAUDE_PROJECT_DIR="$AGY_PROJ" HEIMDALL_429_MARKER_FILE="$MARKER" HMD_AUTO_CONTINUE_RECORD=0
  printf '%s' "$PAYLOAD" | bash "$STOP_CMD_FILE" >/dev/null 2>&1
)
if marker_exists && [ ! -f "$AGY_PROJ/.planning/QUOTA-STOP.json" ]; then
  ok "HMD_AUTO_CONTINUE_RECORD=0 suppresses QUOTA-STOP.json recording while keeping marker"
else
  bad "HMD_AUTO_CONTINUE_RECORD=0 guard failed"
fi

# 31. Tier 3 prose scan with created_at and 'exhausted your capacity' -> marks and records.
# The prose rides in a FAILED task-notification's <summary> (the one prose carrier that is
# evidence, see PROVENANCE above); it used to be a bare assistant record
# {type:"assistant", created_at, content:"You have exhausted your capacity ..."}, which is
# exactly the shape of the model QUOTING the message and now writes nothing (case 44 below).
# What this case pins is unchanged: the created_at timestamp key, the agy anchor and the
# duration-style reset all work through Tier 3.
reset_marker
rm -rf "$AGY_PROJ/.planning"
AGY_PROSE_TR="$TRANSCRIPTS/agy-prose.jsonl"
AGY_PROSE_BODY="$(printf '<task-notification>\n<task-id>task-agy-prose-31</task-id>\n<status>failed</status>\n<summary>%s</summary>\n<note>A task-notification fires each time this agent stops.</note>' \
  "Agent terminated early due to an API error: You have exhausted your capacity on this model. Resets in 2h44m.")"
jq -nc --arg c "$AGY_PROSE_BODY" --arg ts "$PROSE_FRESH_TS" \
  '{type:"queue-operation", operation:"enqueue", created_at:$ts, content:$c}' > "$AGY_PROSE_TR"
PAYLOAD=$(jq -cn --arg tp "$AGY_PROSE_TR" '{hook_event_name:"Stop", session_id:"sess-prose-31", transcript_path:$tp}')
(
  cd "$SANDBOX" || exit 1
  export HEIMDALL_HOME="$AGY_HOME" CLAUDE_PLUGIN_ROOT="$PLUGIN" CLAUDE_PROJECT_DIR="$AGY_PROJ" HEIMDALL_429_MARKER_FILE="$MARKER"
  printf '%s' "$PAYLOAD" | bash "$STOP_CMD_FILE" >/dev/null 2>&1
)
if marker_exists && [ "$(marker_reason)" = "stop-prose-transcript-429" ] \
   && [ -f "$AGY_PROJ/.planning/QUOTA-STOP.json" ]; then
  ok "Tier 3 prose scan supports created_at + 'exhausted your capacity' and records QUOTA-STOP.json"
else
  bad "Tier 3 agy prose failed — reason=$(marker_reason) state_exists=$([ -f "$AGY_PROJ/.planning/QUOTA-STOP.json" ] && echo yes || echo no)"
fi

# 32. SubagentStop with fresh 429 invokes HMD_WATCHDOG_BIN stop-hook --repo <repo> with original stdin
reset_marker
FAKE_WD="$SANDBOX/fake-watchdog.sh"
WD_ARGS="$SANDBOX/wd-args.txt"
WD_STDIN="$SANDBOX/wd-stdin.json"
rm -f "$WD_ARGS" "$WD_STDIN"
cat > "$FAKE_WD" <<WDEOF
#!/usr/bin/env bash
printf '%s\n' "\$*" > "$WD_ARGS"
cat > "$WD_STDIN"
exit 0
WDEOF
chmod +x "$FAKE_WD"
PAYLOAD=$(jq -cn --arg tp "$FRESH_429_TRANSCRIPT" '{hook_event_name:"SubagentStop", agent_transcript_path:$tp, last_assistant_message:"DONE"}')
(
  cd "$SANDBOX" || exit 1
  export HEIMDALL_HOME="$AGY_HOME" CLAUDE_PLUGIN_ROOT="$PLUGIN" CLAUDE_PROJECT_DIR="$AGY_PROJ" HEIMDALL_429_MARKER_FILE="$MARKER" HMD_WATCHDOG_BIN="$FAKE_WD"
  printf '%s' "$PAYLOAD" | bash "$SUBAGENTSTOP_CMD_FILE" >/dev/null 2>&1
)
if marker_exists && [ -f "$WD_ARGS" ] && grep -q "^stop-hook --repo " "$WD_ARGS" \
   && [ "$(jq -r '.agent_transcript_path' "$WD_STDIN" 2>/dev/null)" = "$FRESH_429_TRANSCRIPT" ]; then
  ok "SubagentStop invokes HMD_WATCHDOG_BIN stop-hook with original stdin payload"
else
  bad "SubagentStop watchdog invocation failed — args=$(cat "$WD_ARGS" 2>/dev/null) stdin=$(cat "$WD_STDIN" 2>/dev/null)"
fi

# 33. Stale agy created_at ERROR_MESSAGE -> no marker, no QUOTA-STOP.json
reset_marker
rm -rf "$AGY_PROJ/.planning"
AGY_STALE_TR="$TRANSCRIPTS/agy-stale.jsonl"
jq -nc --arg ts "$STALE_429_TS" \
  '{type:"ERROR_MESSAGE", created_at:$ts, error:"RESOURCE_EXHAUSTED (code 429): Individual quota reached. Resets in 2h44m."}' > "$AGY_STALE_TR"
PAYLOAD=$(jq -cn --arg tp "$AGY_STALE_TR" '{hookEventName:"Stop", conversationId:"conv-agy-33", transcriptPath:$tp}')
(
  cd "$SANDBOX" || exit 1
  export HEIMDALL_HOME="$AGY_HOME" CLAUDE_PLUGIN_ROOT="$PLUGIN" CLAUDE_PROJECT_DIR="$AGY_PROJ" HEIMDALL_429_MARKER_FILE="$MARKER"
  printf '%s' "$PAYLOAD" | bash "$STOP_CMD_FILE" >/dev/null 2>&1
)
if ! marker_exists && [ ! -f "$AGY_PROJ/.planning/QUOTA-STOP.json" ]; then
  ok "stale agy created_at ERROR_MESSAGE writes no marker and no QUOTA-STOP.json"
else
  bad "stale agy ERROR_MESSAGE leaked — marker=$(marker_exists && echo yes || echo no)"
fi

# --- 34-51: PROVENANCE -- the record a limit message sits in decides whether it is a limit ---
# See the PROVENANCE block in this file's header for the 2026-12-03 incident.
PROV_HOME="$SANDBOX/prov-home"
mkdir -p "$PROV_HOME"
PROV_TS=$(iso_ts_offset -10)
PROV_STATE="$AGY_PROJ/.planning/QUOTA-STOP.json"
# The very strings test/quota-resume.test.sh, test/heimdall-quota-advisor.test.sh and
# test/agy-quota-continue.test.sh carry as fixtures -- what a session that merely READS them sees.
LIMIT_MSG_BADTZ="You've hit your session limit · resets 5:40pm (Not/ARealZone)"
LIMIT_MSG_REAL="You've hit your session limit · resets 5:40pm (Asia/Calcutta)"
LIMIT_MSG_AGY="You have exhausted your capacity on this model. Resets in 2h44m."

prov_run_stop() {
  # $1 = transcript. The Stop wrapper over a git-initialised sandbox repo, auto-record ON, a
  # HEIMDALL_HOME with no rate-limits.json (so the rate-limits fallback cannot record for it).
  local payload
  payload=$(jq -cn --arg tp "$1" '{hook_event_name:"Stop", session_id:"sess-provenance", transcript_path:$tp}')
  (
    cd "$SANDBOX" || exit 1
    export HEIMDALL_HOME="$PROV_HOME" CLAUDE_PLUGIN_ROOT="$PLUGIN" CLAUDE_PROJECT_DIR="$AGY_PROJ" HEIMDALL_429_MARKER_FILE="$MARKER"
    printf '%s' "$payload" | bash "$STOP_CMD_FILE" >/dev/null 2>&1
  )
}

prov_notification() {
  # $1 = status, $2 = summary, $3 = result -- the task-notification envelope as real transcripts carry it.
  printf '<task-notification>\n<task-id>task-prov</task-id>\n<tool-use-id>toolu_01FixtureToolUseId00</tool-use-id>\n<output-file>%s/task-prov.output</output-file>\n<status>%s</status>\n<summary>%s</summary>\n<result>%s</result>\n<note>A task-notification fires each time this agent stops.</note>' \
    "$TRANSCRIPTS" "$1" "$2" "$3"
}

prov_fixture() {
  # $1 = record shape. Prints ONE transcript JSONL line holding a FRESH, well-formed limit message
  # (anchor AND reset clause), so the text classifier alone cannot tell it from the real thing --
  # only the record it sits in can.
  local notif
  case "$1" in
    user-bash-incident-replay)
      jq -nc --arg ts "$PROV_TS" --arg fx "$LIMIT_MSG_BADTZ" '{
        parentUuid:"00000000-0000-4000-8000-0000000000a1", isSidechain:false, type:"user",
        message:{role:"user", content:[{tool_use_id:"toolu_prov_replay", type:"tool_result", content:"LINT-OK", is_error:false}]},
        uuid:"00000000-0000-4000-8000-0000000000a2", timestamp:$ts,
        toolUseResult:{stdout:"LINT-OK", stderr:"", interrupted:false, isImage:false, noOutputExpected:false,
          bashEditDiff:{files:[{filePath:"test/quota-resume.test.sh", hunks:[{lines:["+  MSG=\"\($fx)\""]}]}]}}}' ;;
    user-tool-result-cat)
      jq -nc --arg ts "$PROV_TS" --arg t "test/quota-resume.test.sh:242:  MSG=\"$LIMIT_MSG_REAL\"" '{
        type:"user", timestamp:$ts,
        message:{role:"user", content:[{tool_use_id:"toolu_prov_cat", type:"tool_result", content:$t, is_error:false}]},
        toolUseResult:{stdout:$t, stderr:"", interrupted:false}}' ;;
    user-read-file-result)
      jq -nc --arg ts "$PROV_TS" --arg t "   242  MSG=\"$LIMIT_MSG_REAL\"" '{
        type:"user", timestamp:$ts,
        message:{role:"user", content:[{tool_use_id:"toolu_prov_read", type:"tool_result", content:$t}]},
        toolUseResult:{type:"text", file:{filePath:"test/quota-resume.test.sh", content:$t, numLines:1, startLine:242, totalLines:900}}}' ;;
    user-typed-text)
      jq -nc --arg ts "$PROV_TS" --arg t "the hook flagged this, is it real? $LIMIT_MSG_REAL" \
        '{type:"user", timestamp:$ts, message:{role:"user", content:$t}}' ;;
    assistant-prose)
      jq -nc --arg ts "$PROV_TS" --arg t "The fixture on line 242 reads: $LIMIT_MSG_REAL" \
        '{type:"assistant", timestamp:$ts, message:{model:"claude-sonnet-5-5", role:"assistant", type:"message", content:[{type:"text", text:$t}]}}' ;;
    assistant-tool-use-write)
      jq -nc --arg ts "$PROV_TS" --arg t "MSG=\"$LIMIT_MSG_REAL\"" \
        '{type:"assistant", timestamp:$ts, message:{model:"claude-sonnet-5-5", role:"assistant", type:"message", content:[{type:"tool_use", id:"toolu_prov_write", name:"Write", input:{file_path:"/tmp/fixture.sh", content:$t}}]}}' ;;
    attachment-hook-stdout)
      jq -nc --arg ts "$PROV_TS" --arg t "$LIMIT_MSG_REAL" \
        '{type:"attachment", timestamp:$ts, attachment:{type:"hook_success", hookName:"Stop", stdout:$t, stderr:""}}' ;;
    queue-op-user-typed)
      jq -nc --arg ts "$PROV_TS" --arg t "while you work, does this look real? $LIMIT_MSG_REAL" \
        '{type:"queue-operation", operation:"enqueue", timestamp:$ts, sessionId:"sess-provenance", content:$t}' ;;
    queue-op-completed-result)
      notif="$(prov_notification completed 'Agent "fixture-reader" finished' "Found at test/quota-resume.test.sh:242: $LIMIT_MSG_REAL")"
      jq -nc --arg ts "$PROV_TS" --arg c "$notif" \
        '{type:"queue-operation", operation:"enqueue", timestamp:$ts, sessionId:"sess-provenance", content:$c}' ;;
    queue-op-failed-phrase-outside-summary)
      notif="$(prov_notification failed 'Agent "fixture-reader" failed: tool crashed' "partial output: $LIMIT_MSG_REAL")"
      jq -nc --arg ts "$PROV_TS" --arg c "$notif" \
        '{type:"queue-operation", operation:"enqueue", timestamp:$ts, sessionId:"sess-provenance", content:$c}' ;;
    agy-assistant-prose)
      jq -nc --arg ts "$PROV_TS" --arg t "$LIMIT_MSG_AGY" \
        '{type:"assistant", created_at:$ts, content:$t}' ;;
  esac
}

prov_genuine_api_error() {
  # A GENUINE Claude Code usage-limit stop, shape for shape as measured in real transcripts
  # (CLI 2.1.x): a synthetic assistant record flagged isApiErrorMessage, the text in
  # message.content[] -- `message` is an OBJECT, not the bare string older fixtures used.
  jq -nc --arg ts "$PROV_TS" --arg txt "$LIMIT_MSG_REAL" '{
    parentUuid:"00000000-0000-4000-8000-0000000000b1", isSidechain:false, type:"assistant",
    uuid:"00000000-0000-4000-8000-0000000000b2", timestamp:$ts,
    message:{id:"00000000-0000-4000-8000-0000000000b3", model:"<synthetic>", role:"assistant",
             stop_reason:"stop_sequence", type:"message", content:[{type:"text", text:$txt}]},
    requestId:"req_test_provenance_real_shape", apiError:"usage_limit_reached",
    quotaLimits:{status:"rejected", rateLimitType:"five_hour", resetsAt:1793085000},
    error:"rate_limit", isApiErrorMessage:true, apiErrorStatus:429,
    sessionId:"sess-provenance", version:"2.1.310"}'
}

# 34-44: every non-genuine shape, fixture proven to be a faithful trap first.
PROV_N=34
for SHAPE in user-bash-incident-replay user-tool-result-cat user-read-file-result user-typed-text \
             assistant-prose assistant-tool-use-write attachment-hook-stdout queue-op-user-typed \
             queue-op-completed-result queue-op-failed-phrase-outside-summary agy-assistant-prose; do
  PROV_TR="$TRANSCRIPTS/prov-$SHAPE.jsonl"
  prov_fixture "$SHAPE" > "$PROV_TR"
  # The trap must be ARMED: the text classifier alone calls this very line a quota stop. If it
  # did not, "writes nothing" below would pass vacuously on a malformed fixture.
  if ! python3 "$QUOTA_STOP_SRC" classify < "$PROV_TR" >/dev/null 2>&1; then
    bad "$PROV_N. $SHAPE fixture is not a faithful trap (the text classifier does not call it a quota stop)"
    PROV_N=$((PROV_N + 1))
    continue
  fi
  reset_marker; rm -rf "$AGY_PROJ/.planning"
  prov_run_stop "$PROV_TR"
  if marker_exists || [ -f "$PROV_STATE" ]; then
    bad "$PROV_N. $SHAPE bearing a fresh limit message was treated as a quota stop -- marker=$(marker_exists && echo "yes($(marker_reason))" || echo no) state=$(jq -c '{status,reset_tz}' "$PROV_STATE" 2>/dev/null || echo none)"
  else
    ok "$PROV_N. $SHAPE bearing a fresh limit message writes no marker and no QUOTA-STOP.json"
  fi
  PROV_N=$((PROV_N + 1))
done

# 45. GENUINE API-error record, real shape (noise line first) -> marks via Tier 1 AND records the
# stop with the reset parsed from message.content[] -- the genuine reset (Asia/Calcutta), not the
# noise line's (Not/ARealZone).
reset_marker; rm -rf "$AGY_PROJ/.planning"
PROV_TR="$TRANSCRIPTS/prov-genuine-api-error.jsonl"
{ prov_fixture user-bash-incident-replay; prov_genuine_api_error; } > "$PROV_TR"
prov_run_stop "$PROV_TR"
if marker_exists && [ "$(marker_reason)" = "stop-transcript-429" ] && [ -f "$PROV_STATE" ] \
   && [ "$(jq -r '.status' "$PROV_STATE")" = "waiting" ] \
   && [ "$(jq -r '.reset_local' "$PROV_STATE")" = "5:40pm" ] \
   && [ "$(jq -r '.reset_tz' "$PROV_STATE")" = "Asia/Calcutta" ] \
   && [ "$(jq -r '.session_id' "$PROV_STATE")" = "sess-provenance" ]; then
  ok "45. genuine API-error record (real shape, text in message.content[]) marks AND records QUOTA-STOP.json with its reset"
else
  bad "45. genuine API-error record did not produce a complete stop -- marker=$(marker_exists && echo "yes($(marker_reason))" || echo no) state=$(jq -c '{status,reset_local,reset_tz,session_id}' "$PROV_STATE" 2>/dev/null || echo none)"
fi

# 46. GENUINE failed task-notification -> marks via Tier 3 AND records the <summary> text, never
# the raw JSONL line (the incident's raw_text was a transcript line).
reset_marker; rm -rf "$AGY_PROJ/.planning"
PROV_TR="$TRANSCRIPTS/prov-genuine-notification.jsonl"
write_prose_transcript "$PROV_TR" "$PROV_TS" "$FRESH_PROSE_429_SUMMARY" "task-prov-genuine"
prov_run_stop "$PROV_TR"
if marker_exists && [ "$(marker_reason)" = "stop-prose-transcript-429" ] && [ -f "$PROV_STATE" ] \
   && [ "$(jq -r '.reset_local' "$PROV_STATE")" = "2pm" ] \
   && [ "$(jq -r '.raw_text' "$PROV_STATE")" = "$FRESH_PROSE_429_SUMMARY" ]; then
  ok "46. genuine failed task-notification marks via Tier 3 and records its <summary> text as raw_text"
else
  bad "46. genuine failed task-notification: marker=$(marker_exists && echo "yes($(marker_reason))" || echo no) raw_text=$(jq -r '.raw_text // "none"' "$PROV_STATE" 2>/dev/null | cut -c1-80)"
fi

# 47. 25 spurious fresh lines AFTER the genuine notification (more than Tier 3's 20-line candidate
# window) cannot crowd it out: it still marks, from the genuine summary.
reset_marker; rm -rf "$AGY_PROJ/.planning"
PROV_TR="$TRANSCRIPTS/prov-crowd-out.jsonl"
write_prose_transcript "$PROV_TR" "$PROV_TS" "$FRESH_PROSE_429_SUMMARY" "task-prov-crowd"
for _i in $(seq 1 25); do prov_fixture user-tool-result-cat >> "$PROV_TR"; done
prov_run_stop "$PROV_TR"
if marker_exists && [ "$(marker_reason)" = "stop-prose-transcript-429" ] && [ -f "$PROV_STATE" ] \
   && [ "$(jq -r '.raw_text' "$PROV_STATE")" = "$FRESH_PROSE_429_SUMMARY" ]; then
  ok "47. genuine notification followed by 25 spurious limit-bearing lines still marks, from the genuine summary"
else
  bad "47. spurious lines crowded the genuine notification out of Tier 3 -- marker=$(marker_exists && echo "yes($(marker_reason))" || echo no) raw_text=$(jq -r '.raw_text // "none"' "$PROV_STATE" 2>/dev/null | cut -c1-80)"
fi

# 48-51. the shared matcher's record-provenance contract, direct.
OUT="$(prov_genuine_api_error | python3 "$QUOTA_STOP_SRC" transcript-record 2>/dev/null)"; RC=$?
if [ "$RC" -eq 0 ] && printf '%s' "$OUT" | jq -e --arg m "$LIMIT_MSG_REAL" '.genuine == true and .source == "api-error" and .class == "quota" and .text == $m' >/dev/null 2>&1; then
  ok "48. transcript-record: a genuine API-error record -> exit 0, source api-error, the message text extracted"
else
  bad "48. transcript-record on a genuine API-error record: rc=$RC out=$OUT"
fi
OUT="$(head -n 1 "$FRESH_PROSE_429_TRANSCRIPT" | python3 "$QUOTA_STOP_SRC" transcript-record 2>/dev/null)"; RC=$?
if [ "$RC" -eq 0 ] && printf '%s' "$OUT" | jq -e --arg m "$FRESH_PROSE_429_SUMMARY" '.genuine == true and .source == "task-notification" and .class == "quota" and .text == $m' >/dev/null 2>&1; then
  ok "49. transcript-record: a failed task-notification -> exit 0, source task-notification, exactly its <summary> text"
else
  bad "49. transcript-record on a failed task-notification: rc=$RC out=$OUT"
fi
OUT="$(prov_fixture user-bash-incident-replay | python3 "$QUOTA_STOP_SRC" transcript-record 2>/dev/null)"; RC=$?
if [ "$RC" -eq 1 ] && printf '%s' "$OUT" | jq -e '.genuine == false and .class == "unknown" and .text == ""' >/dev/null 2>&1; then
  ok "50. transcript-record: the incident's user tool_result record -> exit 1, genuine=false, no text"
else
  bad "50. transcript-record on the incident's user tool_result record: rc=$RC out=$OUT"
fi
OUT="$(printf '%s' "not json {{{ $LIMIT_MSG_REAL" | python3 "$QUOTA_STOP_SRC" transcript-record 2>/dev/null)"; RC=$?
if [ "$RC" -eq 1 ] && printf '%s' "$OUT" | jq -e '.genuine == false and .class == "unknown"' >/dev/null 2>&1; then
  ok "51. transcript-record: non-JSON text carrying a limit message -> exit 1, genuine=false (text alone is never a record)"
else
  bad "51. transcript-record on non-JSON input: rc=$RC out=$OUT"
fi

# 52-58. Tier 1 reads RECORDS and a recovered error is no stop. PROV_TS is refreshed: the cases above are minutes old.
T1_NOW="$(python3 -c 'import time; print(int(time.time()))')"
T1_TS=$(iso_ts_offset -10)
T1_TS_LATER=$(iso_ts_offset -5)
PROV_TS="$T1_TS"

t1_run_stop() {
  # $1 = transcript, $2 = claude|agy payload style, $3 = HEIMDALL_HOME (default: the provenance home, no rate-limits.json),
  # $4 = HMD_BACKEND (default: unset, so the hook detects the backend itself).
  local payload
  case "$2" in
    agy) payload=$(jq -cn --arg tp "$1" '{hookEventName:"Stop", conversationId:"conv-t1", transcriptPath:$tp}') ;;
    *)   payload=$(jq -cn --arg tp "$1" '{hook_event_name:"Stop", session_id:"sess-t1", transcript_path:$tp}') ;;
  esac
  (
    cd "$SANDBOX" || exit 1
    export HEIMDALL_HOME="${3:-$PROV_HOME}" CLAUDE_PLUGIN_ROOT="$PLUGIN" CLAUDE_PROJECT_DIR="$AGY_PROJ" HEIMDALL_429_MARKER_FILE="$MARKER" HEIMDALL_QUOTA_NOW_EPOCH="$T1_NOW"
    [ -n "${4:-}" ] && export HMD_BACKEND="$4"
    printf '%s' "$payload" | bash "$STOP_CMD_FILE" >/dev/null 2>&1
  )
}
t1_outcome() {
  local m=no s=no
  marker_exists && m=yes
  [ -f "$PROV_STATE" ] && s=yes
  echo "marker=$m state=$s"
}
t1_turn() { # <ts> [agent] [model]: an assistant turn ([model] "" = none); [agent] makes it an inline subagent's (sidechain) turn
  jq -nc --arg ts "$1" --arg a "${2:-}" --arg m "${3-claude-sonnet-5-5}" \
    '{type:"assistant", timestamp:$ts, isSidechain:($a != ""), message:({role:"assistant", type:"message", content:[{type:"text", text:"carrying on"}]} + (if $m != "" then {model:$m} else {} end))} + (if $a != "" then {agentId:$a} else {} end)'
}
t1_agy_err() { # <ts>: an agy ERROR_MESSAGE step carrying a genuine quota error
  jq -nc --arg ts "$1" '{step_index:1, source:"SYSTEM", type:"ERROR_MESSAGE", status:"DONE", created_at:$ts, error:"RESOURCE_EXHAUSTED (code 429): Individual quota reached. Resets in 2h44m."}'
}
t1_agy_plan() { # <ts>: an agy PLANNER_RESPONSE step (the model answered)
  jq -nc --arg ts "$1" '{step_index:2, source:"MODEL", type:"PLANNER_RESPONSE", status:"DONE", created_at:$ts, content:"carrying on"}'
}

# 52. Claude: a 429 followed by a real turn of the same thread is recovered; falsifiers leave it a stop.
for VARIANT in recovered other-thread synthetic no-model; do
  case "$VARIANT" in
    recovered)    LATER="$(t1_turn "$T1_TS_LATER")";                  WANT="marker=no state=no" ;;
    other-thread) LATER="$(t1_turn "$T1_TS_LATER" agent-other)";      WANT="marker=yes state=yes" ;;
    synthetic)    LATER="$(t1_turn "$T1_TS_LATER" "" "<synthetic>")"; WANT="marker=yes state=yes" ;;
    no-model)     LATER="$(t1_turn "$T1_TS_LATER" "" "")";            WANT="marker=yes state=yes" ;;
  esac
  reset_marker; rm -rf "$AGY_PROJ/.planning"
  T1_TR="$TRANSCRIPTS/t1-claude-$VARIANT.jsonl"
  { prov_genuine_api_error; printf '%s\n' "$LATER"; } > "$T1_TR"
  t1_run_stop "$T1_TR" claude
  GOT="$(t1_outcome)"
  if [ "$GOT" = "$WANT" ]; then
    ok "52. a Claude 429 followed by a '$VARIANT' assistant record -> $WANT"
  else
    bad "52. a Claude 429 followed by a '$VARIANT' assistant record: wanted '$WANT', got '$GOT'"
  fi
done

# 52. Tier 3a: the older message-only API-error shape (no structural triple) is still a stop, under the same recovery rule.
T1_TEXT_ONLY="$(jq -nc --arg ts "$T1_TS" --arg x "$LIMIT_MSG_REAL" '{type:"assistant", timestamp:$ts, isApiErrorMessage:true, message:{role:"assistant", content:[{type:"text", text:$x}]}}')"
reset_marker; rm -rf "$AGY_PROJ/.planning"
T1_TR="$TRANSCRIPTS/t1-text-only.jsonl"
printf '%s\n' "$T1_TEXT_ONLY" > "$T1_TR"
t1_run_stop "$T1_TR" claude
GOT="$(t1_outcome)"
if [ "$GOT" = "marker=yes state=yes" ] && [ "$(marker_reason)" = "stop-prose-transcript-429" ]; then
  ok "52. a message-only API-error record (no structural triple) still marks, through Tier 3a (reason stop-prose-transcript-429)"
else
  bad "52. message-only API-error record: wanted marker+state via the -prose tier, got '$GOT' reason=$(marker_reason)"
fi
reset_marker; rm -rf "$AGY_PROJ/.planning"
T1_TR="$TRANSCRIPTS/t1-text-only-recovered.jsonl"
{ printf '%s\n' "$T1_TEXT_ONLY"; t1_turn "$T1_TS_LATER"; } > "$T1_TR"
t1_run_stop "$T1_TR" claude
GOT="$(t1_outcome)"
[ "$GOT" = "marker=no state=no" ] \
  && ok "52. a message-only API-error record followed by a real turn of the same thread is recovered (Tier 3a honours the rule too)" \
  || bad "52. recovered message-only API-error record still marked: '$GOT'"

# 53. agy: [ERROR_MESSAGE, PLANNER_RESPONSE] is recovered; [PLANNER_RESPONSE, ERROR_MESSAGE] is a stop and records its reset.
reset_marker; rm -rf "$AGY_PROJ/.planning"
T1_TR="$TRANSCRIPTS/t1-agy-recovered.jsonl"
{ t1_agy_err "$T1_TS"; t1_agy_plan "$T1_TS_LATER"; } > "$T1_TR"
t1_run_stop "$T1_TR" agy
GOT="$(t1_outcome)"
[ "$GOT" = "marker=no state=no" ] \
  && ok "53. agy ERROR_MESSAGE followed by a PLANNER_RESPONSE (the model answered) -> no marker, no QUOTA-STOP.json" \
  || bad "53. agy recovered error still treated as a stop: '$GOT'"
reset_marker; rm -rf "$AGY_PROJ/.planning"
T1_TR="$TRANSCRIPTS/t1-agy-stop.jsonl"
{ t1_agy_plan "$T1_TS"; t1_agy_err "$T1_TS_LATER"; } > "$T1_TR"
t1_run_stop "$T1_TR" agy
GOT="$(t1_outcome)"
[ "$GOT" = "marker=yes state=yes" ] && [ "$(jq -r '.reset_local' "$PROV_STATE" 2>/dev/null)" = "in 2h44m" ] \
  && ok "53. agy PLANNER_RESPONSE then ERROR_MESSAGE -> marks and records the reset (in 2h44m)" \
  || bad "53. agy ERROR_MESSAGE as the last step: '$GOT' reset_local=$(jq -r '.reset_local' "$PROV_STATE" 2>/dev/null)"

# 54. A record that is not a stop carrier writes nothing, however limit-shaped its error. The OLD Tier 1 marked every one of
# these: a string `error` matching 429/quota text, a bare statusCode 429, an error object on any record type.
for SHAPE in generic-string-error generic-status-code generic-error-object untyped-string-error; do
  case "$SHAPE" in
    generic-string-error) LINE="$(jq -nc --arg ts "$T1_TS" '{type:"GENERIC", source:"MODEL", status:"ERROR", created_at:$ts, error:"fetch https://example.com/api failed: HTTP 429 Too Many Requests (quota reached)"}')" ;;
    generic-status-code)  LINE="$(jq -nc --arg ts "$T1_TS" '{type:"GENERIC", source:"MODEL", status:"DONE", created_at:$ts, statusCode:429, content:"a website answered 429"}')" ;;
    generic-error-object) LINE="$(jq -nc --arg ts "$T1_TS" '{type:"GENERIC", source:"MODEL", status:"ERROR", created_at:$ts, error:{code:429, status:"RESOURCE_EXHAUSTED", message:"the site you fetched rate limits you"}}')" ;;
    untyped-string-error) LINE="$(jq -nc --arg ts "$T1_TS" '{created_at:$ts, error:"RESOURCE_EXHAUSTED: Individual quota reached"}')" ;;
  esac
  reset_marker; rm -rf "$AGY_PROJ/.planning"
  T1_TR="$TRANSCRIPTS/t1-noncarrier-$SHAPE.jsonl"
  printf '%s\n' "$LINE" > "$T1_TR"
  t1_run_stop "$T1_TR" agy
  GOT="$(t1_outcome)"
  [ "$GOT" = "marker=no state=no" ] \
    && ok "54. a $SHAPE record writes no marker and no QUOTA-STOP.json" \
    || bad "54. a $SHAPE record was treated as a quota stop: '$GOT'"
done

# 55-58. rate-limits.json ENRICHES a genuine stop (its text carried no reset clause) of its OWN backend; it never creates one.
t1_rl_home() { # <dir> <extra-json>: HEIMDALL_HOME holding the account snapshot (99.8% used, resets in 1800s) plus extra top-level members
  mkdir -p "$1"
  jq -n --argjson ra "$((T1_NOW + 1800))" --argjson obs "$T1_NOW" --argjson x "$2" \
    '{observed_at:$obs, five_hour:{used_percentage:99.8, resets_at:$ra}} + $x' > "$1/rate-limits.json"
}
T1_ENRICH_N=0
t1_enrich() { # <label> <claude|agy> <transcript-line> <stamp-json> <wanted-outcome> [wanted-reset-epoch]
  local home tr got
  T1_ENRICH_N=$((T1_ENRICH_N + 1))
  home="$SANDBOX/t1-home-$T1_ENRICH_N"
  tr="$TRANSCRIPTS/t1-enrich-$T1_ENRICH_N.jsonl"
  t1_rl_home "$home" "$4"
  printf '%s\n' "$3" > "$tr"
  reset_marker; rm -rf "$AGY_PROJ/.planning"
  t1_run_stop "$tr" "$2" "$home" "${T1_BACKEND_ENV:-}"
  got="$(t1_outcome)"
  if [ "$got" = "$5" ] && { [ -z "${6:-}" ] || [ "$(jq -r '.reset_epoch' "$PROV_STATE" 2>/dev/null)" = "$6" ]; }; then
    ok "$1 -> $5${6:+ (reset taken from the snapshot)}"
  else
    bad "$1: wanted '$5'${6:+ reset $6}, got '$got' reset=$(jq -r '.reset_epoch // "none"' "$PROV_STATE" 2>/dev/null)"
  fi
}
T1_BARE_429="$(jq -nc --arg ts "$T1_TS" '{type:"assistant", isApiErrorMessage:true, error:"rate_limit", apiErrorStatus:429, timestamp:$ts}')"
T1_OBJ_429="$(jq -nc --arg ts "$T1_TS" '{created_at:$ts, error:{code:429, status:"RESOURCE_EXHAUSTED", message:"quota exceeded"}}')"
T1_RESET=$((T1_NOW + 1800))
t1_enrich "55. Claude 429 with no reset text + an UNSTAMPED snapshot (the statusline's own shape)" claude "$T1_BARE_429" '{}' "marker=yes state=yes" "$T1_RESET"
t1_enrich "55. Claude 429 with no reset text + a snapshot stamped claude" claude "$T1_BARE_429" '{"source":"claude"}' "marker=yes state=yes" "$T1_RESET"
t1_enrich "56. FALSIFIER: Claude 429 with no reset text + a snapshot stamped agy is another backend's" claude "$T1_BARE_429" '{"source":"agy"}' "marker=yes state=no"
t1_enrich "56. FALSIFIER: agy 429 with no reset text + an UNSTAMPED snapshot (that is the Claude account's)" agy "$T1_OBJ_429" '{}' "marker=yes state=no"
t1_enrich "57. agy 429 with no reset text + a snapshot stamped agy" agy "$T1_OBJ_429" '{"source":"agy"}' "marker=yes state=yes" "$T1_RESET"
t1_enrich "57. FALSIFIER: agy 429 with no reset text + a snapshot stamped claude" agy "$T1_OBJ_429" '{"source":"claude"}' "marker=yes state=no"
t1_enrich "57. FALSIFIER: agy 429 + stamps that disagree (every source/backend member must name agy)" agy "$T1_OBJ_429" '{"source":"agy","backend":"claude"}' "marker=yes state=no"
# 58. No genuine stop (a quoting record only) + an exhausted snapshot: nothing to enrich, and the file alone never creates one.
t1_enrich "58. an exhausted snapshot over a transcript with NO stop record (quoting only) creates neither marker nor state" claude "$(prov_fixture assistant-prose)" '{}' "marker=no state=no"
t1_enrich "58. an exhausted agy-stamped snapshot over an agy transcript with NO stop record creates neither marker nor state" agy "$(t1_agy_plan "$T1_TS")" '{"source":"agy"}' "marker=no state=no"
# 55/56 again under the label an hmd session really exports: HMD_BACKEND=claude-code is the Claude backend, not a foreign one.
T1_BACKEND_ENV=claude-code
t1_enrich "55. HMD_BACKEND=claude-code (the product's own name for the Claude backend) + Claude 429 with no reset text + an UNSTAMPED snapshot" claude "$T1_BARE_429" '{}' "marker=yes state=yes" "$T1_RESET"
t1_enrich "56. FALSIFIER: HMD_BACKEND=claude-code + a snapshot stamped agy" claude "$T1_BARE_429" '{"source":"agy"}' "marker=yes state=no"
T1_BACKEND_ENV=

echo "--------------------------------------------------------------------"
echo ""
echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
