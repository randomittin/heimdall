#!/usr/bin/env bash
# test/auto-git-init-new.test.sh — auto git init, generic-root isolation, hmd new, and hmd rename.
#
# WHAT THIS GATES:
#   1. Generic-root protection (~, ~/Downloads, ~/Desktop, ~/Documents, /tmp, /private/tmp, /):
#      neither `hmd` launch nor `hmd init` ever runs `git init` directly in a generic root;
#      instead it creates `hmd-project-<YYYYMMDD-HHMM>` (with `-2`, `-3` collision suffix),
#      cds into it, initializes git inside it, and writes `.heimdall/pending-rename`.
#      `/` falls back cleanly to $HOME/Downloads or $HOME instead of writing to `/`.
#   2. Normal non-generic non-git directory: `hmd` launch and `hmd init` automatically run
#      `git init` directly inside that directory instead of refusing.
#   3. Existing git repository: leaves repo intact (existing commits/HEAD untouched, no nested repo).
#   4. Pending-rename marker, launch preamble instruction, and `hmd rename <name>`:
#      renames safely, preserves git history, clears `.heimdall/pending-rename`, rejects
#      unsafe/traversal names (`../evil`, `a/b`, empty/whitespace, leading `-`/`.`) and collisions.
#   5. `hmd new [name]`: creates `<target>/<name>` or default `hmd-project-<YYYYMMDD-HHMM>` with
#      `.git` + `heimdall-init` state, prints exact path, rejects unsafe names, falls back from `/`,
#      and never nests `.git`: inside an existing repo the project goes beside it.
#
# HERMETIC: redirected HOME/HEIMDALL_HOME, fake `claude` stub, no network calls.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
BIN="$REPO/bin"
PROJ_LIB="$BIN/lib/project-dir.sh"

. "$REPO/test/lib/net-default-guard.sh"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf "  \033[32mPASS\033[0m %s\n" "$1"; }
bad() { FAIL=$((FAIL+1)); printf "  \033[31mFAIL\033[0m %s\n" "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2" >&2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hmd-autogen.XXXXXX")"
TMP_CREATED=()
cleanup() {
  local d
  for d in "${TMP_CREATED[@]+"${TMP_CREATED[@]}"}"; do
    case "$d" in
      /tmp/hmd-project-*|/private/tmp/hmd-project-*) rm -rf "$d" 2>/dev/null || true ;;
    esac
  done
  rm -rf "$WORK" 2>/dev/null || true
}
trap cleanup EXIT

FAKE_HOME="$WORK/home"
mkdir -p "$FAKE_HOME/.heimdall" "$FAKE_HOME/Downloads" "$FAKE_HOME/Desktop" "$FAKE_HOME/Documents"
export HOME="$FAKE_HOME"
export HEIMDALL_HOME="$FAKE_HOME/.heimdall"
export HEIMDALL_NO_TEAM_AUTOSHARE=1
export HEIMDALL_NO_AUTOUPDATE=1
export HEIMDALL_NO_MODULES=1

# Isolated plugin copy so .setup-done and fake `claude` never touch real checkout/network
TPLUG="$WORK/plugin"
mkdir -p "$TPLUG/bin/lib" "$TPLUG/.claude-plugin"
cp -R "$BIN/." "$TPLUG/bin/"
[ -f "$REPO/.claude-plugin/plugin.json" ] && cp "$REPO/.claude-plugin/plugin.json" "$TPLUG/.claude-plugin/" || true
: > "$TPLUG/.setup-done"

FAKE_SYS="$WORK/sysbin"
mkdir -p "$FAKE_SYS"
cat > "$FAKE_SYS/claude" <<'CLAUDEEOF'
#!/usr/bin/env bash
if [ "${1:-}" = "plugins" ]; then exit 0; fi
pf=""
while [ $# -gt 0 ]; do
  case "$1" in
    --append-system-prompt-file) pf="${2:-}"; shift 2 ;;
    *) shift ;;
  esac
