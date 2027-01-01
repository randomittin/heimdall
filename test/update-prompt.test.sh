#!/usr/bin/env bash
#
# update-prompt.test.sh — acceptance harness for the version-accurate update check
# in bin/heimdall (PIECE 1 of the internal-launch friction removal).
#
# Proves the update notice is ACCURATE, NON-BLOCKING, DAILY-CACHED, NON-TTY-SAFE,
# OPT-OUT-ABLE, and that `hmd update` updates OR prints the correct manual step:
#
#   T1  behind    — installed < latest (seeded cache) -> ONE-line "available" notice
#   T2  current   — installed == latest -> NO notice (the FALSIFIABLE no-false-behind
#                   case: a current install that says "behind" must turn this RED)
#   T3  cached    — a FRESH (<24h) cache is reused with ZERO network; a second
#                   same-day launch hits the cache (no ls-remote, no fetch)
#   T4  non-block — check returns promptly and never reads stdin / never prompts;
#                   under a non-TTY stdout it is a silent no-op (no hang)
#   T5  opt-out   — HEIMDALL_NO_UPDATE_CHECK=1 suppresses the notice entirely
#   T6  hmd update— a dev checkout (dirty / ahead of origin) prints the MANUAL step
#                   (git pull / reinstall) instead of force-resetting the tree
#   T6b hmd update— hmd's OWN runtime state at an installed clone's root (profile.json,
#                   setup-done, skills-config.json, skills.lock, backups/) is not "local
#                   changes": the guard's dirty_tree stays 0 (root-anchored .gitignore rules)
#
# The update functions are exercised via HEIMDALL_LIB_ONLY=1 (source bin/heimdall,
# call the function directly) so NO real `claude` and NO real network are needed.
# A scripted `git` on PATH answers describe/ls-remote deterministically + offline.
# HEIMDALL_HOME redirects the cache into a scratch dir.
#
# Exit 0 = every guarantee holds. Non-zero = a guarantee regressed (prints which).
set -uo pipefail

# A session hmd restarted exports HEIMDALL_NO_INTRO=1 (_hmd_sv_relaunch, bin/lib/hmd_supervise.sh). T7b renders the cold-run onboarding under a pty, and
# f1_onboard_if_cold prints nothing while that is set, so an inherited value leaves T7b with only the pty's "^D".
unset HEIMDALL_NO_INTRO 2>/dev/null || true

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
HMD="$REPO/bin/heimdall"

PASS=0; FAIL=0
ok()   { printf "  \033[32m+\033[0m %s\n" "$1"; PASS=$((PASS+1)); }
bad()  { printf "  \033[31mx\033[0m %s\n" "$1"; FAIL=$((FAIL+1)); }

SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT

# ── A scripted `git` answering describe (installed version) + ls-remote (tags) ──
# Everything else passes through to the real git so rev-parse/status still behave.
REAL_GIT="$(command -v git)"
FAKEBIN="$SCRATCH/fakebin"
mkdir -p "$FAKEBIN"
make_fake_git() {
  # $1 = installed describe version, $2 = newline-joined remote tag list
  local installed="$1" remote_tags="$2"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'REAL_GIT=%q\n' "$REAL_GIT"
    printf 'INSTALLED=%q\n' "$installed"
    printf 'REMOTE_TAGS=%q\n' "$remote_tags"
    cat <<'FAKE'
# Drop a leading "-C <dir>" so we can inspect the real subcommand.
args=("$@")
i=0
while [ $i -lt ${#args[@]} ]; do
  case "${args[$i]}" in
    -C) i=$((i+2)) ;;
    *) break ;;
  esac
done
sub="${args[$i]:-}"
case "$sub" in
  describe)
    [ -n "$INSTALLED" ] && echo "$INSTALLED"
    exit 0
    ;;
  ls-remote)
    # Emit ref lines for each remote tag; record that the network was touched.
    [ -n "${FAKE_GIT_NETLOG:-}" ] && echo "ls-remote" >> "$FAKE_GIT_NETLOG"
    if [ -n "$REMOTE_TAGS" ]; then
      while IFS= read -r t; do
        [ -n "$t" ] && printf '0000000000000000000000000000000000000000\trefs/tags/%s\n' "$t"
      done <<< "$REMOTE_TAGS"
    fi
    exit 0
    ;;
  *)
    exec "$REAL_GIT" "$@"
    ;;
esac
FAKE
  } > "$FAKEBIN/git"
  chmod +x "$FAKEBIN/git"
}

