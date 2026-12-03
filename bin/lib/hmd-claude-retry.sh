#!/usr/bin/env bash
# hmd-claude-retry.sh — retry-with-backoff wrapper for headless `claude -p` spawns.
#
# THE GAP IT CLOSES. When Heimdall's autonomous work spawns `claude -p` and the Anthropic
# API returns `529 Overloaded` (or Claude Code exhausts its OWN retries and exits non-zero
# still showing "529 Overloaded · Retrying 7/10"), the naive call site did
# `output=$(claude -p … 2>&1) || true` — the `|| true` swallowed the failure and the
# overloaded spawn's ERROR TEXT became "output", so the task silently produced garbage.
# This wrapper backs off + retries a transient overload, and on exhaustion returns a LOUD,
# distinct, non-silent failure so the caller marks the task FAILED — never fake output.
#
# THE DISCRIMINATION (the whole point):
#   * OVERLOAD  = claude exited NON-ZERO *and* its output carries an overload marker
#                 (529 / overloaded / 429 / rate limit / "Retrying …" / "attempt N/M").
#                 -> retryable: exponential backoff + jitter, capped, bounded attempts.
#   * REAL error = claude exited non-zero with NO overload marker (bad prompt, auth, …).
#                 -> NOT retried. Fail fast, propagate claude's real exit code. Never mask
#                    a real error as transient.
#   * SUCCESS   = claude exited 0. Return its stdout verbatim (stderr progress banners are
#                 captured internally, NOT merged into the returned output). Never retried.
#
# WHY exit-code-gated (not marker-alone): claude's live retry banner is written to stderr
# WHILE it recovers; a run that ultimately SUCCEEDS exits 0 with the real answer on stdout.
# Retrying only on (non-zero exit AND marker) means a recovered run is returned as success,
# and a genuinely-overloaded run (non-zero + banner) is retried — no false-positive reruns.
#
# USAGE:
#   source "…/bin/lib/hmd-claude-retry.sh"
#   out=$(hmd_claude_retry -p "$prompt" --model "$MODEL" --output-format text) || rc=$?
#     -> on rc 0: $out is claude's stdout. on rc = $HMD_OVERLOAD_EXIT (75): overloaded,
#        gave up (mark FAILED). on any other rc: claude's own real error (fail fast).
#   Or run directly: hmd-claude-retry.sh -p "$prompt" --model …   (transparent claude proxy)
#
# ENV / OVERRIDES (backoff params overridable so tests run fast, e.g. BASE=0):
#   HMD_OVERLOAD_MAX_ATTEMPTS   max attempts incl. the first (default 6).
#   HMD_OVERLOAD_BASE_SECS      backoff base seconds (default 5; 0 = no wait, for tests).
#   HMD_OVERLOAD_CAP_SECS       backoff cap seconds  (default 120).
#   HMD_OVERLOAD_EXIT           exit code returned on give-up (default 75 = EX_TEMPFAIL).
#   HMD_CLAUDE_BIN              claude binary to invoke (default `claude`). TEST seam.
#   HMD_OVERLOAD_LOG            log file (default $HEIMDALL_HOME/overload-heal.log).
#   HEIMDALL_HOME               state home (default ~/.heimdall).
#   HMD_429_MARK_BIN            bin/heimdall-429-mark override (default: sibling ../heimdall-429-mark). TEST seam.
#
# REACTIVE QUOTA-EXHAUSTION MARK (2026-08-30, extended 2026-09-05): a confirmed
# 429/rate-limit OR Claude-Code session/usage-limit signal calls
# bin/heimdall-429-mark, which bin/heimdall-session-usage reads as a bounded-TTL
# crossed condition so the NEXT spawn routes to the fallback instead of
# repeating the same failure. Two INDEPENDENT text signals feed it -- disjoint
# shapes, zero keyword overlap:
#   * _hmd_is_429_text   -- raw HTTP/API wording ("429", "rate limit", "too
#                           many requests"). Narrower than the overload marker
#                           above; only checked once overload is confirmed.
#   * _hmd_is_quota_text -- Claude-Code's OWN "You've hit your session limit
#                           · resets 5:40pm (Asia/Calcutta)" wording, which
#                           contains NONE of the above and is the empirically
#                           DOMINANT real-world shape (five production
#                           incidents 2026-08-24..2026-09-05 -- see
#                           docs/analysis/2026-08-29-fallback-did-not-fire-
#                           rootcause.md and sentinels/hmd-statusline.py PHASE
#                           5). Delegates to bin/lib/quota_stop.py's own
#                           already-conservative two-signal classifier rather
#                           than a third regex, and is checked unconditionally
#                           on any non-zero exit -- BEFORE the overload gate --
#                           since this shape never satisfies that gate at all.
# Best-effort: a missing/broken recorder (or missing python3) cannot affect
# this retry loop either way. See docs/analysis/2026-08-29-fallback-did-not-fire-
# rootcause.md for why this exists and what it still does not cover (in-process
# Agent-tool spawns need the ORCHESTRATOR to call the recorder directly).

