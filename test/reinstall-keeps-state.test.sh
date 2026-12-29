#!/usr/bin/env bash
#
# reinstall-keeps-state.test.sh -- `hmd --reinstall` puts a fresh program in ~/.heimdall and keeps what the person has there.
#
# ~/.heimdall is the plugin clone AND the person's state: a recorded `hmd app disconnect` (app/pair-optin), relay approvals, signing keys, settings. The flag
# used to `rm -rf` it and then run the installer, so a recorded off read as the default (on) at the next session start, which sends the GitHub token.
#
# THE CONTRACT UNDER TEST
#   R1  every piece of state survives with its content and mode, and a recorded off is still read as off
#   R2  the program is the new release's: changed files changed, a removed file gone, a stale interpreter cache not carried
#   R3  the install profile is decided as it was (a full install stays full, a lean one lean)
#   R4  a download that fails, or an installer that stops halfway or is interrupted, leaves the previous install as it was
#   R5  state that cannot be carried is not lost: the previous install is put back
#   R6  a home holding state and no clone is carried the same way
#
# HERMETIC. HOME, the release and the project are throwaway; `curl` is a fake that hands out a stand-in installer (a `git clone` plus install.sh's own profile
# rule), so nothing touches the network or the operator's ~/.heimdall. The pairing choice is read by the real module, the account database answering the
# throwaway home.
# budget: about 8 s solo: a few small local clones and one interrupted installer.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; [ -z "${2:-}" ] || printf '       %s\n' "$2"; }
is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$2] got [$3]"; fi; }

T="$(mktemp -d "${TMPDIR:-/tmp}/reinstall-state.XXXXXX")" || exit 1
T="$(cd "$T" && pwd -P)"
trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
unset HEIMDALL_HOME HEIMDALL_REF HEIMDALL_REPO CLAUDE_PLUGIN_ROOT HMD_LAUNCHER_PID HMD_RELAUNCHED HMD_RESUME_SESSION_ID WORK_DIR 2>/dev/null || true
export HEIMDALL_NO_INTRO=1 HEIMDALL_NO_UPDATE_CHECK=1
SRC="$T/src"; FAKEBIN="$T/fakebin"; PROJ="$T/proj"
mkdir -p "$SRC/bin/lib" "$SRC/.claude-plugin" "$FAKEBIN" "$PROJ"

# ── the releases: the real launcher and helpers plus stand-in program files ──────────────────────────────────────
cp "$REPO/.gitignore" "$SRC/"
cp "$REPO/bin/heimdall" "$SRC/bin/"
for f in hmd_reinstall.py hmd_profile.py hmd_relay_approval.py hmd_pair_optin.py; do
  [ ! -f "$REPO/bin/lib/$f" ] || cp "$REPO/bin/lib/$f" "$SRC/bin/lib/"
done
printf '{"name":"hmd"}\n' >"$SRC/.claude-plugin/plugin.json"
printf 'v1\n' >"$SRC/bin/program"; printf 'v1\n' >"$SRC/bin/dropped-in-v2"
git -C "$SRC" init -q && git -C "$SRC" add -A && git -C "$SRC" commit -qm v1
git -C "$SRC" tag v1
printf 'v2\n' >"$SRC/bin/program"; git -C "$SRC" rm -q bin/dropped-in-v2; git -C "$SRC" commit -qam v2
git -C "$SRC" tag v2
# a release that tracks a FILE where the person keeps a directory: the state cannot be carried into it
git -C "$SRC" checkout -qb clash; printf 'x\n' >"$SRC/continue"; git -C "$SRC" add -f continue; git -C "$SRC" commit -qm clash
git -C "$SRC" checkout -q v2