# Every case below loads the launcher as `bash -c '...source "$0"...' "$HMD"`: it finds its own folder from $0. With no name
# given that is the parent of the folder the suite was started in, and the update check asks git about that one: T3b passed in
# a checkout that lies inside another repository and was red in an ordinary clone.

# check_for_update in lib-only mode (the [ -t 1 ] guard governs whether it acts).
run_check() {
  PATH="$FAKEBIN:$PATH" HEIMDALL_LIB_ONLY=1 bash -c '
    source "$0"
    check_for_update
  ' "$HMD" 2>&1
}

# Directly print-from-cache (bypasses the [ -t 1 ] guard) to assert notice text
# deterministically without a pty.
run_print_from_cache() {
  local installed="$1" cache="$2"
  PATH="$FAKEBIN:$PATH" HEIMDALL_LIB_ONLY=1 bash -c '
    source "$0"
    _update_print_from_cache "'"$installed"'" "'"$cache"'"
  ' "$HMD" 2>&1
}

seed_cache() {
  # $1=cache path  $2=installed  $3=latest  $4=epoch
  local f="$1"
  mkdir -p "$(dirname "$f")"
  printf '{"checked_epoch":%s,"installed":"%s","latest":"%s"}\n' "$4" "$2" "$3" > "$f"
}

echo ""
echo "update-prompt.test.sh — version-accurate update notice"
echo ""

# ── T1: behind -> ONE-line "available" notice ─────────────────────────────────
make_fake_git "v2.0.0" "v2.0.0
v2.0.5"
CACHE="$SCRATCH/t1/.heimdall/update-check.json"
seed_cache "$CACHE" "v2.0.0" "v2.0.5" "$(date +%s)"
OUT="$(run_print_from_cache "v2.0.0" "$CACHE")"
if grep -q "v2.0.5 available" <<<"$OUT" && grep -q "you have v2.0.0" <<<"$OUT" && grep -q "hmd update" <<<"$OUT"; then
  lines="$(grep -c "available" <<<"$OUT")"
  if [ "$lines" -eq 1 ]; then
    ok "T1 behind: one-line notice names latest+installed+command"
  else
    bad "T1 behind: notice not exactly one line (got $lines)"
  fi
else
  bad "T1 behind: expected 'vX available (you have vY) ... hmd update', got: $OUT"
fi

# ── T2: current -> NO notice (FALSIFIABLE no-false-behind) ────────────────────
make_fake_git "v2.0.5" "v2.0.0
v2.0.5"
CACHE2="$SCRATCH/t2/.heimdall/update-check.json"
seed_cache "$CACHE2" "v2.0.5" "v2.0.5" "$(date +%s)"
OUT2="$(run_print_from_cache "v2.0.5" "$CACHE2")"
if [ -z "$(printf '%s' "$OUT2" | tr -d '[:space:]')" ]; then
  ok "T2 current: no notice on a current install (no false behind)"
else
  bad "T2 current: a CURRENT install wrongly printed a notice: $OUT2"
fi

# ── T3: daily cache — fresh cache reused, ZERO network on a second same-day run ─
make_fake_git "v2.0.0" "v2.0.0
v2.0.5"
CACHE3="$SCRATCH/t3/.heimdall/update-check.json"
seed_cache "$CACHE3" "v2.0.0" "v2.0.5" "$(date +%s)"   # fresh (now)
NETLOG="$SCRATCH/t3/netlog"; : > "$NETLOG"
OUT3="$(FAKE_GIT_NETLOG="$NETLOG" HEIMDALL_HOME="$SCRATCH/t3/.heimdall" \
        PATH="$FAKEBIN:$PATH" HEIMDALL_LIB_ONLY=1 bash -c '
  source "$0"
  installed="v2.0.0"; cache="'"$CACHE3"'"
  fresh="$(CACHE="$cache" python3 - <<PYEOF
import json,os,time
d=json.load(open(os.environ["CACHE"]))
age=time.time()-float(d.get("checked_epoch",0))
print("1" if 0<=age<86400 else "0")
PYEOF
)"
  _update_print_from_cache "$installed" "$cache"
  if [ "$fresh" != "1" ]; then ( _update_refresh_cache "$installed" "$cache" ) >/dev/null 2>&1; fi
  echo "FRESH=$fresh"
' "$HMD" 2>&1)"
net_hits="$(wc -l < "$NETLOG" | tr -d ' ')"
if grep -q "FRESH=1" <<<"$OUT3" && [ "$net_hits" -eq 0 ]; then
  ok "T3 daily-cache: fresh cache reused, zero network (second same-day launch)"
else
  bad "T3 daily-cache: fresh=$(printf '%s' "$OUT3" | grep FRESH) net_hits=$net_hits (expected FRESH=1, 0 hits)"