# double-source guard (functions are idempotent; skip re-defining on re-source).
[ -n "${_HMD_CLAUDE_RETRY_SH:-}" ] && return 0 2>/dev/null || true
_HMD_CLAUDE_RETRY_SH=1

: "${HEIMDALL_HOME:=$HOME/.heimdall}"
: "${HMD_OVERLOAD_LOG:=$HEIMDALL_HOME/overload-heal.log}"
: "${HMD_OVERLOAD_EXIT:=75}"

# one-line, secret-free, best-effort: append to the heal log AND mirror to stderr.
_hmd_overload_log() {
  mkdir -p "$(dirname "$HMD_OVERLOAD_LOG")" 2>/dev/null || true
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo now)" "$*" \
    >> "$HMD_OVERLOAD_LOG" 2>/dev/null || true
  printf '[hmd-overload] %s\n' "$*" >&2
}

# retryable-overload marker present in claude's output? (case-insensitive)
_hmd_is_overload_text() {
  printf '%s' "$1" | grep -qiE \
    '529|overloaded(_error)?|too many requests|429|rate.?limit|retrying( in)?|attempt[[:space:]]+[0-9]+/[0-9]+'
}

# NARROWER than _hmd_is_overload_text above, on purpose: this one gates the
# reactive quota-exhaustion marker (bin/heimdall-429-mark), so it must isolate
# a 429/rate-limit signal (account/session quota -- the ONLY thing that
# marker should ever mean) from a bare "529"/"overloaded_error"/"retrying"/
# "attempt N/M" signal (server capacity, unrelated to the operator's own
# quota). A 529 recovery banner must never falsely arm the exhaustion marker.
# See docs/analysis/2026-08-29-fallback-did-not-fire-rootcause.md.
_hmd_is_429_text() {
  printf '%s' "$1" | grep -qiE '429|too many requests|rate.?limit'
}

# Claude-Code's OWN session/usage-limit stop text ("You've hit your session
# limit · resets 5:40pm (Asia/Calcutta)") -- disjoint from every marker
# _hmd_is_overload_text/_hmd_is_429_text look for (no "529"/"429"/"rate
# limit"/"overloaded"/"retrying"), so it would otherwise never be seen at all,
# and yet it is the empirically DOMINANT real-world quota-stop shape (five
# separate production incidents 2026-08-24 through 2026-09-05 -- see
# docs/analysis/2026-08-29-fallback-did-not-fire-rootcause.md and
# sentinels/hmd-statusline.py PHASE 5). Delegates to bin/lib/quota_stop.py's
# classify (never reimplemented here): it requires the Claude-specific "hit
# your … limit" anchor phrase AND a well-formed "resets H:MMam/pm (TZ)" clause
# to BOTH match before calling anything "quota" -- the same two-signal
# discipline _hmd_is_429_text is held to above, so a bare "limit" or a bare
# "resets" mention can never fire this alone (see that module's own docstring
# for why). Fails closed if python3 is missing or the sibling script is
# unreadable -- this only ever ADDS a marking signal, so its absence must
# never touch the retry/return decision.
_hmd_is_quota_text() {
  local py qs_lib
  py="$(command -v python3 2>/dev/null || command -v python 2>/dev/null || true)"
  [ -n "$py" ] || return 1
  qs_lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/quota_stop.py"
  [ -r "$qs_lib" ] || return 1
  printf '%s' "$1" | "$py" -I -B "$qs_lib" classify >/dev/null 2>&1
}