# ── fakes: curl hands out the stand-in installer (to -o FILE, or on stdout); claude answers the launcher's probes ──
cat >"$FAKEBIN/curl" <<'SH'
#!/bin/sh
[ -z "${FAKE_CURL_FAILS:-}" ] || exit 22
out=""
while [ $# -gt 0 ]; do [ "$1" != "-o" ] || { out="$2"; shift; }; shift; done
if [ -n "$out" ]; then cat "$FAKE_INSTALLER" >"$out"; else cat "$FAKE_INSTALLER"; fi
SH
printf '#!/bin/sh\nexit 0\n' >"$FAKEBIN/claude"
chmod +x "$FAKEBIN/curl" "$FAKEBIN/claude"
cat >"$T/installer.sh" <<'SH'
set -e
h="$HOME/.heimdall"
git clone -q "$FAKE_SRC" "$h"
git -C "$h" checkout -q "${FAKE_RELEASE:-v2}"
if [ -n "${FAKE_INSTALLER_HANGS:-}" ]; then : >"$FAKE_INSTALLER_HANGS"; sleep 20; fi
[ -z "${FAKE_INSTALLER_FAILS:-}" ] || exit 1
# install.sh's own rule: the runtime home (HEIMDALL_HOME, else ~/.heimdall) holds the profile record, decided once from the setup marker
rt="${HEIMDALL_HOME:-$h}"
marker=--marker-absent; [ ! -f "$rt/setup-done" ] || marker=--marker-present
HEIMDALL_HOME="$rt" python3 -I "$h/bin/lib/hmd_profile.py" init "$marker"
HEIMDALL_HOME="$rt" python3 -I "$h/bin/lib/hmd_profile.py" get >"$FAKE_PROFILE_SEEN"
mkdir -p "$h/receipts"; printf 'new\n' >"$h/receipts/new"
SH

STATE="app/relay-approved continue/record handoff/ledger pki/dev.seed signing/key gh-app/key.pem team.json cp-endpoint.json remote.json identity.json local.json ai-backend skills-config.json memory/note receipts/old .heimdall/telemetry/events"

new_home() {  # new_home NAME -> H (the account's home), D (its ~/.heimdall): release v1 installed as install.sh leaves it, holding a used install's state
  H="$T/$1"; D="$H/.heimdall"; mkdir -p "$H"
  git clone -q "$SRC" "$D" && git -C "$D" checkout -q v1
  seed_state "$D"
}
seed_state() {  # seed_state DIR
  local f
  for f in $STATE; do
    ( umask 077; mkdir -p "$1/$(dirname "$f")"; printf 'kept: %s\n' "$f" >"$1/$f" )
  done
  printf 'stale\n' >"$1/.python3-path"
}
sums() {  # sums DIR: one line per state file (mode, then content), so a lost file, a changed byte or a loosened mode all show
  local f
  for f in $STATE; do printf '%s %s %s\n' "$f" "$(ls -ld "$1/$f" 2>/dev/null | cut -c1-10)" "$(cat "$1/$f" 2>/dev/null || echo MISSING)"; done
  ls -ld "$1/app" 2>/dev/null | cut -c1-10
}
choice() {  # choice VERB: bin/lib/hmd_pair_optin.py on $PROJ, with $H as the account database's home for this account
  HEIMDALL_HOME="$D" HOME="$H" python3 -I - "$REPO/bin/lib" "$H" "$1" "$PROJ" <<'PY'
import pwd, sys, types
lib, home, verb, repo = sys.argv[1:5]
pwd.getpwuid = lambda uid: types.SimpleNamespace(pw_dir=home)
sys.path.insert(0, lib)
import hmd_pair_optin
sys.exit(hmd_pair_optin.main([verb, "--repo", repo]))
PY
}
run_reinstall() {  # run_reinstall LAUNCHER -> RC, OUT: `hmd --reinstall --yes` for $H, the fakes first on PATH (FAKE_* from the caller's environment)
  OUT="$(cd "$H" && PATH="$FAKEBIN:$PATH" HOME="$H" FAKE_SRC="$SRC" FAKE_INSTALLER="$T/installer.sh" FAKE_PROFILE_SEEN="$T/profile.seen" \
         bash "$1" --reinstall --yes 2>&1 </dev/null)"; RC=$?
}
leftovers() { ( cd "$H" && ls -d .heimdall.reinstall.* 2>/dev/null | tr '\n' ' ' ); }
untouched() {  # untouched LABEL BEFORE: the previous install is in place as it was, the recorded off still off, nothing left beside it
  if [ "$RC" -ne 0 ]; then ok "$1: exit status says it failed"; else bad "$1: exit status says it failed" "rc=0 out=$OUT"; fi
  is "$1: the program is still the previous one" v1 "$(cat "$D/bin/program" 2>/dev/null)"
  is "$1: every piece of state is as it was" "$2" "$(sums "$D")"
  is "$1: the recorded off is still read as off" off "$(choice state)"
  is "$1: nothing is left beside the install" "" "$(leftovers)"
}

echo "reinstall-keeps-state"

# ── R1/R2/R3: a reinstall of a full install with a recorded off ──
new_home full; : >"$D/setup-done"; choice off
is "control: the off is recorded before the reinstall" off "$(choice state)"
BEFORE="$(sums "$D")"
run_reinstall "$D/bin/heimdall"
is "R1 hmd --reinstall exits 0" 0 "$RC"
is "R1 every piece of state survives, content and mode" "$BEFORE" "$(sums "$D")"
is "R1 the recorded off is still read as off" off "$(choice state)"
is "R1 what the installer put beside old state is kept too" new "$(cat "$D/receipts/new" 2>/dev/null)"
is "R2 a changed program file is the new release's" v2 "$(cat "$D/bin/program" 2>/dev/null)"
if [ ! -e "$D/bin/dropped-in-v2" ]; then ok "R2 a file the new release dropped is not brought back"; else bad "R2 a file the new release dropped is not brought back"; fi
if [ ! -e "$D/.python3-path" ]; then ok "R2 the stale interpreter cache is not carried"; else bad "R2 the stale interpreter cache is not carried"; fi
is "R3 an install with no profile record stays full" full "$(cat "$T/profile.seen" 2>/dev/null)"
if [ ! -e "$D/profile.json" ]; then ok "R3 ...and gets no record it did not have"; else bad "R3 ...and gets no record it did not have" "$(cat "$D/profile.json")"; fi
is "R1 nothing is left beside the install" "" "$(leftovers)"

# ── R3: a lean install ──
new_home lean; printf '{"profile": "lean"}\n' >"$D/profile.json"
run_reinstall "$D/bin/heimdall"
is "R3 a lean install is decided lean again" lean "$(cat "$T/profile.seen" 2>/dev/null)"
is "R3 ...and keeps its record" '{"profile": "lean"}' "$(cat "$D/profile.json" 2>/dev/null)"

# ── R4: the download fails; the installer stops halfway; the reinstall is interrupted ──
new_home nocurl; choice off; BEFORE="$(sums "$D")"
FAKE_CURL_FAILS=1 run_reinstall "$D/bin/heimdall"
untouched "R4 download fails" "$BEFORE"

new_home halfway; choice off; BEFORE="$(sums "$D")"
FAKE_INSTALLER_FAILS=1 run_reinstall "$D/bin/heimdall"
untouched "R4 installer stops halfway" "$BEFORE"

new_home killed; choice off; BEFORE="$(sums "$D")"
( cd "$H" && PATH="$FAKEBIN:$PATH" HOME="$H" FAKE_SRC="$SRC" FAKE_INSTALLER="$T/installer.sh" FAKE_PROFILE_SEEN="$T/profile.seen" \
    FAKE_INSTALLER_HANGS="$T/hanging" exec bash "$D/bin/heimdall" --reinstall --yes >"$T/killed.log" 2>&1 </dev/null ) &
KILLPID=$!
for _ in $(seq 1 100); do [ ! -e "$T/hanging" ] || break; sleep 0.1; done
kill -TERM "$KILLPID" 2>/dev/null; wait "$KILLPID"; RC=$?; OUT="$(cat "$T/killed.log")"
untouched "R4 interrupted" "$BEFORE"

# ── R5: the new release cannot take the state ──
new_home clash; choice off; BEFORE="$(sums "$D")"
FAKE_RELEASE=origin/clash run_reinstall "$D/bin/heimdall"
untouched "R5 state cannot be carried" "$BEFORE"

# ── R6: a home holding state and no clone (the plugin lives elsewhere) ──
H="$T/stateonly"; D="$H/.heimdall"; mkdir -p "$D"; seed_state "$D"; choice off; BEFORE="$(sums "$D")"
run_reinstall "$SRC/bin/heimdall"
is "R6 a state-only home: exit 0" 0 "$RC"
is "R6 ...every piece of state survives" "$BEFORE" "$(sums "$D")"
is "R6 ...the recorded off is still off" off "$(choice state)"
is "R6 ...and the program is installed" v2 "$(cat "$D/bin/program" 2>/dev/null)"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