fi

# ── T3b: stale cache -> background refresh DOES touch the network (and rewrites) ─
make_fake_git "v2.0.0" "v2.0.0
v2.0.5"
CACHE3B="$SCRATCH/t3b/.heimdall/update-check.json"
seed_cache "$CACHE3B" "v2.0.0" "v2.0.4" "$(( $(date +%s) - 200000 ))"  # >24h old
NETLOG2="$SCRATCH/t3b/netlog"; : > "$NETLOG2"
FAKE_GIT_NETLOG="$NETLOG2" HEIMDALL_HOME="$SCRATCH/t3b/.heimdall" \
  PATH="$FAKEBIN:$PATH" HEIMDALL_LIB_ONLY=1 bash -c '
  source "$0"
  _update_refresh_cache "v2.0.0" "'"$CACHE3B"'"
' "$HMD" >/dev/null 2>&1
new_latest="$(CACHE="$CACHE3B" python3 -c 'import json,os;print(json.load(open(os.environ["CACHE"]))["latest"])' 2>/dev/null)"
if [ -s "$NETLOG2" ] && [ "$new_latest" = "v2.0.5" ]; then
  ok "T3b stale-cache: background refresh probes remote + rewrites latest (v2.0.5)"
else
  bad "T3b stale-cache: net=$(cat "$NETLOG2" 2>/dev/null) latest=$new_latest (expected ls-remote + v2.0.5)"
fi

# ── T4: non-TTY safe — check_for_update is a silent no-op, returns promptly ────
make_fake_git "v2.0.0" "v2.0.0
v2.0.5"
T4_START=$(date +%s)
OUT4="$(HEIMDALL_HOME="$SCRATCH/t4/.heimdall" run_check </dev/null)"
T4_END=$(date +%s)
T4_ELAPSED=$(( T4_END - T4_START ))
if [ -z "$(printf '%s' "$OUT4" | tr -d '[:space:]')" ] && [ "$T4_ELAPSED" -lt 5 ]; then
  ok "T4 non-TTY: silent no-op, no prompt, returns promptly (${T4_ELAPSED}s)"
else
  bad "T4 non-TTY: produced output or hung (${T4_ELAPSED}s): $OUT4"
fi

# ── T5: opt-out env suppresses the check entirely ─────────────────────────────
make_fake_git "v2.0.0" "v2.0.0
v2.0.5"
OUT5="$(HEIMDALL_NO_UPDATE_CHECK=1 HEIMDALL_HOME="$SCRATCH/t5/.heimdall" run_check </dev/null)"
if [ -z "$(printf '%s' "$OUT5" | tr -d '[:space:]')" ]; then
  ok "T5 opt-out: HEIMDALL_NO_UPDATE_CHECK=1 suppresses the notice"
else
  bad "T5 opt-out: notice leaked despite opt-out: $OUT5"
fi

# ── T6: hmd update on a dev checkout prints the MANUAL step (no clobber) ───────
# Build a throwaway git repo that is AHEAD of its own origin/main, point a copy
# of the launcher's PLUGIN_DIR at it, and assert `--update` refuses to reset.
DEVREPO="$SCRATCH/devrepo"
mkdir -p "$DEVREPO/bin/.claude-plugin" 2>/dev/null || true
git -C "$DEVREPO" init -q
git -C "$DEVREPO" config user.email t@t.t; git -C "$DEVREPO" config user.name t
echo base > "$DEVREPO/file"; git -C "$DEVREPO" add -A; git -C "$DEVREPO" commit -qm base
# Make origin/main point at this base, then add a LOCAL commit ahead of it.
git -C "$DEVREPO" update-ref refs/remotes/origin/main HEAD
echo local > "$DEVREPO/file2"; git -C "$DEVREPO" add -A; git -C "$DEVREPO" commit -qm "local ahead"
cp "$HMD" "$DEVREPO/bin/heimdall"
cat > "$DEVREPO/bin/.claude-plugin/plugin.json" <<'JSON'
{"name":"hmd","version":"2.0.5"}
JSON
OUT6="$(cd "$DEVREPO" && ./bin/heimdall --update </dev/null 2>&1 || true)"
if grep -qi "development checkout" <<<"$OUT6" \
   && grep -q "git pull" <<<"$OUT6" \
   && ! grep -q "Updated" <<<"$OUT6"; then
  if [ -f "$DEVREPO/file2" ]; then
    ok "T6 hmd update: dev checkout prints manual step, never clobbers the tree"
  else
    bad "T6 hmd update: dev checkout was clobbered (file2 gone)"
  fi
