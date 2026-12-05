#!/usr/bin/env bash
# heimdall-429-detect.sh -- mechanical HTTP-429/rate-limit detector wired to
# SubagentStop and Stop, closing the gap documented in
# docs/analysis/2026-08-29-fallback-did-not-fire-rootcause.md and
# .planning/skills/subagent-stop-delivery-scope.md: an in-process Agent-tool
# spawn's 429 reaches the ORCHESTRATOR only as a task-notification, never a
# hook, so nothing ever called bin/heimdall-429-mark's reactive marker for
# that path. Every fix upstream of this (PHASE 1-4 in
# bin/heimdall-session-usage, bin/heimdall-fallback's PHASE-4 read) already
# existed and already worked; only the WRITE side was missing. This file is
# the write side.
#
# THE SIGNAL, CONFIRMED BEFORE WRITING A LINE HERE (task brief
# brief-1788288873-84149's own Step 1 instruction -- do not build on an
# unconfirmed field). SubagentStop's and Stop's TOP-LEVEL payload fields
# carry no stop-reason/error-type/failure field of any kind -- confirmed
# against the official hooks reference (bin/heimdall-metric-hook's own
# header) and independently against this repo's 2026-08-25 hook-delivery
# spike (docs/analysis/2026-08-25-hook-delivery-spike.md Finding 2's
# "important caveat": last_assistant_message/stop_hook_active look IDENTICAL
# for a killed vs. a clean subagent -- presence of the hook is not evidence
# of success, absence of an error field is not evidence of failure). The one
# field that DOES carry evidence is a TRANSCRIPT PATH --
# agent_transcript_path (SubagentStop) or transcript_path (Stop) -- and
# Claude Code itself writes a stable, structural JSONL record into that
# transcript whenever a model call fails:
#   {"isApiErrorMessage":true,"error":"rate_limit","apiErrorStatus":429,...}
# proven real and abundant by direct corpus measurement, twice
# independently: docs/analysis/2026-08-25-transcript-529-detection.md (52
# real rate_limit/429 records out of 72 total API-error records, across this
# repo's own ~/.claude/projects/<slug>/*.jsonl), and again freshly here
# (2026-09-02) against this exact session's own transcript: 35+ further
# rate_limit/429 records spanning 2026-08-18 through 2026-09-01. That same
# fresh check also proved WHY this hook must read the SUBAGENT's own
# transcript, never the orchestrator's: the specific incident brief
# brief-1788288873-84149 quotes (request id req_011Ced53KtrwE3RzhyFjkZA7)
# exists in the orchestrator's own transcript ONLY as prose inside a
# task-notification string -- zero matches for that request id among that
# same file's own isApiErrorMessage records. The raw structured record
# lives in the DYING entity's own transcript -- agent_transcript_path /
# transcript_path -- never the parent's.
#
# STRUCTURAL-FIRST, ALWAYS. Tier 2 (sibling task-output files) matches ONLY
# the closed, structural triple (isApiErrorMessage==true AND
# error=="rate_limit" AND apiErrorStatus==429); Tier 1 (primary transcript)
# matches that triple too, through bin/lib/quota_stop.py `transcript-stop`
# (see TIER 1 below), plus the agy shapes that are a stop.
# Never a text/regex match on prose -- the sibling 2026-08-25 investigation
# measured a naive text search producing 162 false positives and zero true
# positives against this exact corpus -- and never any other `error` value:
# server_error/529/502 and oauth_org_not_allowed/403 are deliberately NOT
# rate-limit signals and must never mark (mirrors bin/heimdall-529-scan's own
# deliberate exclusion of rate_limit from ITS classification -- the two
# tools are each other's photographic negative, on purpose).
#
# TIER 1 IS RECORD-BASED AND RECOVERY-AWARE (2026-12-05). It used to jq-match
# any record whose `error` field was a string saying "429", an object with
# code 429, or a `statusCode` of 429, on ANY record type: a failed tool step
# quoting a website's "HTTP 429" could mark a healthy session. `transcript-stop`
# takes only what `transcript-record` takes (Claude Code's own API-error
# record, or an agy ERROR_MESSAGE step / untyped error object whose own text is
# a rate limit) and drops a stop that a LATER real turn of the SAME thread (the
# orchestrator, or one inline subagent) answered: an error the model recovered
# from did not halt the session, and marking it routed working traffic away
# (agy writes a PLANNER_RESPONSE after 67 of 77 ERROR_MESSAGE steps, measured
# 2026-12-05). What it cannot prove -- an older quota_stop.py without the
# subcommand, a crash, an odd answer -- is "no match", and Tier 2/3 still run.
# Tier 3 (Stop path) reads the older message-only API-error shape through the
# same call (`--by-text`, 3a), so a recovered one is no stop there either; its
# per-line scan decides only failed task-notifications.
#
# TIER 3 IS THE ONE EXCEPTION, AND IT IS NOT THAT NAIVE SEARCH. Measured
# 2026-09-06 across seven real subagent-death 429s: none left a structural
# record ANYWHERE (not the subagent's own transcript, not a sibling
# task-output file) -- the only trace was PROSE inside a queue-operation
# task-notification's <summary>, in the ORCHESTRATOR's own Stop-triggered
# transcript (180 accumulated occurrences confirmed via a direct grep
# against a real session jsonl). Tier 3 below (Stop path only) scans for
# that prose, but the decision is never a bash/jq substring match and never
# a verdict on a line's TEXT alone: bin/lib/quota_stop.py `transcript-record`
# first asks WHICH RECORD the line is -- only an isApiErrorMessage assistant
# record or a `status=failed` task-notification (its <summary>, never its
# <result>) can be a stop -- and only then runs the SAME conservative,
# two-signal (anchor phrase AND wall-clock reset clause) classifier every
# other quota-detection tool in this repo already uses, on that record's own
# error text, never a second implementation of it. A bare "hit your ...
# limit" substring alone, or a 529/overload string, still never marks -- see
# the Tier 3 block for the recency and classification gates that make this
# true.
#
# WHERE THE WORDS SIT DECIDES WHETHER IT IS A LIMIT (2026-12-04). Classifying
# raw transcript lines by their text alone mistook READING the limit message
# for HITTING it. On 2026-12-03 a session that merely cat/grep/diffed
# test/quota-resume.test.sh (it holds the message as a fixture) carried those
# words in its own `"type":"user"` tool_result and toolUseResult records, and
# Tier 3 wrote .planning/QUOTA-STOP.json (reset_tz "Not/ARealZone") from one
# of them: a stop that never happened, with auto-continue armed behind it.
# Real transcripts carry the phrase in user tool_results, typed user turns,
# the model's own prose and tool inputs, attachments and hook output (measured
# 2026-12-04 over ~1,900 phrase-bearing records) -- none of those is a stop.
# Tier 3 reads the phrase only out of the two shapes that are, and records
# that record's error text, never the raw line.
#
# RECENCY-BOUNDED, on purpose. A transcript can be long-lived; an old,
# already-recovered-from 429 sitting in history must never re-mark a session
# stopping now for an unrelated reason. Only a record whose own `timestamp`
# falls within HMD_429_DETECT_WINDOW_SECS (default 300s, mirrors
# bin/heimdall-529-scan's DEFAULT_WINDOW_SECS) of THIS hook's firing time
# counts. Age math runs inside jq (`now`, `fromdateiso8601`) or, for Tier 1,
# quota_stop.py (the same wall clock), never the system `date` binary, which
# forked GNU vs. BSD behavior right when this repo needs it to be boring and
# portable.
#
# NEVER REIMPLEMENTS THE MARKER. Calls bin/heimdall-429-mark mark --reason
# ... exactly as it already exists (TTL-bounded, atomic-write, fail-open) --
# read that tool's own header before touching this one.
#
# FAILS OPEN, ALWAYS. Every guard below falls through to a silent `exit 0`
# the moment it cannot PROVE a fresh, genuine rate_limit/429 record exists:
# no jq, no mark binary, no transcript path, an unreadable/missing
# transcript, malformed JSON, a structurally-wrong or stale record. Never
# marks on ambiguous evidence -- a false positive here routes real traffic
# to a local model (see bin/lib/hmd-route-claude's HMD_JUDGMENT=1 pin, which
# this hook must never weaken and does not touch).
#
# /bin/sh HAZARD: hooks run where `echo` can expand escapes -- always
# `printf '%s'` into jq, never `echo` (test/gate-echo-parser-guard.test.sh).
set -uo pipefail