# Resolve reset wait seconds (reset_epoch - now + grace) via quota_stop.py detect.
# Prints wait_s on stdout and returns:
#   0 iff class==quota, resolved==true, and 0 <= wait_s <= HMD_LIMIT_WAIT_MAX_SECS
#   2 iff class==quota, resolved==true, and wait_s > HMD_LIMIT_WAIT_MAX_SECS
#   1 otherwise
_hmd_quota_wait_secs() {
  local py qs_lib grace max_wait out wait_s q_rc=0
  py="$(command -v python3 2>/dev/null || command -v python 2>/dev/null || true)"
  [ -n "$py" ] || return 1
  qs_lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/quota_stop.py"
  [ -r "$qs_lib" ] || return 1
  grace="${HMD_LIMIT_WAKE_GRACE_S:-5}"
  case "$grace" in ''|*[!0-9]*) grace=5 ;; esac
  max_wait="${HMD_LIMIT_WAIT_MAX_SECS:-21600}"
  case "$max_wait" in ''|*[!0-9]*) max_wait=21600 ;; esac
  if [ -n "${HEIMDALL_QUOTA_NOW_EPOCH:-}" ]; then
    out="$(printf '%s' "$1" | "$py" -I -B "$qs_lib" detect --now "$HEIMDALL_QUOTA_NOW_EPOCH" 2>/dev/null || true)"
  else
    out="$(printf '%s' "$1" | "$py" -I -B "$qs_lib" detect 2>/dev/null || true)"
  fi
  [ -n "$out" ] || return 1
  wait_s="$(printf '%s' "$out" | "$py" -I -B -c '
import json, sys
grace, max_w = int(sys.argv[1]), int(sys.argv[2])
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
if d.get("class") != "quota" or not d.get("resolved"):
    sys.exit(1)
rep = d.get("reset_epoch")
nep = d.get("now_epoch")
if not isinstance(rep, (int, float)) or not isinstance(nep, (int, float)):
    sys.exit(1)
w = int(rep) - int(nep) + grace
if 0 <= w <= max_w:
    print(w)
    sys.exit(0)
if w > max_w:
    print(w)
    sys.exit(2)
sys.exit(1)
' "$grace" "$max_wait" 2>/dev/null)" || q_rc=$?
  if [ "$q_rc" -eq 0 ] && [ -n "$wait_s" ]; then
    printf '%s' "$wait_s"
    return 0
  fi
  if [ "$q_rc" -eq 2 ] && [ -n "$wait_s" ]; then
    printf '%s' "$wait_s"
    return 2
  fi
  return 1
}

_hmd_extract_session_id() {
  local py
  py="$(command -v python3 2>/dev/null || command -v python 2>/dev/null || true)"
  [ -n "$py" ] || return 0
  printf '%s' "$1" | "$py" -I -B -c '
import re, sys
t = sys.stdin.read()
m = re.search(r"\"(?:session_id|conversationId)\"\s*:\s*\"([A-Za-z0-9][A-Za-z0-9._-]{2,127})\"", t)
if m:
    print(m.group(1))
' 2>/dev/null || true
}

