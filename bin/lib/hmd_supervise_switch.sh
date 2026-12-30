#!/usr/bin/env bash
# hmd_supervise_switch.sh -- the launcher's half of switching the model or the AI of a running session from the phone
# (docs/superpowers/specs/2026-12-29-phone-model-ai-switch.md, sections 4 and 5.5).
#
# Functions only. hmd_supervise.sh sources this file and calls it at fixed points; that file owns the child, the terminal, the traps and the wait. The files in
# $HEIMDALL_HOME/restart/<launcher pid>/, the table of choices, the proofs and every rule about what a phone may have are in bin/lib/hmd_session_switch.py
# (see its docstring). What is here is the order of things, _HMD_SW_STATE:
#
#   ""         nothing asked
#   preparing  the target is proved in the background, while claude goes on
#   waiting    proved. The gate (heimdall-restart-gate --for switch) is asked every HMD_RESTART_POLL_S until claude may be ended. A switch between the local
#              models is made here without ending anything: the gateway reads the strategy file for its next request
#   leaving    ONE TERM went to our child. From here (status `switching`) the phone cannot change its mind any more
#   starting   the new command runs; the switch is done when its claude has a session that answers
#   stopping   it had none in time (90 s, local 180 s, HMD_SWITCH_READY_S): ONE TERM
#   restoring  the previous command runs again, on the same conversation
#
# What must hold (I1-I9 of the spec) and where it does. A cloud child is only ever started from _hmd_sw_ended after a proof, which the module gives for a
# confirmed request alone, or as the previous command it came from; _hmd_sv_allowed, in front of every start, checks just that for a session on local and is what
# keeps it there otherwise. The old child is signalled only after everything that can fail has not, so a failure before that leaves it as it was. Both commands are
# composed before the TERM, and what they need is looked for: going back asks nothing of a machine on which something has just failed. A TERM that was ignored is
# still delivered: an exit 143 of that child later brings back the command it ran, as in hmd_supervise.sh (F8): _hmd_sw_settle keeps that one. What comes back is on
# the model that was running (_hmd_sw_exact). A swap is not an update restart: HMD_RESTART_COUNT does not move.

# one verb of the protocol module; its messages for a person go nowhere, because claude is on the screen
_hmd_sw() { HEIMDALL_HOME="$_HMD_SV_HOME" python3 -I -B "$_HMD_SW_PY" "$@" 2>/dev/null </dev/null; }

# the value of KEY in the module's `KEY=value` lines, empty when it has none (no here-document: it needs a disk with room)
_hmd_sw_field() {
  local text=$'\n'$1$'\n' key=$'\n'$2=
  case "$text" in *"$key"*) ;; *) return 0 ;; esac
  text=${text#*"$key"}
  text=${text%%$'\n'*}
  printf '%s' "$text"
}

# everything a launcher leaves in its directory
_hmd_sw_clear() {
  local name
  for name in launcher.json switch.json switch-status.json local-strategy notice.json notice-told switch.lock proof req.json restarting.json supervisor.log preamble; do
    rm -f "$1/$name" "$1/$name".tmp* 2>/dev/null || true
  done
  rm -f "$1"/notice.taken-* 2>/dev/null || true
  rmdir "$1" 2>/dev/null || true
}