# --- Diagnostic tracing ---------------------------------------------------
# THE OPEN QUESTION this file cannot otherwise answer: does Stop/SubagentStop
# actually fire when a subagent dies to a 429? Every guard below has been
# verified by driving this script directly with a constructed payload --
# none of that proves the MECHANISM runs in a real session. One line per
# invocation, appended below, is the only thing that can distinguish, from
# OUTSIDE this process, the three cases that otherwise look identical: hook
# never invoked (no trace line at all), hook invoked but found nothing (line
# present, outcome=no-match or skipped-<why>), hook invoked and marked (line
# present, outcome=marked).
#
# DEFAULT ON -- a deliberate reversal of the naive opt-in default. This exact
# defect has failed eight times in production, and this repo's own operator
# was told twice it was fixed and was wrong both times, because "the logic is
# correct" was mistaken for "the mechanism runs". An operator who has to
# remember to set a flag BEFORE an unpredictable 429 will, with very high
# probability, still have nothing to look at after failure #9 -- that is the
# exact failure mode an opt-in default reproduces. Disable with
# HMD_429_DETECT_TRACE=0. The write costs one small bounded append per
# Stop/SubagentStop call, guarded exactly like every other guard in this
# file: fails open, never blocks, never throws, and does not depend on jq --
# so it still fires in the exact scenario ("jq unavailable") that is one of
# the specific outcomes this trace exists to distinguish.
#
# BOUNDED, always. HMD_429_DETECT_TRACE_MAX_BYTES (default 256KiB) caps
# growth: once exceeded, the file is trimmed to its own last half before the
# new line lands -- the same bounded-tail philosophy this file already
# applies to transcript reads (HMD_429_DETECT_TRANSCRIPT_TAIL_BYTES above),
# so a long-lived, noisy session can never turn this into unbounded disk
# growth.
#
# NEVER VIA jq -- built with printf alone. Every embedded field is either a
# fixed-vocabulary literal this script writes itself, an integer counter, or
# a value already sanitized through the same `tr 'A-Za-z0-9_-'` transform
# safe_event uses below -- so this needs no generic JSON escaping, and it
# still works when jq itself is the thing missing.
#
# NEVER changes the hook's own exit code or control flow: trace_emit runs
# only via `trap ... EXIT`, strictly AFTER the real detection logic (mark or
# no-mark) has already completed, and its own body always resolves to a
# successful return regardless of what it encounters internally.
_trace_enabled=1
[ "${HMD_429_DETECT_TRACE:-}" = "0" ] && _trace_enabled=0
_trace_file="${HMD_429_DETECT_TRACE_FILE:-${HEIMDALL_HOME:-$HOME/.heimdall}/429-detect-trace.jsonl}"
_trace_had_agent_tp="null"
_trace_had_tp="null"
_trace_tier1_examined=0
_trace_tier2_examined=0
_trace_tier3_examined=0
# OUTCOME VOCABULARY -- every guard below that can exit sets exactly one of
# these before it does (grep this file for _trace_outcome= to audit the
# claim). If a line ever reaches disk with outcome=unknown, a NEW exit path
# exists that forgot to set one -- that is exactly what happened here
# (found 2026-09-07): three transcript-path guards below exited bare, and
# 198 of 225 real trace lines came back outcome=unknown / hook_event_name=""
# as the visible symptom, silently swallowing what were real, meaningful
# Stop/SubagentStop firings (confirmed against the live trace: those lines
# had had_agent_transcript_path=true, had_transcript_path=true, and
# tier1_examined=0 -- i.e. a transcript_path WAS resolved but never passed
# the -f/-r validity check just below).
#   skipped-no-repo-dir           -- --repo/CLAUDE_PROJECT_DIR is not a dir
#   skipped-empty-input           -- stdin was empty
#   skipped-no-jq                 -- jq not on PATH
#   skipped-no-mark-bin           -- bin/heimdall-429-mark missing/not +x
#   skipped-no-transcript-path    -- neither agent_transcript_path nor
#                                     transcript_path resolved non-empty
#   skipped-transcript-not-found  -- resolved path does not exist (-f false)
#   skipped-transcript-unreadable -- resolved path exists but unreadable (-r false)
#   no-match                      -- tier1(/2/3) scanned, no fresh 429 found
#   marked                        -- a fresh 429 was found and mark_bin ran
_trace_outcome="unknown"
_trace_detail=""
# hook_event_name is JSON null (bare/unquoted -- see the printf below) until
# the payload has actually been jq-parsed for it; it becomes a quoted,
# sanitized string only once that parse genuinely ran, so a reader can tell
# "never attempted" (null) apart from "attempted, payload just didn't name
# one" (the literal string "hook" -- see the safe_event fallback below).
# Collapsing both into "" was the other half of the same 2026-09-07 bug.
_trace_event_name="null"