done
if [ -n "$pf" ] && [ -f "$pf" ] && [ -n "${HMD_CAPTURE_PREAMBLE:-}" ]; then
  cp "$pf" "$HMD_CAPTURE_PREAMBLE"
fi
exit 0
CLAUDEEOF
chmod +x "$FAKE_SYS/claude"
ln -sf "$TPLUG/bin/heimdall" "$FAKE_SYS/hmd"

TEST_PATH="$FAKE_SYS"
for t in git jq python3 date sed grep head cat mkdir chmod readlink basename dirname mktemp env bash rm ls touch printf sort wc mv awk tr od; do
  p="$(command -v "$t" 2>/dev/null || true)"; [ -n "$p" ] || continue
  d="$(dirname "$p")"
  case ":$TEST_PATH:" in *":$d:"*) ;; *) TEST_PATH="$TEST_PATH:$d" ;; esac
done

run_hmd_in() {
  local cwd="$1"; shift
  (
    cd "$cwd" && env -i PATH="$TEST_PATH" HOME="$FAKE_HOME" HEIMDALL_HOME="$FAKE_HOME/.heimdall" \
      TERM="dumb" HMD_BACKEND="claude-code" \
      ANTHROPIC_API_KEY="sk-ant-test-auto-init" HEIMDALL_NO_INTRO=1 HEIMDALL_NO_UPDATE_CHECK=1 \
      HEIMDALL_NO_REUSE_METRIC=1 HEIMDALL_NO_TEAM_AUTOSHARE=1 HEIMDALL_NO_BACKEND_PROMPT=1 \
      HEIMDALL_DEFAULT_CP_URL="http://127.0.0.1:9" \
      "$@"
  )
}

echo "════════════════════════════════════════════════════════════════"
echo "auto-git-init-new — generic roots, auto git init, new, rename"
echo "════════════════════════════════════════════════════════════════"

# ── 1. Generic-root detection (all 6 roots + symlinked /tmp) ─────────────────
if [ -r "$PROJ_LIB" ]; then
  ok "1a shared helper library bin/lib/project-dir.sh exists"
else
  bad "1a missing bin/lib/project-dir.sh"
fi

# Library unit assertions for all 6 generic roots + non-generic subdir
for label_path in \
  "HOME:$FAKE_HOME" \
  "Downloads:$FAKE_HOME/Downloads" \
  "Desktop:$FAKE_HOME/Desktop" \
  "Documents:$FAKE_HOME/Documents" \
  "/tmp:/tmp" \
  "/private/tmp:/private/tmp" \
  "/:/"; do
  lbl="${label_path%%:*}"
  pth="${label_path#*:}"
  if bash -c '. "$1" && HOME="$2" hmd_is_generic_root "$3"' _ "$PROJ_LIB" "$FAKE_HOME" "$pth" 2>/dev/null; then
    ok "1b hmd_is_generic_root detects $lbl ($pth)"
  else
    bad "1b hmd_is_generic_root missed $lbl ($pth)"
  fi
done

ln -s /tmp "$WORK/tmp-link"
if bash -c '. "$1" && HOME="$2" hmd_is_generic_root "$3"' _ "$PROJ_LIB" "$FAKE_HOME" "$WORK/tmp-link" 2>/dev/null; then
  ok "1c hmd_is_generic_root resolves symlinks to /tmp (/private/tmp)"
else
  bad "1c hmd_is_generic_root failed on symlinked /tmp"
fi

SUB_OK="$FAKE_HOME/Downloads/normal-subdir"; mkdir -p "$SUB_OK"
if bash -c '. "$1" && HOME="$2" hmd_is_generic_root "$3"' _ "$PROJ_LIB" "$FAKE_HOME" "$SUB_OK" 2>/dev/null; then
  bad "1d hmd_is_generic_root falsely flagged normal subdir $SUB_OK"