# read the command we were given, take over what the phone had chosen before an update restart (I3), and leave the first launch of any other session exactly as
# it is; 1 when this launcher cannot offer switching at all
_hmd_sw_setup() {
  local lib dir pid sid=${HMD_RESUME_SESSION_ID:-}
  lib=$(cd "${BASH_SOURCE[0]%/*}" && pwd) || return 1
  _HMD_SW_PY="$lib/hmd_session_switch.py"
  if [ ! -r "$_HMD_SW_PY" ] || ! command -v python3 >/dev/null 2>&1; then return 1; fi
  case "$_HMD_SV_BACKEND" in
    claude-code) _HMD_SW_AI=claude ;;
    cursor-cli) _HMD_SW_AI=cursor ;;
    agy|codex|grok) _HMD_SW_AI=$_HMD_SV_BACKEND ;;
    *) return 1 ;;
  esac
  _HMD_SW_DIR="$_HMD_SV_HOME/restart/$$"
  _HMD_SW_ORIGIN=$_HMD_SV_ORIGIN
  _HMD_SW_EXEC=${HMD_EXEC_BACKEND:-}
  _HMD_SW_READY=auto
  _HMD_SW_CHOICE="" _HMD_SW_ID="" _HMD_SW_TO="" _HMD_SW_FROM="" _HMD_SW_WAS="" _HMD_SW_NEW="" _HMD_SW_OLD=""
  _HMD_SW_EXPIRES=0 _HMD_SW_PROOF="" _HMD_SW_WHY="" _HMD_SW_TOLD="" _HMD_SW_LOOKED=-1000 _HMD_SW_DEADLINE=0

  # bin/heimdall applied fallback routing (apply_switch_fallback_env): this launcher's own environment sends every claude to a third party, to its end
  _HMD_SW_CLOUD=claude
  if [ "$_HMD_SV_ORIGIN" = third-party ]; then _HMD_SW_CLOUD=third-party; fi
  if _hmd_sw_routed; then
    case "${ANTHROPIC_BASE_URL:-}" in http://127.0.0.1:*|http://localhost:*|'http://[::1]:'*) _HMD_SW_CLOUD=third-party ;; esac
  fi

  set -- "$_HMD_SV_BIN" ${_HMD_SV_ARGS[@]+"${_HMD_SV_ARGS[@]}"}
  _HMD_SW_LOCAL="${lib%/*}/heimdall-local"
  if [ "$_HMD_SW_AI" = claude ]; then
    _HMD_SW_AI=$_HMD_SW_CLOUD
    if _hmd_sv_is_local "$@"; then
      _HMD_SW_AI=local
      _HMD_SW_LOCAL=$1
      shift 3
    fi
  fi
  _HMD_SW_CLAUDE=$1
  shift
  # what every choice keeps of the arguments: not the opening prompt, not which conversation, not which model
  _HMD_SW_BASE=()
  case "${1:--}" in -*) ;; *) shift ;; esac
  while [ $# -gt 0 ]; do
    case "$1" in
      --resume|--model) if [ $# -gt 1 ]; then shift; fi ;;
      --resume=*|--model=*|--continue) ;;
      *) _HMD_SW_BASE[${#_HMD_SW_BASE[@]}]=$1 ;;
    esac
    shift
  done

  # a launcher whose terminal was closed leaves its directory, and the phone side looks at each of them
  for dir in "$_HMD_SV_HOME"/restart/[1-9]*; do
    pid=${dir##*/}
    case "$pid" in *[!0-9]*) continue ;; esac
    if [ -d "$dir" ] && ! kill -0 "$pid" 2>/dev/null; then _hmd_sw_clear "$dir"; fi
  done
  if [ "$_HMD_SV_REENTRY" = 1 ]; then
    if [ -f "$_HMD_SW_DIR/switch.json" ]; then _HMD_SV_POKED=1; fi  # asked while the launcher was being replaced
  else
    rm -f "$_HMD_SW_DIR/launcher.json" "$_HMD_SW_DIR/switch.json" "$_HMD_SW_DIR/switch-status.json" "$_HMD_SW_DIR/local-strategy" \
      "$_HMD_SW_DIR/notice.json" "$_HMD_SW_DIR/notice-told" 2>/dev/null || true  # of another process that had this pid
  fi

  if [ -n "$_HMD_SV_CHOICE" ] && _HMD_SW_NEW=$(_hmd_sw plan --pid "$$" --choice "$_HMD_SV_CHOICE" ${sid:+--session "$sid"}); then
    _hmd_sw_use new
    _hmd_sw_strategy || _hmd_sv_log "the strategy of $_HMD_SV_CHOICE could not be written: local.json's is used"
  elif [ "$_HMD_SW_AI" = local ]; then
    _hmd_sw_env
  fi
}

# would a claude started now be sent to a third party? The routing file counts only in a repository the person trusts (hmd_repo_trust.sh, loaded by bin/heimdall).
_hmd_sw_routed() {
  [ "$_HMD_SW_CLOUD" = third-party ] || { [ "$(_hmd_sv_json_str "$PWD/.heimdall/fallback.json" state)" = switch ] && hmd_repo_trusted "$PWD" 2>/dev/null; }
}

# what the command of the running child gives claude for option $1, empty when nothing
_hmd_sw_given() {
  local option=$1
  set -- ${_HMD_SV_ARGS[@]+"${_HMD_SV_ARGS[@]}"}
  while [ $# -gt 1 ]; do
    if [ "$1" = "$option" ]; then printf '%s' "$2"; return 0; fi
    shift
  done
}

# launcher.json as things are now, which is what makes this session switchable; without it (this failed) the phone sees none
_hmd_sw_publish() {
  local out routed=0 model session
  if _hmd_sw_routed; then routed=1; fi
  model=$(_hmd_sw_given --model)
  session=$(_hmd_sw_given --resume)
  if ! out=$(_hmd_sw publish --pid "$$" --repo "$PWD" --ai "$_HMD_SW_AI" --child "$_HMD_SV_PID" ${_HMD_SW_CHOICE:+--choice "$_HMD_SW_CHOICE"} \
      ${_HMD_SW_ORIGIN:+--origin "$_HMD_SW_ORIGIN"} --cloud-ready "$_HMD_SW_READY" --routed "$routed" --claude "$_HMD_SW_CLAUDE" \
      ${model:+"--model=$model"} ${session:+"--session=$session"}); then
    rm -f "$_HMD_SW_DIR/launcher.json" 2>/dev/null || true
    _hmd_sv_log "switch: this session could not be published"
    return 1
  fi
  _HMD_SW_CHOICE=$(_hmd_sw_field "$out" choice)
  _HMD_SW_ORIGIN=$(_hmd_sw_field "$out" origin)
  _HMD_SW_READY=$(_hmd_sw_field "$out" cloud_ready)
}

# the variables bin/heimdall sets for the backend the next child runs on
_hmd_sw_env() {
  unset HMD_LOCAL_STRATEGY_FILE HMD_EXEC_BACKEND
  if [ "$_HMD_SW_AI" = local ]; then
    export HMD_BACKEND=local HMD_EXEC_BACKEND=claude-code HMD_LOCAL_STRATEGY_FILE="$_HMD_SW_DIR/local-strategy"
  else
    export HMD_BACKEND=claude-code
    if [ -n "$_HMD_SW_EXEC" ]; then export HMD_EXEC_BACKEND="$_HMD_SW_EXEC"; fi
  fi
}

# make the `new` or the `old` command of the swap the one _hmd_sv_start runs. It starts no process and reads no file, and only a plan that says claude is one for
# the cloud: from anything else comes the local command (I1)
_hmd_sw_use() {
  local plan=$_HMD_SW_NEW$'\n' line ai=""
  if [ "$1" = old ]; then plan=$_HMD_SW_OLD$'\n'; fi
  set --
  while [ -n "$plan" ]; do
    line=${plan%%$'\n'*}
    plan=${plan#*$'\n'}
    case "$line" in
      ai=*) ai=${line#ai=} ;;
      choice=*) _HMD_SW_CHOICE=${line#choice=} ;;
      arg=*) set -- "$@" "${line#arg=}" ;;
    esac
  done
  if [ "$ai" != claude ]; then
    _HMD_SW_AI=local
    _HMD_SV_BIN=$_HMD_SW_LOCAL
    _HMD_SV_ARGS=(run -- "$_HMD_SW_CLAUDE" "$@" ${_HMD_SW_BASE[@]+"${_HMD_SW_BASE[@]}"})
  else
    _HMD_SW_AI=$_HMD_SW_CLOUD
    _HMD_SV_BIN=$_HMD_SW_CLAUDE
    if [ "$_HMD_SW_CLOUD" = third-party ]; then  # its model is the one fallback routing pinned (ANTHROPIC_MODEL), not one of the table
      if [ "${1:-}" = --resume ]; then set -- "$1" "$2"; else set --; fi
    fi
    _HMD_SV_ARGS=("$@" ${_HMD_SW_BASE[@]+"${_HMD_SW_BASE[@]}"})
  fi
  _hmd_sw_env
}

# the strategy of the `new` command, for the gateway; nothing to do when it is not a local one
_hmd_sw_strategy() {
  local value
  value=$(_hmd_sw_field "$_HMD_SW_NEW" strategy)
  [ -z "$value" ] || _hmd_sw strategy --pid "$$" --value "$value"
}

_hmd_sw_status() { _hmd_sw status --pid "$$" --id "$_HMD_SW_ID" --choice "$_HMD_SW_TO" --state "$@"; }

_hmd_sw_notice() { _hmd_sw notice --pid "$$" --from "$1" --to "$_HMD_SW_TO" --outcome "$2" ${3:+--reason "$3"}; }

_hmd_sw_stop_proof() {
  if [ -n "$_HMD_SW_PROOF" ] && kill -0 "$_HMD_SW_PROOF" 2>/dev/null; then kill -TERM "$_HMD_SW_PROOF" 2>/dev/null || true; fi
  _HMD_SW_PROOF=""
  rm -f "$_HMD_SW_DIR/proof" 2>/dev/null || true  # what it may still write goes into no other proof's file
}

# the request is over
_hmd_sw_end() {
  _hmd_sw_stop_proof
  _HMD_SW_STATE=""
  _hmd_sv_log "switch $_HMD_SW_ID to $_HMD_SW_TO: $1${2:+ ($2)}"
  _hmd_sw conclude --pid "$$" --id "$_HMD_SW_ID" --choice "$_HMD_SW_TO" --outcome "$1" ${2:+--reason "$2"} || _hmd_sv_log "switch $_HMD_SW_ID: its end could not be recorded"
}

# it failed and the session goes on as it is. The notice is for the session's hook only: claude is on the screen
_hmd_sw_fail() {
  local reason=$1
  if [ -z "$reason" ]; then
    case "$_HMD_SW_TO" in local:*) reason=local-start-failed ;; *) reason=cloud-probe-failed ;; esac
  fi
  _hmd_sw_notice "$_HMD_SW_CHOICE" failed "$reason" >/dev/null || true
  _hmd_sw_end failed "$reason"
}