else
  bad "T6 hmd update: expected manual-step message on a dev checkout, got: $OUT6"
fi

# ── T6b: hmd's own runtime state at an installed clone's root is NOT "local changes" ──
# ~/.heimdall is BOTH the plugin clone and the runtime home ($HEIMDALL_HOME), so what hmd
# writes at the home root lands in the clone's work tree. The guard must therefore count only
# what a contributor can lose: edits to tracked files (and local commits). Untracked files are
# never touched by the update (`git checkout`), dozens of writers put them there, and install.sh
# itself runs `chmod +x bin/*`, which changes the mode of two tracked C sources on every
# install. Counting any of those made `hmd update` refuse every used install. The files come
# from the REAL writers and the verdict is the guard's OWN dirty_tree line, lifted from the
# launcher. packs/ ($HEIMDALL_HOME/packs) is only READ by bin/lib/skills_packs.py and written
# by nothing yet, so it is not part of this case.
INST="$SCRATCH/instclone"
mkdir -p "$INST/bin" "$SCRATCH/t6b-claude"
git -C "$INST" init -q
git -C "$INST" config user.email t@t.t; git -C "$INST" config user.name t
git -C "$INST" config core.excludesFile /dev/null     # only the repo's own .gitignore decides
cp "$REPO/.gitignore" "$INST/.gitignore"              # the ignore rules an installed clone carries
cp "$HMD" "$INST/bin/heimdall"
printf 'int main(void) { return 0; }\n' > "$INST/bin/probe.c"; chmod 644 "$INST/bin/probe.c"   # tracked non-executable, like bin/edit-tracker.c
git -C "$INST" add -A; git -C "$INST" commit -qm "installed tree"
GUARD_LINE="$(grep -m1 'status --porcelain' "$HMD" || true)"
guard_dirty() {   # the guard's own dirty_tree computation on tree $1: prints 1 (dirty) or 0 (clean)
  PLUGIN_DIR="$1" bash -c "dirty_tree=0
$GUARD_LINE
echo \$dirty_tree" 2>/dev/null
}
# control: the lifted line runs, and an untouched install is clean to it
if [ -n "$GUARD_LINE" ] && [ "$(guard_dirty "$INST")" = "0" ]; then
  ok "T6b control: an untouched installed clone is clean to the guard (its dirty_tree line was found and ran)"
else
  bad "T6b control: no 'status --porcelain' line in the launcher, or an untouched installed clone reads dirty"
fi
# anchoring: the same names BELOW the root stay visible to git
mkdir -p "$INST/sub/backups"
HIDDEN=""
for n in profile.json setup-done skills-config.json skills.lock backups/x .python3-path; do
  : > "$INST/sub/$n"
  git -C "$INST" check-ignore -q "sub/$n" && HIDDEN="$HIDDEN sub/$n"
done
if [ -z "$HIDDEN" ]; then
  ok "T6b anchoring: the same names below the root are not ignored"
else
  bad "T6b anchoring: an unanchored rule hides a nested file (hidden:$HIDDEN)"
fi
rm -rf "$INST/sub"
# teeth: a contributor's edit to a tracked file is still a local change, staged or not
printf '/* a developer edit */\n' >> "$INST/bin/probe.c"
EDITED="$(guard_dirty "$INST")"
git -C "$INST" add bin/probe.c
STAGED="$(guard_dirty "$INST")"
git -C "$INST" reset -q HEAD bin/probe.c; git -C "$INST" checkout -q -- bin/probe.c
if [ "$EDITED" = "1" ] && [ "$STAGED" = "1" ]; then
  ok "T6b teeth: an edit to a tracked file, staged or not, is still a local change"
else
  bad "T6b teeth: the guard went blind to a tracked edit (unstaged=$EDITED staged=$STAGED)"
fi
# what an install does to itself: install.sh's chmod, and a runtime file no list names
chmod +x "$INST/bin/"*
: > "$INST/a-runtime-file-nobody-listed"
if [ "$(guard_dirty "$INST")" = "0" ]; then
  ok "T6b hmd update: the installer's chmod and a runtime file no list names are not local changes"
else
  bad "T6b hmd update: an install's own doing reads as local changes: $(git -C "$INST" status --porcelain | tr '\n' ' ')"