else
  ok "1d normal subdir inside ~/Downloads is NOT flagged as generic root"
fi

# ── 2. Generic roots on launch (`hmd`) and `hmd init` ────────────────────────
# 2b and 2c are two launches that must ask for the same folder name, and the name carries the minute. With the real clock the minute could change between
# them, and then there was no collision to look at. So for these two the clock stands still, at a minute long past: a name that is not from it is noticed.
HELD="20260228-2359"
mkdir "$WORK/held"
printf '#!/bin/sh\n[ "$*" = "+%%Y%%m%%d-%%H%%M" ] || exec "%s" "$@"\necho "%s"\n' "$(command -v date)" "$HELD" > "$WORK/held/date"
chmod +x "$WORK/held/date"

# Test ~/Downloads via `hmd` launch (short-circuit trace before claude)
TRACE_DL="$WORK/trace.dl"
PRE_DL="$WORK/preamble.dl"
run_hmd_in "$FAKE_HOME/Downloads" \
  env PATH="$WORK/held:$TEST_PATH" HEIMDALL_TRACE_ORDER="$TRACE_DL" "$TPLUG/bin/heimdall" "build a cli" >/dev/null 2>"$WORK/dl.err"
RC_DL=$?
if [ "$RC_DL" -eq 0 ] && [ ! -e "$FAKE_HOME/Downloads/.git" ] && [ ! -e "$FAKE_HOME/Downloads/CLAUDE.md" ]; then
  ok "2a launch in ~/Downloads did NOT create .git or CLAUDE.md in ~/Downloads"
else
  bad "2a launch polluted ~/Downloads (rc=$RC_DL)" "$(ls -la "$FAKE_HOME/Downloads")"
fi

SUB1="$(find "$FAKE_HOME/Downloads" -maxdepth 1 -type d -name "hmd-project-$HELD")"
if [ -n "$SUB1" ] && [ -d "$SUB1/.git" ] && [ -f "$SUB1/.heimdall/pending-rename" ]; then
  ok "2b launch in ~/Downloads created $(basename "$SUB1") with .git and .heimdall/pending-rename"
else
  bad "2b expected hmd-project-$HELD with .git and .heimdall/pending-rename in ~/Downloads" "$(ls -la "$FAKE_HOME/Downloads")"
fi

# Collision test: running a second launch in ~/Downloads in the same minute creates -2 without clobbering
TRACE_DL2="$WORK/trace.dl2"
run_hmd_in "$FAKE_HOME/Downloads" \
  env PATH="$WORK/held:$TEST_PATH" HEIMDALL_TRACE_ORDER="$TRACE_DL2" "$TPLUG/bin/heimdall" "second task" >/dev/null 2>"$WORK/dl2.err"
SUB_COUNT="$(find "$FAKE_HOME/Downloads" -maxdepth 1 -type d -name 'hmd-project-*' | wc -l | tr -d ' ')"
SUB2="$(find "$FAKE_HOME/Downloads" -maxdepth 1 -type d -name "hmd-project-$HELD-2")"
if [ "$SUB_COUNT" -eq 2 ] && [ -n "$SUB2" ] && [ -d "$SUB2/.git" ]; then
  ok "2c collision creates second folder $(basename "$SUB2") without clobbering first"
else
  bad "2c collision suffix -2 failed (count=$SUB_COUNT, sub2=$SUB2)" "$(ls -la "$FAKE_HOME/Downloads")"
fi