# one look at the phone's request: 0 while a switch is in hand (an update restart waits for its end), 1 when there is nothing to do
_hmd_sw_serve() {
  local poked=$_HMD_SV_POKED look=0
  case "$_HMD_SW_AI" in claude|local|third-party) ;; *) return 1 ;; esac
  case "$_HMD_SW_STATE" in
    leaving|starting|stopping|restoring) _hmd_sw_watch; return 0 ;;
    '') if [ "$poked" != 1 ] || [ ! -f "$_HMD_SW_DIR/switch.json" ]; then return 1; fi ;;
  esac
  if [ "$poked" = 1 ] || [ $((SECONDS - _HMD_SW_LOOKED)) -ge "$_HMD_SV_POLL" ]; then
    look=1
    _HMD_SW_LOOKED=$SECONDS
    _HMD_SV_POKED=0
    _hmd_sw_take
  fi
  if [ "$_HMD_SW_STATE" = preparing ]; then
    _hmd_sw_proved
    if [ "$_HMD_SW_STATE" = waiting ]; then look=1; fi
  fi
  if [ "$_HMD_SW_STATE" = waiting ] && [ "$look" = 1 ]; then
    case "$_HMD_SW_AI:$_HMD_SW_TO" in local:local:*) _hmd_sw_live ;; *) _hmd_sw_swap ;; esac
  fi
  if [ -n "$_HMD_SW_STATE" ]; then return 0; fi
  if [ "$poked" = 1 ]; then _HMD_SV_POKED=1; fi  # it may have been the Stop hook's
  return 1
}