# resolve the recorder binary: env override (tests), else sibling of this
# file's own bin/lib -> ../heimdall-429-mark (repo layout, not PATH lookup --
# this file is sourced from arbitrary cwds).
_hmd_429_mark_bin() {
  if [ -n "${HMD_429_MARK_BIN:-}" ]; then
    printf '%s' "$HMD_429_MARK_BIN"
    return 0
  fi
  printf '%s/../heimdall-429-mark' "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
}

# hmd_claude_retry <claude-args…> — invoke claude, retry transient overload with
# exponential backoff + jitter, fail fast on a real error, give up loudly on exhaustion.
hmd_claude_retry() {
  local bin="${HMD_CLAUDE_BIN:-claude}"
  local max="${HMD_OVERLOAD_MAX_ATTEMPTS:-6}"
  local base="${HMD_OVERLOAD_BASE_SECS:-5}"
  local cap="${HMD_OVERLOAD_CAP_SECS:-120}"
  local attempt=1 quota_waits=0 quota_max="${HMD_LIMIT_WAIT_MAX_RETRIES:-3}" out err rc combined delay shift jitter total=0 wait_s det_sid
  local -a args=("$@")
  local errfile
  errfile="$(mktemp 2>/dev/null || echo "/tmp/hmd-claude-retry.$$.err")"

  while : ; do
    # capture stdout and stderr SEPARATELY: stdout is the real answer we return on
    # success; stderr holds progress/retry banners used only for overload detection.
    out="$("$bin" "${args[@]}" 2>"$errfile")"; rc=$?
    err="$(cat "$errfile" 2>/dev/null || true)"
    combined="$out
$err"

    if [ "$rc" -eq 0 ]; then
      [ "$attempt" -gt 1 ] && _hmd_overload_log \
        "recovered: claude succeeded on attempt ${attempt}/${max} after ${total}s of backoff"
      rm -f "$errfile" 2>/dev/null || true
      printf '%s\n' "$out"
      return 0
    fi

    # A Claude-Code session/usage-limit stop is its own disjoint shape (see
    # _hmd_is_quota_text above) that never satisfies _hmd_is_overload_text at
    # all -- check it FIRST, unconditionally on any non-zero exit, so it is
    # still marked even on the fail-fast path immediately below. Retrying
    # THIS attempt against an hours-away reset would be pointless (see
    # docs/analysis/2026-08-29-fallback-did-not-fire-rootcause.md), but the
    # marker exists purely to route the NEXT spawn -- independent of whether
    # this one retries.
    if _hmd_is_quota_text "$combined"; then
      "$(_hmd_429_mark_bin)" mark --reason hmd-claude-retry-quota >/dev/null 2>&1 || true
      if [ "${HMD_WAIT_ON_LIMIT:-0}" = "1" ]; then
        local q_rc=0 max_wait_cfg="${HMD_LIMIT_WAIT_MAX_SECS:-21600}"
        case "$max_wait_cfg" in ''|*[!0-9]*) max_wait_cfg=21600 ;; esac
        wait_s="$(_hmd_quota_wait_secs "$combined")" || q_rc=$?
        if [ "$q_rc" -eq 2 ]; then
          _hmd_overload_log "quota reset wait ${wait_s}s exceeds HMD_LIMIT_WAIT_MAX_SECS=${max_wait_cfg}s; failing fast"
          printf 'hmd-claude-retry: quota reset wait %ss exceeds HMD_LIMIT_WAIT_MAX_SECS=%ss; failing fast\n' \
            "$wait_s" "$max_wait_cfg" >&2
          rm -f "$errfile" 2>/dev/null || true
          printf '%s\n' "$out"
          [ -n "$err" ] && printf '%s\n' "$err" >&2
          return "$rc"
        elif [ "$q_rc" -eq 0 ] && [ "$quota_waits" -ge "$quota_max" ]; then
          _hmd_overload_log "quota wait retries exhausted (${quota_waits}/${quota_max}); failing fast"
          printf 'hmd-claude-retry: quota wait retries exhausted (%s/%s); failing fast\n' \
            "$quota_waits" "$quota_max" >&2
          rm -f "$errfile" 2>/dev/null || true
          printf '%s\n' "$out"
          [ -n "$err" ] && printf '%s\n' "$err" >&2
          return "$rc"
        elif [ "$q_rc" -eq 0 ]; then
          _hmd_overload_log "quota limit hit; waiting ${wait_s}s until reset before auto-continuing"
          "${HMD_LIMIT_SLEEP_CMD:-sleep}" "$wait_s" 2>/dev/null || true
          total=$(( total + wait_s ))
          quota_waits=$(( quota_waits + 1 ))
          det_sid="$(_hmd_extract_session_id "$combined")"
          if [ -n "$det_sid" ] && printf '%s' "$det_sid" | grep -qE '^[A-Za-z0-9][A-Za-z0-9._-]{2,127}$'; then
            local has_resume=0 _arg
            for _arg in "${args[@]}"; do
              case "$_arg" in -r|--resume|--conversation) has_resume=1; break ;; esac
            done
            [ "$has_resume" -eq 0 ] && args+=(--resume "$det_sid")
          fi
          continue
        fi
      fi
    fi

    # non-zero exit. overload iff a marker is present; otherwise a REAL error -> fail fast.
    if ! _hmd_is_overload_text "$combined"; then
      [ "$attempt" -gt 1 ] && _hmd_overload_log \
        "non-overload error after ${attempt} attempt(s); not retrying (claude exit ${rc})"
      rm -f "$errfile" 2>/dev/null || true
      printf '%s\n' "$out"
      [ -n "$err" ] && printf '%s\n' "$err" >&2
      return "$rc"
    fi

    # overload confirmed. If it's specifically a 429/rate-limit signal (account
    # quota, not generic server overload), record it: the NEXT spawn's
    # heimdall-session-usage read picks this up as a reactive, TTL-bounded
    # crossed condition (PHASE 4) instead of waiting on the statusline
    # snapshot to catch up. Best-effort, defensively guarded -- a missing or
    # broken recorder must never affect this retry loop either way.
    if _hmd_is_429_text "$combined"; then
      "$(_hmd_429_mark_bin)" mark --reason hmd-claude-retry >/dev/null 2>&1 || true
    fi

    # overload confirmed. budget exhausted? -> loud, distinct, non-silent give-up.
    if [ "$attempt" -ge "$max" ]; then
      _hmd_overload_log \
        "GAVE UP: claude overloaded — gave up after ${attempt} attempts over ${total}s; task NOT completed (claude exit ${rc})"
      printf 'hmd-claude-retry: claude overloaded — gave up after %s attempts over %ss; task NOT completed\n' \
        "$attempt" "$total" >&2
      rm -f "$errfile" 2>/dev/null || true
      return "$HMD_OVERLOAD_EXIT"
    fi

    # exponential backoff: base * 2^(attempt-1), capped, + [0,base) jitter (anti-herd).
    shift=$((attempt - 1)); [ "$shift" -gt 20 ] && shift=20
    delay=$(( base * (1 << shift) ))
    [ "$delay" -gt "$cap" ] && delay="$cap"
    jitter=0; [ "$base" -gt 0 ] && jitter=$(( RANDOM % base ))
    delay=$(( delay + jitter ))
    _hmd_overload_log \
      "overload detected (claude exit ${rc}) on attempt ${attempt}/${max}; backoff ${delay}s; will-retry"
    sleep "$delay" 2>/dev/null || true
    total=$(( total + delay ))
    attempt=$(( attempt + 1 ))
  done
}

# CLI mode: when executed directly (not sourced), act as a transparent retrying `claude`.
if [ "${BASH_SOURCE[0]:-$0}" = "${0}" ]; then
  hmd_claude_retry "$@"
  exit $?
fi
