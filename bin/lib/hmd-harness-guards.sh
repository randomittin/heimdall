#!/usr/bin/env bash
# hmd-harness-guards.sh — shared pre/post harness guards across ALL backends
# (claude-code, agy, cursor-cli, codex, grok):
#   1. Backend name normalization (hmd_normalize_backend).
#   2. Prompt secret blocking before transmission (hmd_guard_prompt_secrets).
#   3. Credential isolation / --skip-creds scrubbing (hmd_skip_creds_env).
#   4. Post-run changed-file stub & incomplete-code gate (hmd_guard_changed_stubs).
#
# Reuses bin/heimdall-secret-filter and bin/lib/heimdall-stub-patterns.sh directly
# so rules never duplicate across backends. Bash 3.2 compatible.

hmd_normalize_backend() {
  case "${1:-claude-code}" in
    claude|claude-code|"")          printf 'claude-code' ;;
    agy|antigravity)                printf 'agy' ;;
    cursor|cursor-agent|cursor-cli) printf 'cursor-cli' ;;
    codex|openai)                   printf 'codex' ;;
    grok|xai)                       printf 'grok' ;;
    api)                            printf 'api' ;;
    *)                              printf '%s' "$1" ;;
  esac
}

# Backend ID -> heimdall-wrap tool token (used when persisting wrap-default).
hmd_backend_to_wrap_tool() {
  case "$(hmd_normalize_backend "${1:-}")" in
    claude-code) printf 'claude' ;;
    cursor-cli)  printf 'cursor' ;;
    agy)         printf 'agy' ;;
    codex)       printf 'codex' ;;
    grok)        printf 'grok' ;;
    *)           printf '' ;;
  esac
}

# Isolate cross-provider credentials and honor --skip-creds / HMD_SKIP_CREDS=1.
hmd_skip_creds_env() {
  local backend skip_creds="${2:-${HMD_SKIP_CREDS:-0}}" keep_route=0
  backend="$(hmd_normalize_backend "${1:-claude-code}")"
  # On the local backend, and inside a local session, ANTHROPIC_BASE_URL and its token are hmd's own loopback gateway: removing them
  # would send the next claude to the cloud.
  if [ "$backend" = "local" ] || [ -n "${HMD_LOCAL_SESSION_URL:-}" ]; then keep_route=1; fi
  if [ "$backend" != "claude-code" ] && [ "$keep_route" = 0 ]; then
    unset ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN
  fi
  if [ "$skip_creds" = "1" ]; then
    if [ "$keep_route" = 0 ]; then unset ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL; fi
    unset ANTHROPIC_API_KEY \
          CLAUDE_CODE_OAUTH_TOKEN OPENAI_API_KEY GEMINI_API_KEY GOOGLE_API_KEY \
          CURSOR_API_KEY XAI_API_KEY GROK_API_KEY GH_TOKEN GITHUB_TOKEN \
          AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN \
          HEIMDALL_PR_BOT_TOKEN HEIMDALL_GH_APP_PRIVATE_KEY HEIMDALL_GH_APP_ID
  fi
}

# Scan task text with the detector a typed prompt goes through (bin/heimdall-secret-filter) before any CLI transmits it. It keeps no
# pattern list of its own: a second one would fall behind the detector.
# Returns 0 when clean (or HMD_SECRET_FILTER=off), 2 when a raw secret is blocked or the text could not be checked.
hmd_guard_prompt_secrets() {
  local plugin_dir="$1" prompt_text="$2"
  [ "${HMD_SECRET_FILTER:-on}" = "off" ] && return 0
  [ -n "$prompt_text" ] || return 0
  local filter="$plugin_dir/bin/heimdall-secret-filter"
  if [ ! -x "$filter" ]; then
    printf 'heimdall: %s is missing, so this task was not checked for keys\n' "$filter" >&2
    return 0
  fi

  local findings rc=0
  findings="$(printf '%s' "$prompt_text" | "$filter" scan 2>/dev/null)" || rc=$?
  [ "$rc" -eq 0 ] && return 0
  if [ -z "$findings" ]; then
    printf 'BIFROST — Heimdall could not check this task for keys, so it was not sent.\n' >&2
    printf '(HMD_SECRET_FILTER=off sends it unchecked.)\n' >&2
    return 2
  fi

  local first_ref count repo_root vault
  count="$(printf '%s\n' "$findings" | wc -l | tr -d ' ')"
  first_ref="$(printf '%s\n' "$findings" | head -1 | cut -f2)"
  repo_root="${HEIMDALL_REPO_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
  vault="${HEIMDALL_HOME:-$repo_root/.heimdall}/secret-vault.ndjson"

  {
    printf 'BIFROST — Heimdall blocked a credential paste before dispatch. Nothing was sent.\n\n'
    printf '%s credential-shaped value(s) detected in task prompt; stored locally (0600) in:\n  %s\n\n' "$count" "$vault"
    printf '%s\n' "$findings" | awk -F'\t' '{ printf "  %-22s %-20s %s\n", $2, $1, $3 }'
    printf '\nRe-run with %s in your prompt, or inject cleanly via:\n' "$first_ref"
    printf "  bin/heimdall-secret-filter exec '%s' MY_ENV_VAR -- hmd ...\n" "$first_ref"
    printf 'Better: save it in .env (hidden input) and name it in the task, never its value:\n'
    printf '  hmd secret set NAME     then: hmd secret run NAME -- <command>\n'
    printf '(Pass HMD_SECRET_FILTER=off only if you intentionally want raw transmission.)\n'
  } >&2
  return 2
}

