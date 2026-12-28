#!/usr/bin/env bash
# hmd-local-launch.sh — what bin/heimdall needs for the `local` backend (`hmd via local`). Functions only: sourcing it runs nothing.
# `local` is claude itself, with every model call answered by models on this machine through bin/heimdall-local's loopback gateway.

# hmd_local_activate <plugin_dir> — once the backend is known to be local: _HMD_LOCAL_BIN, and the print launch (_HMD_CLAUDE_RUN, used by
# capture_and_emit_usage) goes behind the gateway. bin/heimdall redirects its interactive launches itself.
hmd_local_activate() {
  _HMD_LOCAL_BIN="$1/bin/heimdall-local"
  _HMD_CLAUDE_RUN=("$_HMD_LOCAL_BIN" run -- claude)
}

# hmd_local_guard <args...> — local backend only: exits 3 for a subcommand that would start a model, or send a credential, by a route
# of its own instead of through the gateway. Returns for everything else.
hmd_local_guard() {
  local name="${1:-}" verb="${2:-}" tool="" arg refuse=0
  case "$name" in
    queue)
      if [ "$verb" = drain ]; then case "${3:-}" in -h|--help) ;; *) refuse=1; name="queue drain" ;; esac; fi ;;
    rr)
      case "$verb" in ''|status|-h|--help) ;; *) refuse=1; for arg in "${@:2}"; do [ "$arg" != --dry-run ] || refuse=0; done ;; esac ;;
    connect)
      refuse=1
      if [ $# -eq 2 ]; then case "$verb" in status|--status|-h|--help) refuse=0 ;; esac; fi ;;
    caveman-eval)
      for arg in "${@:2}"; do [ "$arg" != refresh ] || { refuse=1; name="caveman-eval refresh"; }; done
      for arg in "${@:2}"; do case "$arg" in --dry-run|-h|--help) refuse=0 ;; esac; done ;;
    route)
      case "$verb" in
        ''|help|-h|--help|--url|--status) ;;
        claude) [ -n "${HMD_LOCAL_SESSION_URL:-}" ] || refuse=1; name="route claude" ;;  # in a session it gets --settings
        *) refuse=1; name="route $verb" ;;
      esac ;;
    wrap)
      for arg in "${@:2}"; do
        case "$arg" in --no-launch|-h|--help) return 0 ;; -*) ;; *) [ -n "$tool" ] || tool="$arg" ;; esac
      done
      case "$tool" in claude|status) ;; *) refuse=1; name="wrap${tool:+ $tool}" ;; esac ;;
    agy-sidecar)
      case "$verb" in ''|sweep|-h|--help) ;; *) refuse=1; name="agy-sidecar $verb" ;; esac ;;
    app)
      case "$verb" in ''|status|disconnect|doctor|identity|help|-h|--help) ;; *) refuse=1; name="app $verb" ;; esac ;;
    dash)
      case "$verb" in ''|pending|ls|show|decline|help|-h|--help) ;; *) refuse=1; name="dash $verb" ;; esac ;;
    ui)
      case "$verb" in -h|--help) ;; *) refuse=1 ;; esac ;;
  esac
  [ "$refuse" = 1 ] || return 0
  printf 'hmd: "%s" does not run on the local backend: it could reach a cloud model or send a credential. Nothing was started.\n' "$name" >&2
  printf '     Run it %sas: hmd via claude-code %s ...\n' "${HMD_LOCAL_SESSION_URL:+outside this local session, }" "$name" >&2
  exit 3
}

# hmd_local_team_line <plugin_dir> <work_dir> <permission_flag> [task_file] — the line a team pane types. Uses the launcher's shell_quote.
hmd_local_team_line() {
  printf 'cd %s && %s run -- claude --agent heimdall %s --plugin-dir %s' \
    "$(shell_quote "$2")" "$(shell_quote "$1/bin/heimdall-local")" "$3" "$(shell_quote "$1")"
  if [ -n "${4:-}" ]; then
    # shellcheck disable=SC2016  # the $( ) is typed into the pane's shell, not expanded here
    printf ' -- "$(cat %s; rm -f %s)"' "$(shell_quote "$4")" "$(shell_quote "$4")"
  fi
}

# hmd_local_goal_note — why goal mode stays off.
hmd_local_goal_note() {
  printf "  \033[38;2;255;200;80m▸ Goal mode is off on the local backend: its completion check is a judgment, and judgment never runs on local models\033[0m\n"
}
