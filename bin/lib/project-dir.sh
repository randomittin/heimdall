#!/usr/bin/env bash
# project-dir.sh — shared helpers for generic-root isolation, auto git init,
# safe project naming, and pending-rename tracking.
#
# Bash 3.2 compatible (macOS /bin/bash). Safe under `set -euo pipefail`.

# Print the physical path of an existing directory (resolving symlinks via pwd -P).
hmd_phys_dir() {
  local d="${1:-}"
  [ -n "$d" ] && [ -d "$d" ] || return 1
  ( cd "$d" 2>/dev/null && pwd -P )
}

# Return 0 iff DIR is one of the protected generic roots:
#   ~, ~/Downloads, ~/Desktop, ~/Documents, /tmp (/private/tmp), /
# Exact directory match only (subdirectories like ~/Downloads/my-app return 1).
hmd_is_generic_root() {
  local dir="${1:-}" phys="" tmp_phys="" home_phys="" sub="" sub_phys=""
  phys="$(hmd_phys_dir "$dir")" || return 1

  [ "$phys" = "/" ] && return 0

  tmp_phys="$(hmd_phys_dir "/tmp" 2>/dev/null || printf '/tmp')"
  if [ "$phys" = "/tmp" ] || [ "$phys" = "/private/tmp" ] || [ "$phys" = "$tmp_phys" ]; then
    return 0
  fi

  if [ -n "${HOME:-}" ]; then
    home_phys="$(hmd_phys_dir "$HOME" 2>/dev/null || printf '%s' "${HOME%/}")"
    [ -n "$home_phys" ] || home_phys="/"
    [ "$phys" = "$home_phys" ] && return 0

    for sub in Downloads Desktop Documents; do
      if [ -d "$HOME/$sub" ]; then
        sub_phys="$(hmd_phys_dir "$HOME/$sub" 2>/dev/null || true)"
      else
        if [ "$home_phys" = "/" ]; then
          sub_phys="/$sub"
        else
          sub_phys="$home_phys/$sub"
        fi
      fi
      if [ -n "$sub_phys" ] && [ "$phys" = "$sub_phys" ]; then
        return 0
      fi
    done
  fi

  return 1
}

# Resolve a safe base directory for creating a new project folder from DIR.
# If DIR is `/`, never write into `/`; fall back to $HOME/Downloads (if writable) or $HOME.
hmd_safe_generic_base() {
  local dir="${1:-}" phys=""
  phys="$(hmd_phys_dir "$dir")" || return 1
  if [ "$phys" = "/" ]; then
    if [ -n "${HOME:-}" ] && [ -d "$HOME/Downloads" ] && [ -w "$HOME/Downloads" ]; then
      hmd_phys_dir "$HOME/Downloads"
      return $?
    fi
    if [ -n "${HOME:-}" ] && [ -d "$HOME" ] && [ -w "$HOME" ]; then
      hmd_phys_dir "$HOME"
      return $?
    fi
    return 1
  fi
  printf '%s\n' "$phys"
}