# read the request. The one in hand goes on; a cancel, the end of its time or a newer request ends it. One that cannot be read is no reason to go on or to
# stop: nothing is swapped without reading it (_hmd_sw_wanted), and it ends when its time is over
_hmd_sw_take() {
  local out id
  if ! out=$(_hmd_sw request --pid "$$"); then
    if [ -n "$_HMD_SW_STATE" ] && [ "$(date +%s)" -ge "$_HMD_SW_EXPIRES" ]; then _hmd_sw_end expired; fi
    return 0
  fi
  id=$(_hmd_sw_field "$out" id)
  if [ "$(_hmd_sw_field "$out" cancel)" = 1 ]; then
    _hmd_sw_stop_proof
    _HMD_SW_STATE=""
    _hmd_sw cancel --pid "$$" --id "$id" || true
    return 0
  fi
  if [ -z "$_HMD_SW_STATE" ] || [ "$id" != "$_HMD_SW_ID" ]; then
    _hmd_sw_stop_proof
    _HMD_SW_ID=$id
    _HMD_SW_TO=$(_hmd_sw_field "$out" choice)
    _HMD_SW_CONFIRMED=$(_hmd_sw_field "$out" confirm)
    _HMD_SW_EXPIRES=$(_hmd_sw_field "$out" expires_at)
    _HMD_SW_TOLD=""
    if [ "$(_hmd_sw_field "$out" expired)" != 1 ]; then _hmd_sw_prove; fi
  fi
  if [ "$(_hmd_sw_field "$out" expired)" = 1 ]; then _hmd_sw_end expired; fi
}

