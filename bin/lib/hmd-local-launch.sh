#!/usr/bin/env bash
# hmd-local-launch.sh — what bin/heimdall needs for the `local` backend (`hmd via local`). Functions only: sourcing it runs nothing.
# `local` is claude itself, with every model call answered by models on this machine through bin/heimdall-local's loopback gateway.

_hmd_is_local_backend() { [ "${HMD_BACKEND:-claude-code}" = "local" ]; }

# hmd_local_activate <plugin_dir> — once the backend is known to be local, every claude this launcher starts runs behind the gateway:
# the two interactive launches (hmd_supervised_claude) and the print launch (_HMD_CLAUDE_RUN, used by capture_and_emit_usage).
hmd_local_activate() {
  _HMD_LOCAL_BIN="$1/bin/heimdall-local"
  _HMD_CLAUDE_RUN=("$_HMD_LOCAL_BIN" run -- claude)
  hmd_supervised_claude() { hmd_supervised_launch claude-code "$_HMD_LOCAL_BIN" run -- "${HMD_CLAUDE_BIN:-claude}" "$@"; }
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