# Test `hmd init` in $HOME, ~/Desktop, ~/Documents
for rdir in "$FAKE_HOME" "$FAKE_HOME/Desktop" "$FAKE_HOME/Documents"; do
  out_r="$(run_hmd_in "$rdir" "$TPLUG/bin/heimdall-init" --no-cursor-statusline --no-agy-statusline 2>&1)"
  rc_r=$?
  sub_r="$(find "$rdir" -maxdepth 1 -type d -name 'hmd-project-*' | head -n 1)"
  if [ "$rc_r" -eq 0 ] && [ ! -e "$rdir/.git" ] && [ -n "$sub_r" ] && [ -d "$sub_r/.git" ] && [ -d "$sub_r/.heimdall/hooks" ] && [ -f "$sub_r/.heimdall/pending-rename" ]; then
    ok "2d hmd init in $rdir isolated into $(basename "$sub_r") with .git + hooks + pending-rename"
  else
    bad "2d hmd init in $rdir failed (rc=$rc_r, sub=$sub_r)" "$out_r"
  fi
done

# Test `hmd init` in /tmp (hermetic cleanup via TMP_CREATED)
BEFORE_TMP="$(ls -1d /tmp/hmd-project-* 2>/dev/null || true)"
OUT_TMP="$(run_hmd_in /tmp "$TPLUG/bin/heimdall-init" --no-cursor-statusline --no-agy-statusline 2>&1)"
RC_TMP=$?
AFTER_TMP="$(ls -1d /tmp/hmd-project-* 2>/dev/null || true)"
NEW_TMP="$(comm -13 <(printf '%s\n' "$BEFORE_TMP" | sort) <(printf '%s\n' "$AFTER_TMP" | sort) | head -n 1)"
[ -n "$NEW_TMP" ] && TMP_CREATED+=("$NEW_TMP")
if [ "$RC_TMP" -eq 0 ] && [ ! -e /tmp/.git ] && [ ! -e /private/tmp/.git ] && [ -n "$NEW_TMP" ] && [ -d "$NEW_TMP/.git" ] && [ -f "$NEW_TMP/.heimdall/pending-rename" ]; then
  ok "2e hmd init in /tmp created $(basename "$NEW_TMP") without .git in /tmp"
else
  bad "2e hmd init in /tmp failed (rc=$RC_TMP, new=$NEW_TMP)" "$OUT_TMP"
fi

# Test `hmd init` in `/` falls back to $HOME/Downloads (never writes to `/`)
BEFORE_SLASH="$(find "$FAKE_HOME/Downloads" -maxdepth 1 -type d -name 'hmd-project-*' | sort)"
OUT_SLASH="$(run_hmd_in / "$TPLUG/bin/heimdall-init" --no-cursor-statusline --no-agy-statusline 2>&1)"
RC_SLASH=$?
AFTER_SLASH="$(find "$FAKE_HOME/Downloads" -maxdepth 1 -type d -name 'hmd-project-*' | sort)"
NEW_SLASH="$(comm -13 <(printf '%s\n' "$BEFORE_SLASH") <(printf '%s\n' "$AFTER_SLASH") | head -n 1)"
if [ "$RC_SLASH" -eq 0 ] && [ ! -e /.git ] && [ -n "$NEW_SLASH" ] && [ -d "$NEW_SLASH/.git" ] && [ -f "$NEW_SLASH/.heimdall/pending-rename" ]; then
  ok "2f hmd init in / fell back to $FAKE_HOME/Downloads/$(basename "$NEW_SLASH")"
else
  bad "2f hmd init in / failed (rc=$RC_SLASH, new=$NEW_SLASH)" "$OUT_SLASH"
fi