# prove the target in the background, without a terminal. The job is disowned: bash would write `Terminated` over the TUI for one that we stop
_hmd_sw_prove() {
  _HMD_SW_STATE=preparing
  _hmd_sw_status preparing || true
  _hmd_sw_publish || true  # fallback routing as it is now
  HEIMDALL_HOME="$_HMD_SV_HOME" python3 -I -B "$_HMD_SW_PY" preflight --pid "$$" --choice "$_HMD_SW_TO" --id "$_HMD_SW_ID" --claude "$_HMD_SW_CLAUDE" \
    --local-bin "$_HMD_SW_LOCAL" > "$_HMD_SW_DIR/proof" 2>/dev/null </dev/null &
  _HMD_SW_PROOF=$!
  disown "$_HMD_SW_PROOF" 2>/dev/null || true
}

_hmd_sw_proved() {
  local out=""
  if [ -n "$_HMD_SW_PROOF" ] && kill -0 "$_HMD_SW_PROOF" 2>/dev/null; then return 0; fi
  _HMD_SW_PROOF=""  # it ended, and its pid may be anybody's soon
  out=$(cat "$_HMD_SW_DIR/proof" 2>/dev/null) || out=""
  if [ "$(_hmd_sw_field "$out" ok)" != 1 ]; then
    _hmd_sw_fail "$(_hmd_sw_field "$out" reason)"
    return 0
  fi
  _HMD_SW_STATE=waiting
}

# may claude be ended now? 0 only for the gate's SAFE; the reason of a no is left in _HMD_SW_WHY, the conversation in _HMD_SW_SID
_hmd_sw_safe() {
  local out rc=0
  _HMD_SW_WHY=signal-unreadable
  out=$(_hmd_sw session --child "$_HMD_SV_PID") || return 1
  _HMD_SW_SID=$(_hmd_sw_field "$out" session)
  out=$(HMD_RESTART_SESSIONS_DIR="${HMD_RESTART_SESSIONS_DIR:-${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}/sessions}" \
    "$_HMD_SV_GATE" --for switch --pid "$(_hmd_sw_field "$out" pid)" 2>/dev/null </dev/null) || rc=$?
  case "$out" in 'UNSAFE '*) _HMD_SW_WHY=${out#UNSAFE } ;; esac
  [ "$rc" -eq 0 ] && [ "$out" = SAFE ]
}

# not now: tell the phone why, when that changes
_hmd_sw_blocked() {
  if [ "$_HMD_SW_WHY" = "$_HMD_SW_TOLD" ]; then return 0; fi
  _HMD_SW_TOLD=$_HMD_SW_WHY
  _hmd_sw_status queued --blocked "$_HMD_SW_WHY" || true
}

# is the target still possible: fallback routing, consent, the size of the conversation, the local server, all as they are now
_hmd_sw_still() {
  local out
  _hmd_sw_publish || true
  if out=$(_hmd_sw check --pid "$$" --choice "$_HMD_SW_TO"); then return 0; fi
  _hmd_sw_fail "$(_hmd_sw_field "$out" reason)"
  return 1
}

# say `switching`, after which the phone can ask for nothing else, and then look whether it did before
_hmd_sw_wanted() {
  local out
  if ! _hmd_sw_status switching; then return 1; fi
  if out=$(_hmd_sw request --pid "$$") \
     && [ "$(_hmd_sw_field "$out" id) $(_hmd_sw_field "$out" cancel) $(_hmd_sw_field "$out" expired)" = "$_HMD_SW_ID 0 0" ]; then return 0; fi
  _hmd_sw_status queued || true
  _HMD_SW_TOLD=""
  _HMD_SW_LOOKED=-1000
  return 1
}