# Capture dirty/untracked repo paths before a run so post-run stub checks scope cleanly.
hmd_snapshot_dirty_paths() {
  local work_dir="$1" out_file="$2"
  : > "$out_file"
  git -C "$work_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  {
    git -C "$work_dir" diff --name-only HEAD 2>/dev/null || true
    git -C "$work_dir" ls-files --others --exclude-standard 2>/dev/null || true
  } | sort -u > "$out_file"
}

# Scan files created or modified by this run against bin/lib/heimdall-stub-patterns.sh.
# Returns 0 when clean/exempt, 2 when stub or incomplete code landed.
hmd_guard_changed_stubs() {
  local plugin_dir="$1" work_dir="$2" base_sha="${3:-}" pre_dirty="${4:-}"
  [ "${HEIMDALL_SKIP_STUB_GATE:-0}" = "1" ] && return 0
  local stub_lib="$plugin_dir/bin/lib/heimdall-stub-patterns.sh"
  [ -r "$stub_lib" ] || return 0
  git -C "$work_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0

  # shellcheck source=lib/heimdall-stub-patterns.sh
  . "$stub_lib" 2>/dev/null || return 0
  command -v heimdall_stub_match >/dev/null 2>&1 || return 0

  local head_now; head_now="$(git -C "$work_dir" rev-parse HEAD 2>/dev/null || true)"
  local cand_list
  cand_list="$(mktemp "${TMPDIR:-/tmp}/hmd-stub-cand.XXXXXX" 2>/dev/null || true)"
  [ -n "$cand_list" ] || return 0

  {
    if [ -n "$base_sha" ] && [ -n "$head_now" ] && [ "$base_sha" != "$head_now" ]; then
      git -C "$work_dir" diff --name-only "$base_sha" "$head_now" 2>/dev/null || true
    fi
    git -C "$work_dir" diff --name-only HEAD 2>/dev/null || true
    git -C "$work_dir" ls-files --others --exclude-standard 2>/dev/null || true
  } | sort -u > "$cand_list"

  local hits="" rel full shape
  while IFS= read -r rel || [ -n "$rel" ]; do
    [ -n "$rel" ] || continue
    # Skip files that were already dirty before this invocation (unless committed during run).
    if [ -n "$pre_dirty" ] && [ -f "$pre_dirty" ] && [ "$base_sha" = "$head_now" ]; then
      if grep -Fqx "$rel" "$pre_dirty" 2>/dev/null; then
        continue
      fi
    fi
    full="$work_dir/$rel"
    [ -f "$full" ] || continue
    if command -v heimdall_stub_exempt_path >/dev/null 2>&1 && heimdall_stub_exempt_path "$rel"; then
      continue
    fi
    shape="$(heimdall_stub_match < "$full" 2>/dev/null || true)"
    if [ -n "$shape" ]; then
      hits="${hits}${hits:+$'\n'}  - ${rel}: ${shape}"
    fi
  done < "$cand_list"
  rm -f "$cand_list" 2>/dev/null || true

  if [ -n "$hits" ]; then
    {
      printf '🛑 BIFRÖST — Heimdall blocked stub / incomplete code after backend run:\n'
      printf '%s\n' "$hits"
      printf 'Finish every stub/placeholder completely before shipping (HEIMDALL_SKIP_STUB_GATE=1 to bypass).\n'
    } >&2
    return 2
  fi
  return 0
}