# has_hooks REPO: the pre-commit hook is where git looks for it: hmd's own folder, or .heimdall/hooks in a repository that is trusted
has_hooks() {
  local d; d="$(git -C "$1" config --get core.hooksPath)" || return 1
  case "$d" in /*) ;; *) d="$1/$d" ;; esac
  [ -x "$d/pre-commit" ]
}

# ── 3. Normal non-generic non-git dir gets `git init` directly ───────────────
PLAIN_INIT="$WORK/projects/plain-init"; mkdir -p "$PLAIN_INIT"
OUT_PI="$(run_hmd_in "$PLAIN_INIT" "$TPLUG/bin/heimdall-init" --no-cursor-statusline --no-agy-statusline 2>&1)"
RC_PI=$?
if [ "$RC_PI" -eq 0 ] && [ -d "$PLAIN_INIT/.git" ] && has_hooks "$PLAIN_INIT" && [ ! -f "$PLAIN_INIT/.heimdall/pending-rename" ]; then
  ok "3a hmd init in normal non-git dir runs git init directly inside it"
else
  bad "3a hmd init in normal non-git dir failed (rc=$RC_PI)" "$OUT_PI"
fi

PLAIN_LAUNCH="$WORK/projects/plain-launch"; mkdir -p "$PLAIN_LAUNCH"
TRACE_PL="$WORK/trace.pl"
run_hmd_in "$PLAIN_LAUNCH" \
  env HEIMDALL_TRACE_ORDER="$TRACE_PL" "$TPLUG/bin/heimdall" "init check" >/dev/null 2>"$WORK/pl.err"
RC_PL=$?
if [ "$RC_PL" -eq 0 ] && [ -d "$PLAIN_LAUNCH/.git" ] && [ ! -f "$PLAIN_LAUNCH/.heimdall/pending-rename" ] && [ -z "$(find "$PLAIN_LAUNCH" -maxdepth 1 -type d -name 'hmd-project-*')" ]; then
  ok "3b launch in normal non-git dir runs git init directly inside it"
else
  bad "3b launch in normal non-git dir failed (rc=$RC_PL)" "$(ls -la "$PLAIN_LAUNCH")"
fi

# ── 4. Existing git repo is left intact ──────────────────────────────────────
EXIST="$WORK/projects/existing-repo"; mkdir -p "$EXIST"
git -C "$EXIST" init -q
git -C "$EXIST" config user.email dev@example.com
git -C "$EXIST" config user.name Dev
printf 'keep\n' > "$EXIST/app.txt"
git -C "$EXIST" add app.txt
git -C "$EXIST" commit -qm "existing commit"
SHA_BEFORE="$(git -C "$EXIST" rev-parse HEAD)"

run_hmd_in "$EXIST" "$TPLUG/bin/heimdall-init" --no-cursor-statusline --no-agy-statusline >/dev/null 2>&1
RC_EX_I=$?
run_hmd_in "$EXIST" env HEIMDALL_TRACE_ORDER="$WORK/trace.ex" "$TPLUG/bin/heimdall" "work on existing" >/dev/null 2>&1
RC_EX_L=$?
SHA_AFTER="$(git -C "$EXIST" rev-parse HEAD)"
if [ "$RC_EX_I" -eq 0 ] && [ "$RC_EX_L" -eq 0 ] && [ "$SHA_BEFORE" = "$SHA_AFTER" ] && [ -z "$(find "$EXIST" -maxdepth 1 -type d -name 'hmd-project-*')" ]; then
  ok "4 existing git repo preserved intact (HEAD unchanged, no nested repo)"
else
  bad "4 existing git repo mutated ($SHA_BEFORE -> $SHA_AFTER, rc=$RC_EX_I/$RC_EX_L)"
fi

# ── 5. Pending-rename preamble notice + `hmd rename` safety ──────────────────
# Capture real preamble passed to claude when launching inside $SUB1 (which has pending-rename)
if [ -n "$SUB1" ] && [ -d "$SUB1" ]; then
  run_hmd_in "$SUB1" env HMD_CAPTURE_PREAMBLE="$PRE_DL" "$TPLUG/bin/heimdall" "build a todo app" >/dev/null 2>"$WORK/pre.err"
fi
if [ -f "$PRE_DL" ] && grep -qi "rename" "$PRE_DL" && grep -q "hmd rename" "$PRE_DL"; then
  ok "5a launch preamble instructs agent to rename pending default-named folder"
else
  bad "5a launch preamble missing pending-rename instruction" "$(cat "$PRE_DL" 2>/dev/null | tail -n 30)"
fi

if [ -n "$SUB1" ] && [ -d "$SUB1" ]; then
  git -C "$SUB1" config user.email dev@example.com
  git -C "$SUB1" config user.name Dev
  printf 'hi\n' > "$SUB1/README.md"
  git -C "$SUB1" add README.md
  git -C "$SUB1" commit -qm "seed"
  ( cd "$SUB1" && "$TPLUG/bin/heimdall-state" init >/dev/null 2>&1 ) || true
fi

# Reject unsafe names (usage error exit 2)
RENAME_BASE="${SUB1:-$WORK/nonexistent}"
for bad_name in "../evil" "a/b" "." ".." "" "   " "-rf" ".hidden"; do
  run_hmd_in "$RENAME_BASE" "$TPLUG/bin/heimdall" rename "$bad_name" >/dev/null 2>"$WORK/ren_bad.err"
  rc_bad=$?
  if [ "$rc_bad" -eq 2 ]; then
    ok "5b hmd rename rejected unsafe name (exit 2): '$bad_name'"
  else
    bad "5b hmd rename did not reject '$bad_name' with exit 2 (got $rc_bad)" "$(cat "$WORK/ren_bad.err")"
  fi
done

# Reject collision with existing sibling directory
mkdir -p "$FAKE_HOME/Downloads/taken-name"
run_hmd_in "$RENAME_BASE" "$TPLUG/bin/heimdall" rename "taken-name" >/dev/null 2>"$WORK/ren_col.err"
rc_col=$?
if [ "$rc_col" -eq 1 ] && grep -qi "exists" "$WORK/ren_col.err"; then
  ok "5c hmd rename refused collision with existing directory"
else
  bad "5c hmd rename collision check failed (rc=$rc_col)" "$(cat "$WORK/ren_col.err")"
fi

# Perform real rename
OUT_REN="$(run_hmd_in "$RENAME_BASE" "$TPLUG/bin/heimdall" rename "todo-api" 2>&1)"
RC_REN=$?
REN_DIR="$FAKE_HOME/Downloads/todo-api"
if [ "$RC_REN" -eq 0 ] && [ -n "$SUB1" ] && [ ! -d "$SUB1" ] && [ -d "$REN_DIR/.git" ] && [ ! -f "$REN_DIR/.heimdall/pending-rename" ] \
   && [ "$(git -C "$REN_DIR" log -1 --pretty=%s 2>/dev/null)" = "seed" ]; then
  ok "5d hmd rename moved folder, preserved git history, and cleared .heimdall/pending-rename"
else
  bad "5d hmd rename failed (rc=$RC_REN)" "$OUT_REN"
fi

# After rename, preamble no longer contains pending-rename notice
PRE_AFTER="$WORK/preamble.after"
if [ -d "$REN_DIR" ]; then
  run_hmd_in "$REN_DIR" env HMD_CAPTURE_PREAMBLE="$PRE_AFTER" "$TPLUG/bin/heimdall" "continue work" >/dev/null 2>&1
fi
if [ -f "$PRE_AFTER" ] && ! grep -q "PROJECT RENAME PENDING" "$PRE_AFTER"; then
  ok "5e preamble clears pending-rename notice once renamed"
else
  bad "5e preamble still shows PROJECT RENAME PENDING after rename"
fi

# ── 6. `hmd new [name]` command ──────────────────────────────────────────────
NEW_BASE="$WORK/new-root"; mkdir -p "$NEW_BASE"
OUT_NEW1="$(run_hmd_in "$NEW_BASE" "$TPLUG/bin/heimdall" new "my-app" 2>&1)"
RC_NEW1=$?
if [ "$RC_NEW1" -eq 0 ] && [ -d "$NEW_BASE/my-app/.git" ] && [ -d "$NEW_BASE/my-app/.heimdall/hooks" ] \
   && [ -f "$NEW_BASE/my-app/AGENTS.md" ] && [ ! -f "$NEW_BASE/my-app/.heimdall/pending-rename" ] \
   && printf '%s' "$OUT_NEW1" | grep -q "my-app"; then
  ok "6a hmd new my-app created repo + initialized heimdall + printed path"
else
  bad "6a hmd new my-app failed (rc=$RC_NEW1)" "$OUT_NEW1"
fi

# Reject unsafe names in `hmd new` (exit 2)
for bad_new in "../evil" "a/b" "." ".." "   " "-bad" ".dot"; do
  run_hmd_in "$NEW_BASE" "$TPLUG/bin/heimdall" new "$bad_new" >/dev/null 2>"$WORK/new_bad.err"
  rc_nb=$?
  if [ "$rc_nb" -eq 2 ]; then
    ok "6b hmd new rejected unsafe name (exit 2): '$bad_new'"
  else
    bad "6b hmd new did not reject '$bad_new' with exit 2 (got $rc_nb)" "$(cat "$WORK/new_bad.err")"
  fi
done

# `hmd new` with no args creates default hmd-project-* marked pending rename
OUT_NEW_DEF="$(run_hmd_in "$NEW_BASE" "$TPLUG/bin/heimdall" new 2>&1)"
RC_NEW_DEF=$?
DEF_DIR="$(find "$NEW_BASE" -maxdepth 1 -type d -name 'hmd-project-*' | head -n 1)"
if [ "$RC_NEW_DEF" -eq 0 ] && [ -n "$DEF_DIR" ] && [ -d "$DEF_DIR/.git" ] && [ -d "$DEF_DIR/.heimdall/hooks" ] \
   && [ -f "$DEF_DIR/.heimdall/pending-rename" ] && printf '%s' "$OUT_NEW_DEF" | grep -qF "$(basename "$DEF_DIR")"; then
  ok "6c hmd new (no arg) created $(basename "$DEF_DIR") marked pending rename"
else
  bad "6c hmd new (no arg) failed (rc=$RC_NEW_DEF, dir=$DEF_DIR)" "$OUT_NEW_DEF"
fi

# `hmd new` from `/` falls back cleanly to $HOME/Downloads
OUT_NEW_SLASH="$(run_hmd_in / "$TPLUG/bin/heimdall" new "slash-safe-app" 2>&1)"
RC_NEW_SLASH=$?
if [ "$RC_NEW_SLASH" -eq 0 ] && [ ! -e "/slash-safe-app" ] && [ -d "$FAKE_HOME/Downloads/slash-safe-app/.git" ]; then
  ok "6d hmd new from / fell back safely to $FAKE_HOME/Downloads/slash-safe-app"
else
  bad "6d hmd new from / failed (rc=$RC_NEW_SLASH)" "$OUT_NEW_SLASH"
fi

# `hmd new` inside an existing git repo never nests: the project goes beside the repo
OUT_NEST="$(run_hmd_in "$EXIST" "$TPLUG/bin/heimdall" new "nested-app" 2>&1)"
RC_NEST=$?
if [ "$RC_NEST" -eq 0 ] && [ ! -e "$EXIST/nested-app" ] && [ -d "$(dirname "$EXIST")/nested-app/.git" ] \
   && printf '%s' "$OUT_NEST" | grep -q "creating the project beside it"; then
  ok "6e hmd new inside a git repo created the project beside it, not nested"
else
  bad "6e hmd new inside a git repo did not create beside it (rc=$RC_NEST)" "$OUT_NEST"
fi

# `--help` advertises `new` and `rename`
HELP_OUT="$("$TPLUG/bin/heimdall" --help 2>&1)"
if printf '%s' "$HELP_OUT" | grep -q "heimdall new" && printf '%s' "$HELP_OUT" | grep -q "heimdall rename"; then
  ok "6f hmd --help advertises new and rename"
else
  bad "6f hmd --help missing new or rename"
fi

echo
printf "  Results: %d passed, %d failed\n" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