# the child runs on what `new` says, and it may still end late, by a TERM that we gave up on: that is what comes back then, not what had run before it
_hmd_sw_settle() {
  _HMD_SW_OLD=$_HMD_SW_NEW
  _HMD_SW_WAS=$_HMD_SW_TO
}

# between the local models: the next request is answered by the new strategy
_hmd_sw_live() {
  local from=$_HMD_SW_CHOICE sid
  _hmd_sw_still || return 0
  sid=$(_hmd_sw_field "$(_hmd_sw session --child "$_HMD_SV_PID")" session)
  _HMD_SW_SID=${sid:-$_HMD_SW_SID}
  _HMD_SW_NEW=$(_hmd_sw plan --pid "$$" --choice "$_HMD_SW_TO" ${_HMD_SW_SID:+--session "$_HMD_SW_SID"} --back 1) || { _hmd_sw_fail ""; return 0; }
  _hmd_sw_wanted || return 0
  _hmd_sw_strategy || { _hmd_sw_fail ""; return 0; }
  _hmd_sw_settle
  _HMD_SW_CHOICE=$_HMD_SW_TO
  _HMD_SV_CHOICE=$_HMD_SW_TO
  _hmd_sw_publish || true
  _hmd_sw_notice "$from" done >/dev/null || true
  _hmd_sw_end done
}

# would the `new` or the `old` command be started, and is everything there that it needs? claude ends at once without its plugin or its preamble (2.1.358), and
# `--help` of the local backend loads all that its `run` does. In a subshell: nothing of the command takes hold
_hmd_sw_complete() (
  _HMD_SW_STATE=leaving
  _hmd_sw_use "$1"
  _hmd_sv_allowed "$_HMD_SV_BIN" ${_HMD_SV_ARGS[@]+"${_HMD_SV_ARGS[@]}"} 2>/dev/null || exit 1
  command -v "$_HMD_SW_CLAUDE" >/dev/null 2>&1 || exit 1
  if [ "$_HMD_SW_AI" = local ]; then "$_HMD_SV_BIN" --help >/dev/null 2>&1 </dev/null || exit 1; fi
  set -- ${_HMD_SV_ARGS[@]+"${_HMD_SV_ARGS[@]}"}
  while [ $# -gt 1 ]; do
    case "$1" in
      --plugin-dir) [ -d "$2" ] || exit 1 ;;
      --append-system-prompt-file) [ -f "$2" ] && [ -r "$2" ] || exit 1 ;;
    esac
    shift
  done
)

# the swap up to its TERM: two SAFE answers HMD_RESTART_RECHECK_S apart, with everything that can still fail in between. Unlike an update restart it runs no
# `heimdall-checkpoint write`: that also writes .planning/settings.json, which a switch never changes (I8), and claude's own SessionEnd hook, which runs when our
# TERM ends it, saves a checkpoint anyway
_hmd_sw_swap() {
  local sid
  if ! _hmd_sw_safe; then _hmd_sw_blocked; return 0; fi
  sid=$_HMD_SW_SID
  sleep "$_HMD_SV_RECHECK" || true
  _HMD_SW_NEW=$(_hmd_sw plan --pid "$$" --choice "$_HMD_SW_TO" --session "$sid") || { _hmd_sw_fail ""; return 0; }
  _HMD_SW_OLD=$(_hmd_sw plan --pid "$$" --choice "$_HMD_SW_CHOICE" --session "$sid" --back 1) || { _hmd_sw_fail ""; return 0; }
  _hmd_sw_strategy || { _hmd_sw_fail ""; return 0; }
  _hmd_sw_still || return 0
  if ! _hmd_sw_complete new || ! _hmd_sw_complete old; then _hmd_sw_fail start-failed; return 0; fi
  if ! _hmd_sw_safe; then _hmd_sw_blocked; return 0; fi
  if [ "$_HMD_SW_SID" != "$sid" ]; then return 0; fi  # /clear since the first answer: another conversation, both commands anew
  _hmd_sw_wanted || return 0
  _hmd_sv_log "switch $_HMD_SW_ID: claude below $_HMD_SV_PID, session $sid, $_HMD_SW_CHOICE -> $_HMD_SW_TO"
  if ! kill -TERM "$_HMD_SV_PID" 2>/dev/null; then
    _HMD_SW_STATE=""  # gone already: the person's /exit won the race, and that is a normal exit
    return 0
  fi
  _HMD_SV_TERMED=""
  _HMD_SW_TERMED=$_HMD_SV_PID
  _HMD_SW_FROM=$_HMD_SW_CHOICE
  _HMD_SW_WAS=$_HMD_SV_CHOICE
  rm -f "$HMD_RESTART_DIR/req.json" 2>/dev/null || true  # an update restart asked for this child; the next one's Stop asks again
  _HMD_SW_STATE=leaving
  _HMD_SW_DEADLINE=$((SECONDS + _HMD_SV_TERM_WAIT))
}