# Validate a project / directory name (no traversal, no slashes, no whitespace, no leading - or .).
hmd_validate_project_name() {
  local name="${1:-}"
  [ -n "$name" ] || return 1
  case "$name" in
    .|..|*/*|*\\*|*..*|*[![:alnum:]._-]*) return 1 ;;
    -*|.*) return 1 ;;
  esac
  if [ "${#name}" -gt 128 ]; then
    return 1
  fi
  return 0
}

# Print the default timestamped project folder name: hmd-project-<YYYYMMDD-HHMM>.
hmd_default_project_name() {
  printf 'hmd-project-%s\n' "$(date +%Y%m%d-%H%M)"
}

# Atomically create a unique project directory under PARENT using PREFIX (or default name).
# Appends -2, -3, ... on collision without ever clobbering an existing entry.
hmd_mkdir_unique_project() {
  local parent="${1:-}" prefix="${2:-}" target="" n=2
  [ -n "$parent" ] || return 1
  [ -n "$prefix" ] || prefix="$(hmd_default_project_name)"
  mkdir -p "$parent" 2>/dev/null || return 1
  target="$parent/$prefix"
  while true; do
    if mkdir "$target" 2>/dev/null; then
      hmd_phys_dir "$target" 2>/dev/null || printf '%s\n' "$target"
      return 0
    fi
    [ -e "$target" ] || return 1
    target="$parent/${prefix}-${n}"
    n=$((n + 1))
  done
}

# Persist .heimdall/pending-rename marker inside REPO_DIR for default-named folders.
hmd_mark_pending_rename() {
  local repo="${1:-}" def_name="${2:-}" ts="" marker=""
  [ -n "$repo" ] && [ -d "$repo" ] || return 1
  [ -n "$def_name" ] || def_name="$(basename "$repo")"
  mkdir -p "$repo/.heimdall" 2>/dev/null || return 1
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf 'unknown')"
  marker="$repo/.heimdall/pending-rename"
  cat > "$marker" <<EOF
{
  "default_name": "$def_name",
  "created_at": "$ts",
  "status": "pending",
  "reason": "auto-created in generic root; rename once project context is clear"
}
EOF
}

# Remove .heimdall/pending-rename marker inside REPO_DIR.
hmd_clear_pending_rename() {
  local repo="${1:-}"
  [ -n "$repo" ] || return 0
  rm -f "$repo/.heimdall/pending-rename" 2>/dev/null || true
}

# Print the recorded default_name if REPO_DIR has a pending-rename marker, else return 1.
hmd_pending_rename_name() {
  local repo="${1:-}" marker=""
  marker="$repo/.heimdall/pending-rename"
  [ -f "$marker" ] || return 1
  if command -v jq >/dev/null 2>&1; then
    jq -r '.default_name // empty' "$marker" 2>/dev/null || true
  elif command -v python3 >/dev/null 2>&1; then
    python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("default_name",""))' "$marker" 2>/dev/null || true
  else
    sed -n 's/.*"default_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$marker" 2>/dev/null | head -n 1
  fi
}

# A project folder hmd makes is trusted from the start: nobody else can have put anything in it (lib/hmd_repo_trust.sh, which checks that it is empty).
# The file is looked for first: under `set -e` bash 3.2 ends the caller when `.` does not find its file, even in an if or before ||.
if ! type hmd_repo_trust_new >/dev/null 2>&1; then
  _hmd_trust_sh="$(dirname "${BASH_SOURCE[0]}")/hmd_repo_trust.sh"
  # shellcheck source=hmd_repo_trust.sh disable=SC1091
  if [ -r "$_hmd_trust_sh" ]; then . "$_hmd_trust_sh"; else hmd_repo_trust_new() { return 0; }; fi
fi

# Ensure DIR is inside an initialized git repo without ever running `git init` in a generic root.
# Sets globals:
#   HMD_PROJECT_DIR             resolved repo path
#   HMD_PROJECT_ACTION          existing-git | inited-direct | created-subfolder
#   HMD_PROJECT_PENDING_RENAME  1 | 0
#   HMD_PROJECT_FROM_ROOT       original physical path when isolated from a generic root
hmd_prepare_project_dir() {
  local dir="${1:-$PWD}" phys="" base="" def_name="" sub=""
  HMD_PROJECT_DIR=""
  HMD_PROJECT_ACTION=""
  HMD_PROJECT_PENDING_RENAME=0
  HMD_PROJECT_FROM_ROOT=""

  if git -C "$dir" rev-parse --git-dir >/dev/null 2>&1; then
    HMD_PROJECT_DIR="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || hmd_phys_dir "$dir")"
    HMD_PROJECT_ACTION="existing-git"
    [ -f "$HMD_PROJECT_DIR/.heimdall/pending-rename" ] && HMD_PROJECT_PENDING_RENAME=1
    return 0
  fi

  phys="$(hmd_phys_dir "$dir")" || return 1

  if hmd_is_generic_root "$phys"; then
    base="$(hmd_safe_generic_base "$phys")" || return 1
    def_name="$(hmd_default_project_name)"
    sub="$(hmd_mkdir_unique_project "$base" "$def_name")" || return 1
    git -C "$sub" init -q || return 1
    hmd_repo_trust_new "$sub"
    hmd_mark_pending_rename "$sub" "$(basename "$sub")" || true
    HMD_PROJECT_DIR="$sub"
    # shellcheck disable=SC2034  # exported globals read by callers sourcing project-dir.sh
    HMD_PROJECT_ACTION="created-subfolder"
    # shellcheck disable=SC2034
    HMD_PROJECT_PENDING_RENAME=1
    # shellcheck disable=SC2034
    HMD_PROJECT_FROM_ROOT="$phys"
    return 0
  fi

  git -C "$phys" init -q || return 1
  HMD_PROJECT_DIR="$phys"
  # shellcheck disable=SC2034  # exported globals read by callers sourcing project-dir.sh
  HMD_PROJECT_ACTION="inited-direct"
  # shellcheck disable=SC2034
  HMD_PROJECT_PENDING_RENAME=0
  return 0
}