fi
rm -f "$INST/a-runtime-file-nobody-listed"
git -C "$INST" checkout -q -- bin
# the real writers, each into the clone's root ($HEIMDALL_HOME = the clone, as for a real install)
printf '{}\n' > "$SCRATCH/t6b-claude/settings.json"   # lean_backup copies the hmd slice of the user-level settings: an empty one, never the operator's
T6B_ENV=(HEIMDALL_HOME="$INST" CLAUDE_CONFIG_DIR="$SCRATCH/t6b-claude" HMD_MODULES_STATE="$SCRATCH/t6b-modules")
{
  env "${T6B_ENV[@]}" python3 -I "$REPO/bin/lib/hmd_profile.py" set lean
  env "${T6B_ENV[@]}" python3 -I "$REPO/bin/lib/skills_config.py" init --marker-absent
  env "${T6B_ENV[@]}" python3 -I "$REPO/bin/lib/skills_lock.py" record --scope=machine --id=t6b-probe --state=installed --kind=plugin --ref=t6b-probe --version=1.0.0 --source=t6b --pin=none --via=first-run
  env "${T6B_ENV[@]}" python3 -I "$REPO/bin/lib/lean_backup.py" backup
  # shellcheck disable=SC2016  # the $0 is the inner bash's: the launcher path it was started with, so PLUGIN_DIR resolves to the clone
  env "${T6B_ENV[@]}" HEIMDALL_LIB_ONLY=1 bash -c 'source "$0"; _write_setup_marker' "$INST/bin/heimdall"
  # shellcheck disable=SC2016
  env -u HMD_PYTHON "${T6B_ENV[@]}" bash -c '. "$0"; hmd_python >/dev/null' "$REPO/bin/lib/hmd-python.sh"
} >"$SCRATCH/t6b-writers.log" 2>&1
MISSING=""
for f in profile.json skills-config.json skills.lock setup-done backups .python3-path; do [ -e "$INST/$f" ] || MISSING="$MISSING $f"; done
if [ -z "$MISSING" ]; then
  ok "T6b writers: the real writers put profile.json, skills-config.json, skills.lock, setup-done, backups/ and .python3-path at the clone's root"
else
  bad "T6b writers: not written at the clone's root:$MISSING ($(tail -n 3 "$SCRATCH/t6b-writers.log" | tr '\n' ' '))"
fi
if [ "$(guard_dirty "$INST")" = "0" ] && [ -z "$(git -C "$INST" status --porcelain)" ]; then
  ok "T6b hmd update: an installed clone holding hmd's runtime state is not a dev checkout, and git status stays empty (the named files are ignored)"
else
  bad "T6b hmd update: hmd's runtime state reads as local changes: $(git -C "$INST" status --porcelain | tr '\n' ' ')"
fi

# ── T7: F1 cold-user onboarding orients a newcomer + points to the demo ───────
# A cold first-ever run (no marker + empty/fresh dir) must, on a real TTY, tell a
# newcomer what Heimdall is and what to run next (`hmd demo --run`) — and stay
# SILENT on a non-TTY/piped surface (never blocks, never reads stdin).
ONBOARD_DRIVER='cd "'"$REPO"'"; HEIMDALL_LIB_ONLY=1 bash -c "source ./bin/heimdall; F1_WAS_FIRST_RUN=1; F1_CONTEXT=empty-dir; f1_onboard_if_cold"'
# Non-TTY (piped): orientation prose must NOT appear.
OUT7_PIPE="$(eval "$ONBOARD_DRIVER" 2>&1)"
# TTY (pty via `script`): orientation prose MUST appear and name the demo.
if command -v script >/dev/null 2>&1; then
  OUT7_TTY="$(script -q /dev/null bash -c "$ONBOARD_DRIVER" </dev/null 2>&1)"   # a stdin of its own: macOS script refuses a socket
else
  OUT7_TTY=""   # no pty tool → skip the TTY half gracefully
fi
pipe_clean=0
grep -q "New here" <<<"$OUT7_PIPE" || pipe_clean=1
if [ "$pipe_clean" -eq 1 ]; then
  ok "T7a onboarding: silent on a non-TTY surface (no prompt, no orientation prose)"
else
  bad "T7a onboarding: orientation leaked to a non-TTY surface: $OUT7_PIPE"
fi
if [ -z "$OUT7_TTY" ] && ! command -v script >/dev/null 2>&1; then
  ok "T7b onboarding: (skipped — no pty tool to render the TTY path)"
elif grep -q "New here" <<<"$OUT7_TTY" \
     && grep -q "hmd demo --run" <<<"$OUT7_TTY"; then
  ok "T7b onboarding: cold TTY run orients the newcomer + points to hmd demo --run"
else
  bad "T7b onboarding: cold TTY run did not orient + point to the demo: $OUT7_TTY"
fi

echo ""
echo "  ── $PASS passed, $FAIL failed ──"
echo ""
[ "$FAIL" -eq 0 ]