# has the child's claude a session that answers? `waiting` is a dialog, so it is not one
_hmd_sw_ready() {
  local out
  out=$(_hmd_sw session --child "$_HMD_SV_PID") || return 1
  case "$(_hmd_sw_field "$out" status)" in idle|busy|shell) return 0 ;; esac
  return 1
}

# the time a claude started from this plan has to get ready
_hmd_sw_wait_ready() {
  local secs
  secs=$(_hmd_sw_field "$1" ready_timeout)
  _HMD_SW_DEADLINE=$((SECONDS + $(_hmd_sv_secs HMD_SWITCH_READY_S "${secs:-180}")))
}

# one look at a swap that is under way, while the child it waits for is still there
_hmd_sw_watch() {
  case "$_HMD_SW_STATE" in
    starting|restoring)
      if _hmd_sw_ready; then
        if [ "$_HMD_SW_STATE" = starting ]; then _hmd_sw_end done; fi
        _HMD_SW_STATE=""
        _HMD_SV_POKED=1  # a request that came meanwhile has had its signal
        return 0
      fi ;;
  esac
  if [ "$SECONDS" -lt "$_HMD_SW_DEADLINE" ]; then return 0; fi
  case "$_HMD_SW_STATE" in
    leaving) _hmd_sw_fail term-ignored ;;
    stopping) _hmd_sw_settle; _hmd_sw_fail term-ignored ;;
    restoring) _HMD_SW_STATE="" _HMD_SV_POKED=1 ;;
    starting)
      _hmd_sv_log "switch $_HMD_SW_ID: the new claude did not get ready"
      if kill -TERM "$_HMD_SV_PID" 2>/dev/null; then _HMD_SW_TERMED=$_HMD_SV_PID; fi
      _HMD_SW_STATE=stopping
      _HMD_SW_DEADLINE=$((SECONDS + _HMD_SV_TERM_WAIT)) ;;
  esac
}

# the child ended with status $1: 0 when the switch has put the next one in its place, 1 when this end has nothing to do with it
_hmd_sw_ended() {
  case "$_HMD_SW_STATE" in
    leaving) _hmd_sw_forward ;;
    starting) _hmd_sw_back start-failed ;;
    stopping) _hmd_sw_back ready-timeout ;;
    *)
      if [ "$_HMD_SW_TERMED" != "$_HMD_SV_PID" ] || [ "$1" -ne 143 ]; then return 1; fi
      _hmd_sw_back ;;
  esac
}

# the old child is gone: the new command, once. If it fails the previous one comes back, so it gets no `--continue` and no fresh start of its own
_hmd_sw_forward() {
  _hmd_sv_tty_restore
  _hmd_sw_use new
  _HMD_SV_CHOICE=$_HMD_SW_TO
  _HMD_SW_TERMED=""
  _HMD_SV_RESUMING=0
  _hmd_sw_notice "$_HMD_SW_FROM" done || true
  _hmd_sv_start
  _HMD_SW_STATE=starting
  _hmd_sw_wait_ready "$_HMD_SW_NEW"
}