trace_emit() {
  [ "$_trace_enabled" = "1" ] || return 0
  {
    _trace_dir="$(dirname "$_trace_file" 2>/dev/null || true)"
    [ -n "$_trace_dir" ] && mkdir -p "$_trace_dir" 2>/dev/null
    _trace_max_bytes="${HMD_429_DETECT_TRACE_MAX_BYTES:-262144}"
    case "$_trace_max_bytes" in ''|*[!0-9]*) _trace_max_bytes=262144 ;; esac
    if [ -f "$_trace_file" ]; then
      _trace_sz="$(wc -c < "$_trace_file" 2>/dev/null | tr -d ' ')"
      case "$_trace_sz" in ''|*[!0-9]*) _trace_sz=0 ;; esac
      if [ "$_trace_sz" -gt "$_trace_max_bytes" ]; then
        _trace_half=$(( _trace_max_bytes / 2 ))
        tail -c "$_trace_half" "$_trace_file" > "$_trace_file.trim.$$" 2>/dev/null \
          && mv "$_trace_file.trim.$$" "$_trace_file" 2>/dev/null
        rm -f "$_trace_file.trim.$$" 2>/dev/null
      fi
    fi
    _trace_ts="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)"
    printf '{"ts":"%s","hook_event_name":%s,"had_agent_transcript_path":%s,"had_transcript_path":%s,"tier1_examined":%s,"tier2_examined":%s,"tier3_examined":%s,"outcome":"%s","detail":"%s"}\n' \
      "$_trace_ts" "$_trace_event_name" "$_trace_had_agent_tp" "$_trace_had_tp" \
      "$_trace_tier1_examined" "$_trace_tier2_examined" "$_trace_tier3_examined" \
      "$_trace_outcome" "$_trace_detail" >> "$_trace_file" 2>/dev/null
  } 2>/dev/null || true
  return 0
}
trap 'trace_emit' EXIT
# --- end diagnostic tracing header; state updates continue inline below ---

SELF="$0"
if command -v readlink >/dev/null 2>&1; then
  SELF="$(readlink -f "$0" 2>/dev/null || readlink "$0" 2>/dev/null || echo "$0")"
fi
HOOKS_DIR="$(cd "$(dirname "$SELF")" && pwd)"
PLUGIN_DIR="$(cd "$HOOKS_DIR/.." && pwd)"
MARK_BIN="${HMD_429_MARK_BIN:-$PLUGIN_DIR/bin/heimdall-429-mark}"
WATCHDOG_BIN="${HMD_WATCHDOG_BIN:-$PLUGIN_DIR/bin/heimdall-agent-watchdog}"
QUOTA_RESUME_BIN="${HMD_QUOTA_RESUME_BIN:-$PLUGIN_DIR/bin/heimdall-quota-resume}"
QUOTA_STOP_PY="${HMD_QUOTA_STOP_PY:-$PLUGIN_DIR/bin/lib/quota_stop.py}"
PROSE_PY_BIN="$(command -v python3 2>/dev/null || true)"

REPO="${CLAUDE_PROJECT_DIR:-.}"
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO="${2:-$REPO}"; shift 2 ;;
    *) shift ;;
  esac
done
[ -d "$REPO" ] || { _trace_outcome="skipped-no-repo-dir"; exit 0; }

input="$(cat 2>/dev/null || true)"
[ -n "$input" ] || { _trace_outcome="skipped-empty-input"; exit 0; }
command -v jq >/dev/null 2>&1 || { _trace_outcome="skipped-no-jq"; exit 0; }
[ -x "$MARK_BIN" ] || { _trace_outcome="skipped-no-mark-bin"; exit 0; }

_trace_v="$(printf '%s' "$input" | jq -r 'if (.agent_transcript_path // "") != "" then "true" else "false" end' 2>/dev/null || true)"
case "$_trace_v" in true|false) _trace_had_agent_tp="$_trace_v" ;; esac
_trace_v="$(printf '%s' "$input" | jq -r 'if ((.transcript_path // .transcriptPath // "") != "") then "true" else "false" end' 2>/dev/null || true)"
case "$_trace_v" in true|false) _trace_had_tp="$_trace_v" ;; esac

# Parsed here, deliberately BEFORE the transcript_path resolution/validation
# below -- moved 2026-09-07 from immediately before window_secs (its
# original spot) specifically so hook_event_name is captured even when
# what ends this invocation is one of the transcript-path guards further
# down (skipped-no-transcript-path / -not-found / -unreadable). jq is
# already confirmed present above, so nothing here can fail for a reason
# those guards would also need to check.
event_name="$(printf '%s' "$input" | jq -r '.hook_event_name // .hookEventName // empty' 2>/dev/null || true)"
[ -n "$event_name" ] || event_name="hook"
safe_event="$(printf '%s' "$event_name" | tr -c 'A-Za-z0-9_-' '-' | tr '[:upper:]' '[:lower:]')"
[ -n "$safe_event" ] || safe_event="hook"
_trace_event_name="\"$safe_event\""

# Extract session/backend hints and transcript path (Stop/SubagentStop, Claude/agy).
agent_tp="$(printf '%s' "$input" | jq -r '.agent_transcript_path // empty' 2>/dev/null || true)"
transcript_path="$agent_tp"
if [ -z "$transcript_path" ]; then
  transcript_path="$(printf '%s' "$input" | jq -r '.transcript_path // .transcriptPath // empty' 2>/dev/null || true)"