# the way back is on the model that was running. Without --model claude goes on with the one that the conversation's last answer was asked of, so what the plan says
# is out of date once the child that just ended has answered: the new claude's model is in the conversation then, and the one before it has to be named; or, with no
# $1, the running one's own is, whatever that was started with. When this cannot be told the plan stays as it is
_hmd_sw_exact() {
  local model
  if ! _hmd_sw answered --pid "$$" --session "$_HMD_SW_SID"; then return 0; fi
  if [ -z "$1" ]; then _HMD_SW_OLD=${_HMD_SW_OLD%%$'\n'arg=--model$'\n'*}; return 0; fi
  model=$(_hmd_sw_field "$_HMD_SW_OLD" restores)
  if [ -n "$model" ]; then _HMD_SW_OLD=$_HMD_SW_OLD$'\n'arg=--model$'\n'arg=$model; fi
}

# the previous command, on the same conversation: the new one failed ($1 says how), or a TERM that we had given up on took effect after all (no $1)
_hmd_sw_back() {
  local reason=${1:-}
  _hmd_sw_stop_proof
  _hmd_sv_tty_restore
  _hmd_sw_exact "$reason"
  _hmd_sw_use old
  _HMD_SV_CHOICE=$_HMD_SW_WAS
  _HMD_SW_TERMED=""
  _HMD_SV_LEVEL=resume
  _HMD_SV_RESUMING=0
  case " ${_HMD_SV_ARGS[*]} " in *' --resume '*) _HMD_SV_RESUMING=1 ;; esac
  if [ -n "$reason" ]; then
    _hmd_sw_notice "$_HMD_SW_FROM" rolled-back "$reason" || true
  else
    printf '[heimdall] claude ended late, after the phone switch had been given up - back on %s, same conversation\n' "$_HMD_SW_CHOICE"
  fi
  _hmd_sv_start
  if [ -n "$reason" ]; then _hmd_sw_end rolled-back "$reason"; fi
  _HMD_SW_STATE=restoring
  _hmd_sw_wait_ready "$_HMD_SW_OLD"
}

# before the exec of an update restart: the choice and the origin go with it (I3), and the launcher is asked for the right backend in its own words, so that one
# whose library is missing or broken still cannot start a local session anywhere else (I2). A session that started local comes back through the local
# launch, whatever it runs now: that one never applies fallback routing, and what goes wrong there stays on this machine
_hmd_sw_carry() {
  local to=claude-code keep=""
  rm -f "$_HMD_SW_DIR/launcher.json" 2>/dev/null || true
  _hmd_sw_stop_proof
  export HMD_SWITCH_ORIGIN="$_HMD_SW_ORIGIN"
  if [ -z "$_HMD_SV_CHOICE" ]; then return 0; fi
  export HMD_SWITCH_CHOICE="$_HMD_SV_CHOICE"
  case "$_HMD_SV_CHOICE $_HMD_SW_ORIGIN" in local:*|*' local') to=local ;; esac
  set -- ${ORIG_ARGV[@]+"${ORIG_ARGV[@]}"}
  while [ $# -gt 0 ]; do
    case "$1" in
      --skip-creds) keep=$1 ;;
      -b|--backend|via) if [ $# -gt 1 ]; then shift; fi ;;
      -b=*|--backend=*) ;;
      *) break ;;
    esac
    shift
  done
  ORIG_ARGV=(--backend "$to" ${keep:+"$keep"} "$@")
  export HMD_BACKEND="$to"
}

# the launcher ends, with the last child's status $1. The command it prints names the backend, so a saved default (settings.json, ai-backend) cannot send the
# conversation anywhere else; bin/heimdall resumes a conversation id as it is
_hmd_sw_over() {
  local via="via claude-code "
  rm -f "$_HMD_SW_DIR/launcher.json" 2>/dev/null || true
  _hmd_sw_stop_proof
  if [ "$_HMD_SW_STATE" = restoring ] && [ "$1" -ne 0 ] && [ -n "$_HMD_SV_PID" ]; then  # without a pid _hmd_sv_allowed has said it
    if [ "$_HMD_SW_AI" = local ]; then via="via local "; fi
    printf '[heimdall] the session could not be brought back (exit %s). The conversation is kept: hmd %s--resume %s\n' "$1" "$via" "$_HMD_SW_SID"
  fi
  _hmd_sw_clear "$_HMD_SW_DIR"
}