fi
session_id="$(printf '%s' "$input" | jq -r '.session_id // .conversationId // .conversation_id // empty' 2>/dev/null || true)"
has_agy_keys="$(printf '%s' "$input" | jq -r 'if ((.conversationId // .transcriptPath // .hookEventName // "") != "") then "1" else "0" end' 2>/dev/null || echo 0)"
# MEASURED 2026-09-02: SubagentStop does NOT fire when a subagent dies from
# a 429. Three real 429 deaths this session; .planning/metrics.jsonl (written
# by the SubagentStop metric handler) shows ZERO subagentstop rows at any of
# them. So the SubagentStop path above is real but never reached for THIS
# failure mode -- the detector was dead-on-arrival for its own purpose.
#
# The orchestrator's Stop hook DOES fire. RE-CHECKED FRESH (2026-09-05,
# incident req_011CejtBFAa4za5rx5wou8FP), not inherited: the parent transcript
# is NOT universally prose-only -- it also accumulates genuine structural
# isApiErrorMessage records of its OWN direct API calls (this session's own
# parent transcript held 46 of them, spanning 2026-08-18 through the
# present), so the primary scan above already catches a 429 that hits the
# top-level agent directly. What the parent NEVER carries structurally is a
# 429 that killed a Task/Agent-tool SUBAGENT -- that surfaces in the parent
# only as PROSE inside a task-notification string (confirmed again directly
# against req_011CejtBFAa4za5rx5wou8FP: present as a task-notification's
# summary text in the parent, absent from every one of that same file's own
# isApiErrorMessage records). The structural record for THAT death lives
# solely in the dying SUBAGENT's own transcript, which Claude Code persists
# at a location derivable with CERTAINTY from transcript_path alone -- no
# guessing required:
#   <dirname transcript_path>/<basename transcript_path .jsonl>/subagents/agent-<agentId>.jsonl
# (confirmed directly: req_011CejtBFAa4za5rx5wou8FP's own structural record
# lives at exactly that path, sibling agent-ad5c54bf1ae335de3.jsonl, under
# this same session's own subagents/ dir). This is the PREFERRED sibling
# source below -- a stable parent/child directory relationship, not a
# wildcarded guess -- tried before the legacy <tmp>/<slug>/<session>/tasks/
# location, which needed two rounds of real bug fixes (symlink-following,
# repo-slug-wildcarded run-id discovery) and may still not exist on every
# setup.
#
# So on the Stop path we scan sibling transcripts from BOTH sources, bounded
# four ways so this can never become an unbounded scan on every turn:
#   - only files MODIFIED within the same recency window,
#   - at most HMD_429_DETECT_MAX_SIBLINGS files per source (newest first for
#     the preferred source -- see below for why lexical order is not safe
#     here),
#   - the same bounded-tail read per file as the primary path,
#   - preferred-source candidates are gathered before legacy ones, but BOTH
#     are always gathered -- only a genuine MATCH (found by the shared scan
#     loop further down) ends the search, never merely finding candidates.
# Fails open exactly like everything else here: any error yields no marker.
sibling_paths=""
if [ -z "$(printf '%s' "$input" | jq -r '.agent_transcript_path // empty' 2>/dev/null || true)" ]; then
  _win="${HMD_429_DETECT_WINDOW_SECS:-300}"
  case "$_win" in ''|*[!0-9]*) _win=300 ;; esac
  _max="${HMD_429_DETECT_MAX_SIBLINGS:-12}"
  case "$_max" in ''|*[!0-9]*) _max=12 ;; esac
  _mins=$(( (_win + 59) / 60 )); [ "$_mins" -ge 1 ] || _mins=1

  # PREFERRED source: ~/.claude/projects/<slug>/<session>/subagents/*.jsonl,
  # derived directly from transcript_path's own dirname/basename above.
  # NEWEST-FIRST (ls -t), never lexical: this directory accumulates across a
  # session's ENTIRE lifetime -- a live production subagents/ dir was
  # measured directly holding 600+ files -- unlike the legacy tasks/ dir
  # below, which is bounded to one run. A lexical sort-then-cap could
  # silently drop the one fresh file a busy parallel wave (this repo's own
  # mandatory spawn-many-agents-at-once convention, and exactly the shape a
  # shared rate limit kills several siblings under at once) produces
  # alongside hundreds of older, unrelated files.
  _pref=""
  if [ -n "$transcript_path" ]; then
    _sess_dir="$(dirname "$transcript_path" 2>/dev/null || true)"
    _sess_base="$(basename "$transcript_path" .jsonl 2>/dev/null || true)"
    if [ -n "$_sess_dir" ] && [ -n "$_sess_base" ]; then
      _subagents_dir="$_sess_dir/$_sess_base/subagents"
      if [ -d "$_subagents_dir" ]; then
        _found="$(find -L "$_subagents_dir" -maxdepth 1 -type f -name '*.jsonl' -mmin "-${_mins}" 2>/dev/null || true)"
        if [ -n "$_found" ]; then
          _pref="$(printf '%s\n' "$_found" | xargs ls -1t -- 2>/dev/null | head -n "$_max" || true)"
        fi
      fi
    fi
  fi

  # SECONDARY/legacy source, always also gathered regardless of whether the
  # preferred source above found candidate FILES (a genuine MATCH is what
  # ends the search, decided later by the shared scan loop -- not this
  # discovery step): <tmp>/<slug>/<session-run-id>/tasks/<agentId>.output.
  _legacy=""
  _tdir="${HMD_429_DETECT_TASKS_DIR:-}"
  _tdir_list=()
  if [ -n "$_tdir" ]; then
    # Explicit override: honor it exactly, never widen it, never fall
    # through to auto-discovery if it doesn't exist -- matches the old
    # behavior of this branch precisely.
    [ -d "$_tdir" ] && _tdir_list=("$_tdir")
  elif [ -n "$transcript_path" ]; then
    # Auto-discovery. Two independent, MEASURED bugs fixed together here
    # (2026-09-05, against the real req_011Cei32DAJf4WeXHXtwfENa incident) --
    # fixing only one leaves this dead-on-arrival for the other reason:
    #   1. Every real Task/Agent-tool sibling .output is a SYMLINK to the
    #      persistent transcript, never a regular file (`ls -la` on a live
    #      tasks/ dir: 12/12 agent-id-named .output entries were lrwxr-xr-x
    #      symlinks, 0 were regular files) -- `-type f` alone (no -L) uses
    #      lstat() and excludes every single one of them, unconditionally.
    #   2. The tmp-dir folder that actually holds a run's tasks/ dir does
    #      NOT reliably share a name with "$_sess" (transcript_path's own
    #      basename) -- confirmed directly against the real incident: the
    #      folder holding the dying subagent's sibling .output had no
    #      corresponding persisted .jsonl transcript AT ALL under that same
    #      name, while the JSONL records' own sessionId and the real
    #      persisted transcript filename both read a DIFFERENT id entirely.
    #      Only the repo/project slug is stable; the run/session-id segment
    #      must be wildcarded, and every match collected -- never just the
    #      first, never `break` on an exact-name guess that may not exist.
    _repo_abs="$(cd "$REPO" 2>/dev/null && pwd || true)"
    if [ -n "$_repo_abs" ]; then
      _slug="$(printf '%s' "$_repo_abs" | tr '/' '-')"
      for _c in "${TMPDIR:-/tmp}"/claude-*/"$_slug"/*/tasks /private/tmp/claude-*/"$_slug"/*/tasks; do
        [ -d "$_c" ] && _tdir_list+=("$_c")
      done
    fi
  fi
  if [ "${#_tdir_list[@]}" -gt 0 ]; then
    _legacy="$(find -L "${_tdir_list[@]}" -maxdepth 1 -type f -name '*.output' -mmin "-${_mins}" 2>/dev/null | sort -u | head -n "$_max" || true)"
  fi

  # Preferred first, legacy second -- the shared scan loop below tries every
  # candidate in order and stops at the first genuine structural match.
  if [ -n "$_pref" ] && [ -n "$_legacy" ]; then
    sibling_paths="$_pref
$_legacy"
  else
    sibling_paths="${_pref}${_legacy}"
  fi
fi

[ -n "$transcript_path" ] || { _trace_outcome="skipped-no-transcript-path"; exit 0; }
[ -f "$transcript_path" ] || { _trace_outcome="skipped-transcript-not-found"; exit 0; }
[ -r "$transcript_path" ] || { _trace_outcome="skipped-transcript-unreadable"; exit 0; }

window_secs="${HMD_429_DETECT_WINDOW_SECS:-300}"
case "$window_secs" in ''|*[!0-9]*) window_secs=300 ;; esac

tail_bytes="${HMD_429_DETECT_TRANSCRIPT_TAIL_BYTES:-262144}"
case "$tail_bytes" in ''|*[!0-9]*) tail_bytes=262144 ;; esac

# jq defs Tier 2 uses (Tier 1 gets the same text from quota_stop.py now): the
# TEXT a structural limit record carries,
# which is what the auto-continue record (bin/heimdall-quota-resume record ->
# quota_stop.py detect) parses its reset time from. `message` is a bare string
# in older fixtures and an OBJECT ({role, content:[{type:"text", text}]}) in
# real Claude Code transcripts; only text blocks count. (Tier 1 used to take
# `message` only when it was a string, so a real-shape record -- error
# "rate_limit", message an object -- reduced to the bare word "rate_limit" and
# a genuine stop never recorded its own reset time.) Defs only, so jq 1.5 runs it.
_JQ_RECORD_TEXT='
  def msg_text:
    (.message? // empty)
    | if type == "string" then .
      elif type == "object" then
        (.content? // empty
         | if type == "string" then .
           elif type == "array" then ([.[] | objects | select(.type == "text") | .text? | strings] | join("\n"))
           else empty end)
      else empty end
    | select(. != "");
  def record_text:
    if (.error? | type) == "string" then ([.error, msg_text] | join(" "))
    elif (.error? | type) == "object" then (.error.message? // msg_text // tojson)
    else (msg_text // tojson) end;
'

_trace_tier1_examined=1
match_ts=""
matched_text=""
# Tier 1 asks quota_stop.py transcript-stop, the RECORD-based classifier Tier 3 uses too: the newest rate-limit
# stop record inside the recency window that no later real turn of its thread recovered from (see TIER 1 in the
# header). Same wall clock as the jq age math of Tiers 2/3, never HEIMDALL_QUOTA_NOW_EPOCH (that freezes the
# RESET math below, not freshness). Fails closed: a missing or older quota_stop.py, a crash or an odd answer
# leaves match_ts empty.
_t1_match=""
if [ -n "$PROSE_PY_BIN" ] && [ -r "$QUOTA_STOP_PY" ]; then
  _t1_match="$(tail -c "$tail_bytes" "$transcript_path" 2>/dev/null \
    | "$PROSE_PY_BIN" "$QUOTA_STOP_PY" transcript-stop --window "$window_secs" 2>/dev/null || true)"
else
  # No python3 (or no readable quota_stop.py): the jq-only Tier 1 this hook had before the record-based classifier.
  # Same structural triple and recency window, newest record wins; the recovery rule (a later real turn clears a
  # stop) needs the classifier and is not expressible here, so python3 stays preferred whenever it is present.
  _t1_match="$(tail -c "$tail_bytes" "$transcript_path" 2>/dev/null \
    | jq -R -c --argjson window "$window_secs" "$_JQ_RECORD_TEXT"'
        try (
          (. | fromjson) as $r
          | select($r.isApiErrorMessage == true and $r.error == "rate_limit" and $r.apiErrorStatus == 429)
          | ($r.timestamp // $r.ts // $r.created_at // empty) as $ts
          | select($ts != "" and $ts != null)
          | (if ($ts | type) == "number" then (if $ts > 1e12 then ($ts / 1000) else $ts end) else ($ts | tostring | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601) end) as $ts_epoch
          | (now - $ts_epoch) as $age
          | select($age >= 0 and $age <= $window)
          | {
              ts: ($ts | tostring),
              text: ($r | record_text)
            }
        ) catch empty
      ' 2>/dev/null | tail -1 || true)"
fi
if [ -n "$_t1_match" ]; then
  match_ts="$(printf '%s' "$_t1_match" | jq -r '.ts // empty' 2>/dev/null || true)"
  matched_text="$(printf '%s' "$_t1_match" | jq -r '.text // empty' 2>/dev/null || true)"
fi

# Primary path found nothing -- try the bounded sibling set (Stop path only).
if [ -z "$match_ts" ] && [ -n "$sibling_paths" ]; then
  for _sp in $sibling_paths; do
    _trace_tier2_examined=$((_trace_tier2_examined + 1))
    [ -f "$_sp" ] && [ -r "$_sp" ] || continue
    _t2_match="$(tail -c "$tail_bytes" "$_sp" 2>/dev/null \
      | jq -R -c --argjson window "$window_secs" "$_JQ_RECORD_TEXT"'
          try (
            (. | fromjson) as $r
            | select($r.isApiErrorMessage == true and $r.error == "rate_limit" and $r.apiErrorStatus == 429)
            | ($r.timestamp // $r.ts // $r.created_at // empty) as $ts
            | select($ts != "" and $ts != null)
            | (if ($ts | type) == "number" then (if $ts > 1e12 then ($ts / 1000) else $ts end) else ($ts | tostring | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601) end) as $ts_epoch
            | (now - $ts_epoch) as $age
            | select($age >= 0 and $age <= $window)
            | {
                ts: ($ts | tostring),
                text: ($r | record_text)
              }
          ) catch empty
        ' 2>/dev/null | tail -1 || true)"
    if [ -n "$_t2_match" ]; then
      match_ts="$(printf '%s' "$_t2_match" | jq -r '.ts // empty' 2>/dev/null || true)"
      matched_text="$(printf '%s' "$_t2_match" | jq -r '.text // empty' 2>/dev/null || true)"
    fi
    if [ -n "$match_ts" ]; then safe_event="${safe_event}-sibling"; break; fi
  done
fi

# Tier 3 (2026-09-06): the FINAL fallback -- the PROSE evidence of a 429 a
# dying subagent leaves in the orchestrator's transcript. Since 2026-12-04 it
# is read ONLY out of the record shapes that are a stop (see WHERE THE WORDS
# SIT DECIDES WHETHER IT IS A LIMIT in the header), never off a line's text.
if [ -z "$match_ts" ] && [ -z "$agent_tp" ]; then
  _prose_max="${HMD_429_DETECT_MAX_PROSE_LINES:-20}"
  case "$_prose_max" in ''|*[!0-9]*) _prose_max=20 ;; esac
  if [ -n "$PROSE_PY_BIN" ] && [ -r "$QUOTA_STOP_PY" ]; then
    # Tier 3a: an API-error record Tier 1 did not take because it lacks the structural triple (the older shape
    # that carries only the message). Judged by its own text and by the SAME recovery rule as Tier 1 (--by-text):
    # a stop its thread answered after is not one, which the per-line scan below could never see.
    _t3a_match="$(tail -c "$tail_bytes" "$transcript_path" 2>/dev/null \
      | "$PROSE_PY_BIN" "$QUOTA_STOP_PY" transcript-stop --by-text --window "$window_secs" 2>/dev/null || true)"
    if [ -n "$_t3a_match" ]; then
      match_ts="$(printf '%s' "$_t3a_match" | jq -r '.ts // empty' 2>/dev/null || true)"
      matched_text="$(printf '%s' "$_t3a_match" | jq -r '.text // empty' 2>/dev/null || true)"
      [ -n "$match_ts" ] && safe_event="${safe_event}-prose"
    fi
    # Two cheap prefilters ahead of the bounded candidate window: the limit phrase, THEN
    # a record kind that can carry a stop at all (a queue-operation task-notification or
    # an isApiErrorMessage record). The second keeps the window from filling with the
    # session's own tool_results quoting the message -- which transcript-record below
    # would reject one by one, after crowding the genuine record out of the last N.
    _prose_candidates="$(tail -c "$tail_bytes" "$transcript_path" 2>/dev/null \
      | grep -a -i -F -e 'hit your' -e 'RESOURCE_EXHAUSTED' -e 'exhausted your capacity' -e 'quota reached' -e 'quota will reset' 2>/dev/null \
      | grep -a -F -e 'queue-operation' -e 'isApiErrorMessage' 2>/dev/null | tail -n "$_prose_max" || true)"
    if [ -z "$match_ts" ] && [ -n "$_prose_candidates" ]; then
      _prose_marked=0
      while IFS= read -r _prose_line; do
        [ -n "$_prose_line" ] || continue
        _trace_tier3_examined=$((_trace_tier3_examined + 1))
        _prose_ts="$(printf '%s' "$_prose_line" | jq -R -r --argjson window "$window_secs" '
            try (
              (. | fromjson) as $r
              | ($r.timestamp // $r.ts // $r.created_at // empty) as $ts
              | select($ts != "" and $ts != null)
              | (if ($ts | type) == "number" then (if $ts > 1e12 then ($ts / 1000) else $ts end) else ($ts | tostring | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601) end) as $ts_epoch
              | (now - $ts_epoch) as $age
              | select($age >= 0 and $age <= $window)
              | ($ts | tostring)
            ) catch empty
          ' 2>/dev/null || true)"
        [ -n "$_prose_ts" ] || continue
        # WHICH RECORD first, WHAT IT SAYS second. transcript-record is true only for the two
        # shapes Claude Code writes when an API failure stops work, and hands back that
        # record's OWN error text; a line that merely quotes a limit (a user tool_result, a
        # toolUseResult, a typed turn, a file's contents) is never classified at all. An empty
        # answer (an older quota_stop.py without the subcommand, a crash) fails closed: no match.
        _prose_rec="$(printf '%s' "$_prose_line" | "$PROSE_PY_BIN" "$QUOTA_STOP_PY" transcript-record 2>/dev/null || true)"
        _prose_class="$(printf '%s' "$_prose_rec" \
          | jq -r 'if .genuine == true then (.class // empty) else empty end' 2>/dev/null || true)"
        # An API-error record was judged, recovery rule included, by Tier 3a above: only a failed task-notification
        # (a subagent's death, which the orchestrator answering never "recovers") is decided here.
        [ "$(printf '%s' "$_prose_rec" | jq -r '.source // empty' 2>/dev/null || true)" = "api-error" ] && continue
        if [ "$_prose_class" = "quota" ]; then
          match_ts="$_prose_ts"
          matched_text="$(printf '%s' "$_prose_rec" | jq -r '.text // empty' 2>/dev/null || true)"
          if [ "$_prose_marked" = "0" ]; then
            safe_event="${safe_event}-prose"
            _prose_marked=1
          fi
        fi
      done <<< "$_prose_candidates"
    fi
  fi
fi

[ -n "$match_ts" ] || { _trace_outcome="no-match"; exit 0; }

_trace_outcome="marked"
_trace_detail="$safe_event-transcript-429"
"$MARK_BIN" mark --reason "$safe_event-transcript-429" >/dev/null 2>&1 || true

# Best-effort post-match hooks (strictly fail-open).
_agent_id="$(printf '%s' "$input" | jq -r '.agent_id // .agentId // empty' 2>/dev/null || true)"
_is_subagent=0
case "$safe_event" in
  subagentstop*|subagent_stop*|subagent-stop*) _is_subagent=1 ;;
  stop*) [ -n "$_agent_id" ] && _is_subagent=1 ;;
  *) { [ -n "$agent_tp" ] || [ -n "$_agent_id" ]; } && _is_subagent=1 ;;
esac

if [ "$_is_subagent" = "1" ]; then
  if [ -x "$WATCHDOG_BIN" ]; then
    printf '%s' "$input" | "$WATCHDOG_BIN" stop-hook --repo "$REPO" >/dev/null 2>&1 || true
  fi
elif [ "${HMD_AUTO_CONTINUE_RECORD:-1}" != "0" ] && [ -x "$QUOTA_RESUME_BIN" ] && [ -n "$PROSE_PY_BIN" ] && [ -r "$QUOTA_STOP_PY" ]; then
  _min_wait="${HMD_QUOTA_MIN_RECORD_WAIT_S:-15}"
  case "$_min_wait" in ''|*[!0-9]*) _min_wait=15 ;; esac

  _now_args=()
  [ -n "${HEIMDALL_QUOTA_NOW_EPOCH:-}" ] && _now_args=(--now "$HEIMDALL_QUOTA_NOW_EPOCH")

  _backend="${HMD_BACKEND:-}"
  if [ -z "$_backend" ]; then
    if [ "$has_agy_keys" = "1" ] || printf '%s' "$matched_text" | grep -qiE 'RESOURCE_EXHAUSTED|quota reached|exhausted your capacity|quota will reset'; then
      _backend="agy"
    else
      _backend="claude"
    fi
  fi

  _rec_args=(record --repo "$REPO")
  [ -n "$session_id" ] && _rec_args+=(--session "$session_id")
  [ -n "$_backend" ] && _rec_args+=(--backend "$_backend")

  _det_json=""
  _det_cls=""
  _det_resets_in="null"
  if [ -n "$matched_text" ]; then
    _det_json="$(printf '%s' "$matched_text" | "$PROSE_PY_BIN" "$QUOTA_STOP_PY" detect ${_now_args[@]+"${_now_args[@]}"} 2>/dev/null || true)"
    _det_cls="$(printf '%s' "$_det_json" | jq -r '.class // empty' 2>/dev/null || true)"
    _det_resets_in="$(printf '%s' "$_det_json" | jq -r '.resets_in_secs // "null"' 2>/dev/null || echo null)"
  fi

  if [ "$_det_cls" = "quota" ]; then
    _qualifies=0
    if [ "$_det_resets_in" = "null" ] || [ -z "$_det_resets_in" ]; then
      _qualifies=1
    else
      case "$_det_resets_in" in
        *[!0-9]*|'') _qualifies=0 ;;
        *) [ "$_det_resets_in" -ge "$_min_wait" ] && _qualifies=1 ;;
      esac
    fi
    if [ "$_qualifies" = "1" ]; then
      printf '%s' "$matched_text" | "$QUOTA_RESUME_BIN" "${_rec_args[@]}" >/dev/null 2>&1 || true
    fi
  else
    # ENRICH ONLY, NEVER CREATE: every path here already matched a genuine stop record (Tier 1/2/3);
    # the account-wide rate-limits snapshot only dates ITS reset. `--backend` vets that the snapshot is
    # THIS backend's (an unstamped one is Claude's, any other backend needs its own `source` stamp), so
    # an exhausted Claude account never dates an agy stop, nor the reverse.
    _rl_file="${HEIMDALL_RATE_LIMIT_STATE:-${HEIMDALL_HOME:-$HOME/.heimdall}/rate-limits.json}"
    if [ -f "$_rl_file" ]; then
      _rl_json="$("$PROSE_PY_BIN" "$QUOTA_STOP_PY" rate-limits --file "$_rl_file" --backend "$_backend" ${_now_args[@]+"${_now_args[@]}"} 2>/dev/null || true)"
      _rl_cls="$(printf '%s' "$_rl_json" | jq -r '.class // empty' 2>/dev/null || true)"
      _rl_in="$(printf '%s' "$_rl_json" | jq -r '.resets_in_secs // "0"' 2>/dev/null || echo 0)"
      case "$_rl_in" in ''|*[!0-9]*) _rl_in=0 ;; esac
      if [ "$_rl_cls" = "quota" ] && [ "$_rl_in" -ge "$_min_wait" ]; then
        "$QUOTA_RESUME_BIN" "${_rec_args[@]}" --from-rate-limits "$_rl_file" </dev/null >/dev/null 2>&1 || true
      fi
    fi
  fi
fi

exit 0
