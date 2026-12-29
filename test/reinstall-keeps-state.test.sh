#!/usr/bin/env bash
#
# reinstall-keeps-state.test.sh -- `hmd --reinstall`, `hmd update` and install.sh change the program in ~/.heimdall in place; what is the person's never gets lost.
#
# ~/.heimdall is the plugin clone AND the person's state: a recorded `hmd app disconnect` (app/pair-optin), relay approvals, signing keys, settings. A lost record
# reads as the default (on), and then a session start sends the GitHub token. So the home is never moved, renamed or removed, and a run stopped anywhere leaves it whole.
#
# THE CONTRACT
#   R1  the same directory afterwards, every piece of state with its content and mode, the recorded off still read; the program is the pinned release's
#   R2  a tracked edit, and a file in the release's way, are copied beside the home first, and the run says where
#   R3  a home with no clone, or a broken one, is refreshed too
#   R4  a failed download or fetch changes nothing; a failed installer leaves the new program and the state, and a second run finishes
#   R5  TERM or KILL during the fetch, or while files are being replaced: state intact, and a second run finishes without inventing edits
#   R6  a disconnect made while it runs survives
#   R7  nothing runs the installer over a home with no clone: the installer clones into it, and removes it when that fails
#   R8  commits of the person's own on an installer install (a shallow clone at a tag, with no origin/main to count from): `hmd update` and the background update stop,
#       also when they tagged or pushed them, to a branch of the release repository or the main of the fork their clone comes from, or cut the history off there, and when git cannot tell; install.sh keeps them under a ref and
#       says which. Git never answering is such a case: it is ended with all that it started. No partial clone is made for the question, and a home that is one fetches nothing.
#       An install, of a release or of main, with no change of theirs is never stopped. Files of theirs in the way stop install.sh with nothing changed, and are named
#   R9  install.sh stopped while git puts the release in place, over a home with no clone, over an install, or in an empty HOME: killed, given up, or with a file git could
#       not write whole (which git calls done). It never says it finished, no state is touched, and the same command run again finishes, a newer release included. A file of
#       theirs written in between stops it and stays. While another installer runs, nothing is touched. A home that appears during the first fetch stops it, and gets nothing put
#       inside. `hmd update` and `hmd --reinstall` finish such a home too
#   R10 `hmd --reinstall` over a commit of theirs, also when they tagged or pushed it or cut the history off there, or git cannot tell which commits are theirs or show them in a patch: the files it changed are copied beside the home, the ones
#       it added (records among them) stay, and it keeps a name. install.sh stops when the clone has lost a file of that commit: the one on disk is the last copy
#   R11 a directory, link or file of theirs where the release dropped a file, or the directory it was in, stays and does not stop `hmd --reinstall`. One where the release has a
#       file does, with nothing changed
#
# HERMETIC. HOME, the release and the project are throwaway; `curl` is a fake that hands out a stand-in for install.sh with install.sh's two paths (upgrade a clone;
# else clone, and remove the directory when that fails), so nothing touches the network or the operator's ~/.heimdall. R8 and R9 run the real install.sh, ended where its
# fetch step ends: the rest of it is test/use-cases/journeys/01.
# budget: about 130 s solo (measured): small local clones, installs and updates, one after another.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; [ -z "${2:-}" ] || printf '       %s\n' "$2"; }
is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$2] got [$3]"; fi; }
fails() { if [ "$RC" -ne 0 ]; then ok "$1: exit status says it failed"; else bad "$1: exit status says it failed" "rc=0 out=$OUT"; fi; }

T="$(mktemp -d "${TMPDIR:-/tmp}/reinstall-state.XXXXXX")" || exit 1
T="$(cd "$T" && pwd -P)"
trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
unset HEIMDALL_HOME HEIMDALL_REF HEIMDALL_REPO HEIMDALL_INSTALL_ARTIFACT HEIMDALL_VERIFY_ONLY CLAUDE_PLUGIN_ROOT HMD_LAUNCHER_PID HMD_RELAUNCHED HMD_RESUME_SESSION_ID WORK_DIR 2>/dev/null || true
export HEIMDALL_NO_INTRO=1 HEIMDALL_NO_UPDATE_CHECK=1
SRC="$T/src"; FAKEBIN="$T/fakebin"; PROJ="$T/proj"; REALGIT="$(command -v git)"
mkdir -p "$SRC/bin/lib" "$SRC/.claude-plugin" "$FAKEBIN" "$PROJ"

# ── the releases: the real launcher and helpers plus stand-in program files ──────────────────────────────────────
cp "$REPO/.gitignore" "$SRC/"
cp "$REPO/bin/heimdall" "$REPO/bin/heimdall-autoupdate" "$SRC/bin/"
for f in hmd_own_commits.sh hmd_reinstall.py hmd_relay_approval.py hmd_pair_optin.py heimdall-verify.sh; do
  [ ! -f "$REPO/bin/lib/$f" ] || cp "$REPO/bin/lib/$f" "$SRC/bin/lib/"
done
printf '{"name":"hmd","version":"1.0.0"}\n' >"$SRC/.claude-plugin/plugin.json"
printf '# stand-in for the installed installer: takes --reset\n: >"$INSTALLER_RAN"\n' >"$SRC/install.sh"
printf 'v1\n' >"$SRC/bin/program"; printf 'v1\n' >"$SRC/bin/dropped-in-v2"; printf 'old case\n' >"$SRC/bin/Cased"
mkdir "$SRC/linked" "$SRC/filed"; printf 'v1\n' >"$SRC/linked/page"; printf 'v1\n' >"$SRC/filed/page"
hours() { echo "@$(( $(date +%s) + $1 * 3600 )) +0000"; }   # hours N: the time that many hours from now, for git
git -C "$SRC" init -q && git -C "$SRC" symbolic-ref HEAD refs/heads/main && git -C "$SRC" add -A && GIT_COMMITTER_DATE="$(hours -1000)" git -C "$SRC" commit -qm v1 && git -C "$SRC" tag v1 && git -C "$SRC" tag v1.0.0
printf 'v2\n' >"$SRC/bin/program"; printf 'v2\n' >"$SRC/bin/added-in-v2"; git -C "$SRC" rm -q bin/dropped-in-v2 bin/Cased linked/page filed/page; printf 'new case\n' >"$SRC/bin/cased"
head -c 2000000 /dev/zero | tr '\0' a >"$SRC/bin/large"   # larger than anything else here, and next to nothing in a pack
git -C "$SRC" add -A && git -C "$SRC" commit -qm v2 && git -C "$SRC" tag v2 && git -C "$SRC" tag v2.0.0
git -C "$SRC" checkout -q -b next && printf 'v3\n' >"$SRC/bin/program" && git -C "$SRC" commit -qam v3 && git -C "$SRC" tag v3 && git -C "$SRC" tag v3.0.0 && git -C "$SRC" checkout -q -

# ── fakes ────────────────────────────────────────────────────────────────────────────────────────────────────────
cat >"$FAKEBIN/curl" <<'SH'
#!/bin/sh
echo "$*" >>"$CURL_LOG"
[ -z "${FAKE_CURL_FAILS:-}" ] || exit 22
out=""
while [ $# -gt 0 ]; do [ "$1" != "-o" ] || { out="$2"; shift; }; shift; done
if [ -n "$out" ]; then cat "$FAKE_INSTALLER" >"$out"; else cat "$FAKE_INSTALLER"; fi
SH
# git, with a hook: the first fetch or clone OF THE RELEASE runs the script $DURING names (TOOL_PID: the process that started git). The command $FAIL_GIT names fails, the one $HANG_GIT
# names never answers, and OLD_GIT makes it a git from before GIT_NO_LAZY_FETCH.
# A PARTIAL CLONE IS REFUSED HERE, AND WRITTEN DOWN, BEFORE ANY GIT RUNS. In one, git fetches what is missing from inside any command, and from a repository whose history is cut off each such
# fetch starts the next, until the account can start no process at all. A test that let that happen would be the accident itself.
cat >"$FAKEBIN/git" <<'SH'
#!/bin/sh
case " $* " in *" --filter="*|*" --filter "*) echo "$*" >>"$PARTIAL"; echo "fatal: a partial clone" >&2; exit 128 ;; esac   # not --filters, which is about the content of a file
case "${FAIL_GIT:+ $* }" in *" ${FAIL_GIT:-} "*) echo "fatal: $FAIL_GIT was told to fail" >&2; exit 128 ;; esac
case "${HANG_GIT:+ $* }" in *" ${HANG_GIT:-} "*) exec sh "$ENDLESS.sh" ;; esac
[ -z "${OLD_GIT:-}" ] || unset GIT_NO_LAZY_FETCH
case " $* " in
  *" fetch "*" $FAKE_SRC "*|*" clone "*" $FAKE_SRC "*)
    if [ -n "${DURING:-}" ] && [ ! -e "$DURING.done" ]; then : >"$DURING.done"; TOOL_PID=$PPID sh "$DURING"; [ ! -e "$DURING.stop" ] || exit 1; fi ;;
  *" fetch "*" origin "*)   # the lock git holds while it fetches a shallow history, left behind
    if [ -n "${KILL_AT_FETCH:-}" ]; then : >"$2/.git/shallow.lock"; kill -9 "$(cat "$INSTALLER_PID")"; exit 1; fi ;;
esac
exec "$REALGIT" "$@"
SH
printf '#!/bin/sh\n[ "${1:-}" != --version ] || echo "2.1.323 (Claude Code)"\nexit 0\n' >"$FAKEBIN/claude"
chmod +x "$FAKEBIN/curl" "$FAKEBIN/git" "$FAKEBIN/claude"
# the git that never answers: it starts one more of itself every tenth of a second. 60 at most, and each is gone by itself after 20 s, whatever the code under test does
cat >"$T/endless.sh" <<'SH'
echo $$ >>"$ENDLESS"
[ "$(wc -l <"$ENDLESS")" -ge 60 ] || { ( sleep 0.1; exec sh "$0" ) & }
exec sleep 20
SH
cat >"$T/installer.sh" <<'SH'
set -e
DEFAULT_REF="v2"
h="$HOME/.heimdall"; ref="${HEIMDALL_REF:-$DEFAULT_REF}"
: >"$INSTALLER_RAN"
if [ -d "$h/.git" ]; then
  git -C "$h" remote set-url origin "$HEIMDALL_REPO" 2>/dev/null || git -C "$h" remote add origin "$HEIMDALL_REPO"
  git -C "$h" fetch -q origin "$ref" && git -C "$h" checkout -q FETCH_HEAD
else
  git clone -q "$HEIMDALL_REPO" "$h" || { rm -rf "$h"; exit 1; }
fi
[ -z "${INSTALLER_FAILS:-}" ] || exit 1
SH
cat >"$T/choice.py" <<'PY'
import pwd, sys, types
lib, home, verb, repo = sys.argv[1:5]
pwd.getpwuid = lambda uid: types.SimpleNamespace(pw_dir=home)
sys.path.insert(0, lib)
import hmd_pair_optin
sys.exit(hmd_pair_optin.main([verb, "--repo", repo]))
PY
# the tool's own main(), signalled right after it has put the first file under bin/ in place
cat >"$T/stop_replacing.py" <<'PY'
import importlib.util, os, signal, sys
spec = importlib.util.spec_from_file_location("hmd_reinstall", sys.argv[1])
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)
real, inside = os.replace, os.path.join(os.path.expanduser("~"), ".heimdall", "bin")


def replace(source, target):
    real(source, target)
    if target.startswith(inside):
        os.kill(os.getpid(), getattr(signal, "SIG" + sys.argv[2]))


os.replace = replace
sys.exit(tool.main())
PY

STATE="app/relay-approved continue/record handoff/ledger pki/dev.seed signing/key gh-app/key.pem team.json cp-endpoint.json remote.json identity.json local.json ai-backend profile.json memory/note receipts/old .heimdall/telemetry/events"

seed_state() { local f; for f in $STATE; do ( umask 077; mkdir -p "$1/$(dirname "$f")"; printf 'kept: %s\n' "$f" >"$1/$f" ); done; printf 'stale\n' >"$1/.python3-path"; }
new_home() {  # new_home NAME -> H (the account's home), D (its ~/.heimdall): release v1 installed, holding a used install's state, the off recorded
  H="$T/$1"; D="$H/.heimdall"; mkdir -p "$H"
  "$REALGIT" clone -q "$SRC" "$D" && "$REALGIT" -C "$D" checkout -q v1
  chmod 700 "$D"; seed_state "$D"; choice off
  BEFORE="$(sums)"; INODE="$(inode)"
}
sums() { local f; ls -ld "$D" | cut -c1-10; ls -ld "$D/app" | cut -c1-10
  for f in $STATE; do printf '%s %s %s\n' "$f" "$(ls -ld "$D/$f" 2>/dev/null | cut -c1-10)" "$(cat "$D/$f" 2>/dev/null || echo MISSING)"; done; }
inode() { ls -di "$D" | awk '{print $1}'; }
choice() { HEIMDALL_HOME="$D" HOME="$H" python3 -I "$T/choice.py" "$REPO/bin/lib" "$H" "$1" "$PROJ"; }
renv() {  # renv CMD...: CMD in $H as that account, the fakes first on PATH
  ( cd "$H" && env PATH="$FAKEBIN:$PATH" HOME="$H" REALGIT="$REALGIT" FAKE_SRC="$SRC" FAKE_INSTALLER="$T/installer.sh" INSTALLER_RAN="$T/installer.ran" \
      CURL_LOG="$T/curl.log" PARTIAL="$T/partial" ENDLESS="$T/endless" HEIMDALL_REPO="${USE_REPO:-$SRC}" "$@" 2>&1 </dev/null ); }
run() { rm -f "$T/installer.ran" "$T/curl.log"; OUT="$(renv "$@")"; RC=$?; }
reinstall() { run bash "${1:-$D/bin/heimdall}" --reinstall --yes; }
awk '/── Install profile: lean or full/ { print "  echo \"upgrading=$UPGRADING\"; exit 0\n}\nmain \"$@\""; exit } { print }' "$REPO/install.sh" >"$T/install-fetch.sh"
installer() {  # installer REF [VAR=VALUE...]: the real one, over whatever $H holds
  local ref="$1"; shift
  run env HEIMDALL_REPO="file://$SRC" HEIMDALL_REF="$ref" CI=1 INSTALLER_PID="$T/installer.pid" "$@" sh -c 'echo $$ >"$INSTALLER_PID"; exec bash "$0"' "$T/install-fetch.sh"
}
# stopped HOW REF: that installer, stopped once git has written the files before bin/program. kill: bin/program is cut short, and git and the installer die there. fail: git gives up
# there. short: bin/large cannot be written whole (no file may grow past 1500 KB), which git does not count as a failure
printf 'bin/program filter=stop\n' >"$T/attributes"
printf 'printf v >bin/program; kill -9 "$(cat "$INSTALLER_PID")" "$PPID"; sleep 1\n' >"$T/cut-short.sh"
stopped() {
  local at="exec sh '$T/cut-short.sh'"
  if [ "$1" = short ]; then trap '' XFSZ; OUT="$( ulimit -f 1500; installer "$2"; printf '%s' "$OUT"; exit "$RC" )"; RC=$?; trap - XFSZ; return; fi
  [ "$1" = kill ] || at=false
  installer "$2" GIT_CONFIG_COUNT=4 GIT_CONFIG_KEY_0=core.attributesFile GIT_CONFIG_VALUE_0="$T/attributes" GIT_CONFIG_KEY_1=filter.stop.smudge GIT_CONFIG_VALUE_1="$at" \
    GIT_CONFIG_KEY_2=filter.stop.clean GIT_CONFIG_VALUE_2=cat GIT_CONFIG_KEY_3=filter.stop.required GIT_CONFIG_VALUE_3=true
}
marks() { ls "$D/.git" 2>/dev/null | grep -E 'lock|hmd-install' | tr '\n' ' '; }   # what only a run that did not finish leaves in the clone
left() { marks; ls -A "$H" | grep -v '^\.heimdall$' | tr '\n' ' '; }                # and beside the home
new_install() {  # new_install NAME [REF [VAR=VALUE...]] -> H, D: what install.sh makes, a shallow clone at one tag, with the person's state in it and the off recorded
  H="$T/$1"; D="$H/.heimdall"; mkdir -p "$H"; installer "${2:-v1}" "${@:3}"; seed_state "$D"; choice off; BEFORE="$(sums)"; INODE="$(inode)"
}
own_commit() { printf 'committed\n' >"$D/bin/program"; "$REALGIT" -C "$D" commit -qam mine; MINE="$("$REALGIT" -C "$D" rev-parse HEAD)"; }
their_work() { printf 'added\n' >"$D/bin/theirs"; "$REALGIT" -C "$D" add -A; own_commit; }   # it changes a file of the release and adds one, and tracks the records git does not ignore
# What makes a commit of theirs no release: a tag in the clone; a repository of their own that has it; and in hmd's repository a pull request, or a branch and a tag that is no version;
# and a history cut off at it, as a shallow fetch of it leaves the clone
tagged() { "$REALGIT" -C "$D" tag v1-mine || bad "(setup) their commit has no tag"; }
pushed() {
  "$REALGIT" clone -q --bare "$SRC" "$H/fork.git" && "$REALGIT" -C "$D" remote add "${1:-fork}" "$H/fork.git" && "$REALGIT" -C "$D" push -q "${1:-fork}" HEAD:refs/heads/mine \
    && "$REALGIT" -C "$D" fetch -q "${1:-fork}" mine || bad "(setup) their commit is not pushed, and fetched back"
}
proposed() { "$REALGIT" -C "$D" push -q origin "HEAD:refs/pull/${H##*/}/head" || bad "(setup) their commit is in no pull request"; }
forked() {   # and their clone comes from it: its main is that commit
  "$REALGIT" -C "$D" remote remove origin; pushed origin
  "$REALGIT" -C "$D" push -q -f origin HEAD:refs/heads/main && "$REALGIT" -C "$D" fetch -q origin +main:refs/remotes/origin/main || bad "(setup) their commit is not on their fork's main"
}
branched() { "$REALGIT" -C "$D" push -q origin "HEAD:refs/heads/${H##*/}" "HEAD:refs/tags/v1-${H##*/}" || bad "(setup) their commit is no branch of the release repository"; }
shortened() { pushed; "$REALGIT" -C "$D" fetch -q --depth 1 fork mine && grep -q "$MINE" "$D/.git/shallow" || bad "(setup) the history is not cut off at their commit"; }
background() { run env HEIMDALL_HOME="$D" HEIMDALL_LATEST_OVERRIDE=99.0.0 bash "$D/bin/heimdall-autoupdate" --force; }
kept_ref() { "$REALGIT" -C "$D" for-each-ref --format='%(refname)' refs/hmd; }
update() { run env HEIMDALL_HOME="$D" HEIMDALL_LATEST_OVERRIDE=99.0.0 bash "$D/bin/heimdall" update; }
downloaded() { [ -s "$T/curl.log" ] && echo yes || echo no; }
own_commits() { run "$@" sh -c 'exec bash "$0" "$@" 2>/dev/null' "$D/bin/lib/hmd_own_commits.sh" "$D" "${USE_REPO:-$SRC}"; }   # own_commits [env VAR=VALUE...]: the rule itself, on $D
# ended: whether the git that never answers was started and stopped before its 60, and how many of its processes still run. One that was about to be started has shown itself after 0.3 s, and
# those on their way out get a moment more
ended() {
  local n=0 up=0; sleep 0.3
  while up="$(ps -o stat= -p "$(paste -s -d, "$T/endless" 2>/dev/null)" 2>/dev/null | grep -vc '^Z')"; [ "$up" -gt 0 ] && [ "$n" -lt 30 ]; do sleep 0.1; n=$((n + 1)); done
  echo "$([ -s "$T/endless" ] && [ "$(wc -l <"$T/endless")" -lt 60 ] && echo stopped || echo no) $up"; rm -f "$T/endless"
}
where() { echo "$(program) $([ "$("$REALGIT" -C "$D" rev-parse HEAD)" = "$MINE" ] && echo theirs || echo moved)"; }   # the program and HEAD, "committed theirs" while their commit is checked out
says() { case "$OUT" in *"$2"*) ok "$1" ;; *) bad "$1" "no [$2] in: $OUT" ;; esac; }
beside() { ( cd "$H" && ls -d .heimdall.edits-* .heimdall.staging.* 2>/dev/null | tr '\n' ' ' ); }
program() { cat "$D/bin/program" 2>/dev/null; }
head_is() { [ "$("$REALGIT" -C "$D" rev-parse HEAD 2>/dev/null)" = "$("$REALGIT" -C "$SRC" rev-parse "$1^{commit}")" ] && echo "$1" || echo other; }
intact() {  # intact LABEL: the same directory, every piece of state as it was, the off still off
  is "$1: the home is the same directory" "$INODE" "$(inode)"
  is "$1: every piece of state is as it was" "$BEFORE" "$(sums)"
  is "$1: the recorded off is still read as off" off "$(choice state)"
}
finished() {  # finished LABEL [kept]: the release is in place; `kept`: no clone said which files were the program's, so one the release dropped stays
  is "$1: exit 0 (${OUT##*$'\n'})" 0 "$RC"
  is "$1: the program, its removals and HEAD are the release's" "v2 v2 ${2:-gone} v2" "$(program) $(cat "$D/bin/added-in-v2" 2>/dev/null) $([ -e "$D/bin/dropped-in-v2" ] && echo kept || echo gone) $(head_is v2)"
  is "$1: git sees no tracked change" "" "$("$REALGIT" -C "$D" -c core.filemode=false status --porcelain --untracked-files=no)"
  intact "$1"
}

echo "reinstall-keeps-state"

new_home full
is "control: the off is recorded before the reinstall" off "$(choice state)"
reinstall
finished "R1"
is "R1 the installer ran its setup steps" yes "$([ -e "$T/installer.ran" ] && echo yes || echo no)"
is "R1 a stale interpreter cache is cleared" gone "$([ -e "$D/.python3-path" ] && echo kept || echo gone)"
is "R1 nothing was saved aside, nothing was left beside the home" "" "$(beside)"
is "R1 a file the release renamed by case only is there, under its new name" "new case cased" "$(cat "$D/bin/cased" 2>/dev/null | tr '\n' ' ')$(ls "$D/bin" | grep -ix cased)"

new_home edits; printf 'my edit\n' >"$D/bin/program"; printf 'my file\n' >"$D/bin/added-in-v2"
reinstall
finished "R2"
box="$(ls -d "$H"/.heimdall.edits-* 2>/dev/null | head -n 1)"
is "R2 the edit is saved beside the home" "my edit" "$(cat "$box/files/bin/program" 2>/dev/null)"
is "R2 so is the file the release had a use for" "my file" "$(cat "$box/files/bin/added-in-v2" 2>/dev/null)"
is "R2 with a patch of the tracked edit" 1 "$(grep -c '^+my edit' "$box/changes.patch" 2>/dev/null)"
case "$OUT" in *"$box"*) ok "R2 the run says where" ;; *) bad "R2 the run says where" "$OUT" ;; esac

new_home commits; printf 'committed\n' >"$D/bin/program"; "$REALGIT" -C "$D" commit -qam mine; mine="$("$REALGIT" -C "$D" rev-parse HEAD)"
reinstall
finished "R2 commits"
box="$(ls -d "$H"/.heimdall.edits-* 2>/dev/null | head -n 1)"
is "R2 a committed edit is saved beside the home too" 1 "$(grep -c '^+committed' "$box/commits.patch" 2>/dev/null)"
case "$OUT" in *"$box"*) ok "R2 and the run says where" ;; *) bad "R2 and the run says where" "$OUT" ;; esac
is "R2 and the commit stays in the clone, under a ref" "$mine" "$("$REALGIT" -C "$D" for-each-ref --format='%(objectname)' refs/hmd/before-reinstall | head -n 1)"

new_home noclone; rm -rf "$D/.git"
reinstall "$SRC/bin/heimdall"
finished "R3 no clone" kept
new_home broken; : >"$D/.git/HEAD"
reinstall
finished "R3 broken clone" kept
is "R3 the unreadable clone is kept, not deleted" 1 "$(ls -d "$D"/.git.broken-* 2>/dev/null | wc -l | tr -d ' ')"

new_home locks; : >"$D/.git/index.lock"; : >"$D/.git/HEAD.lock"; : >"$D/.git/shallow.lock"
reinstall; finished "R3 a killed git's locks"
new_home missing; printf 'committed\n' >"$D/bin/program"; "$REALGIT" -C "$D" commit -qam mine
blob="$("$REALGIT" -C "$D" rev-parse HEAD:bin/heimdall)"; rm -f "$D/.git/objects/${blob:0:2}/${blob:2}"
is "control: the clone is missing an object" no "$("$REALGIT" -C "$D" cat-file -e "$blob" 2>/dev/null && echo yes || echo no)"
reinstall; finished "R3 a clone missing an object"
is "R3 a clone missing an object is kept, not deleted" 1 "$(ls -d "$D"/.git.broken-* 2>/dev/null | wc -l | tr -d ' ')"
is "R3 a clone missing an object: their commit is saved all the same, and no other file is taken for an edit" "1 ./bin/program" "$(cat "$H"/.heimdall.edits-*/commits.patch 2>/dev/null | grep -c '^+committed') $(cd "$H"/.heimdall.edits-*/files 2>/dev/null && find . -type f)"
new_home shallow; rm -rf "$D/.git"; "$REALGIT" clone -q --depth 1 --branch v1 "file://$SRC" "$T/shallow.git" && mv "$T/shallow.git/.git" "$D/.git"
"$REALGIT" -C "$D" checkout -qf v1 && "$REALGIT" -C "$D" sparse-checkout set --no-cone '/bin/' '/.claude-plugin/'
is "control: a shallow clone with a sparse tree, as a lean install is" "yes no" "$("$REALGIT" -C "$D" rev-parse --is-shallow-repository | sed s/true/yes/) $([ -e "$D/install.sh" ] && echo yes || echo no)"
reinstall; finished "R3 shallow sparse clone"
is "R3 shallow sparse clone: nothing was taken for an edit" "" "$(beside)"
reinstall; finished "R3 a second run over it"
is "R3 a second run takes no upstream commit for one of the person's" "" "$(beside)"

new_home nocurl; FAKE_CURL_FAILS=1 reinstall
fails "R4 download fails"; intact "R4 download fails"
is "R4 download fails: the program is untouched" v1 "$(program)"
new_home nofetch; USE_REPO="$T/nowhere" reinstall
fails "R4 fetch fails"; intact "R4 fetch fails"
is "R4 fetch fails: the program is untouched, the installer never ran" "v1 no" "$(program) $([ -e "$T/installer.ran" ] && echo yes || echo no)"
new_home setup; INSTALLER_FAILS=1 reinstall
fails "R4 installer fails"; intact "R4 installer fails"
reinstall; finished "R4 second run"

for sig in TERM KILL; do
  new_home "fetch$sig"
  printf 'kill -%s "$TOOL_PID"; : >"$DURING.stop"; sleep 1\n' "$sig" >"$T/during$sig"
  DURING="$T/during$sig" reinstall
  fails "R5 $sig during the fetch"; intact "R5 $sig during the fetch"
  is "R5 $sig during the fetch: the program is untouched" v1 "$(program)"
  reinstall; finished "R5 after $sig during the fetch"
  is "R5 after $sig during the fetch: nothing left beside the home" "" "$(beside)"

  new_home "replace$sig"
  run python3 -I "$T/stop_replacing.py" "$D/bin/lib/hmd_reinstall.py" "$sig"
  fails "R5 $sig while replacing"; intact "R5 $sig while replacing"
  is "R5 $sig while replacing: it was halfway, HEAD still the old release" v1 "$(head_is v1)"
  reinstall; finished "R5 after $sig while replacing"
  is "R5 after $sig while replacing: the half-applied files are not taken for edits" "" "$(beside)"
done

new_home race; choice set
is "control: pairing is on before the run" on "$(choice state)"
printf 'HEIMDALL_HOME="%s" python3 -I "%s" "%s" "%s" off "%s"\n' "$D" "$T/choice.py" "$REPO/bin/lib" "$H" "$PROJ" >"$T/disconnect"
DURING="$T/disconnect" reinstall
is "R6 exit 0" 0 "$RC"
is "R6 the disconnect was made during the run" yes "$([ -e "$T/disconnect.done" ] && echo yes || echo no)"
is "R6 and it survives" off "$(choice state)"

new_home guard; rm -rf "$D/.git"
run bash "$D/bin/heimdall" update
fails "R7 hmd update"; intact "R7 hmd update"
is "R7 hmd update: neither the installer nor a download started" "no no" "$([ -e "$T/installer.ran" ] && echo yes || echo no) $([ -s "$T/curl.log" ] && echo yes || echo no)"
run bash "$D/bin/heimdall" reinstall --reset
fails "R7 hmd reinstall --reset"; intact "R7 hmd reinstall --reset"
is "R7 hmd reinstall --reset: the installer never ran" no "$([ -e "$T/installer.ran" ] && echo yes || echo no)"
run env HEIMDALL_HOME="$D" HEIMDALL_LATEST_OVERRIDE=99.0.0 bash "$D/bin/heimdall-autoupdate" update
fails "R7 heimdall-autoupdate"; intact "R7 heimdall-autoupdate"
is "R7 heimdall-autoupdate: nothing was even downloaded" no "$([ -s "$T/curl.log" ] && echo yes || echo no)"
case "$OUT" in *"hmd --reinstall"*) ok "R7 and it says what to run instead" ;; *) bad "R7 and it says what to run instead" "$OUT" ;; esac

# R8: what is the person's in an installer install
new_install ordinary
renv git clone -q --filter=tree:0 "$SRC" "$T/partial-1" >/dev/null; renv git clone -q --filter tree:0 "$SRC" "$T/partial-2" >/dev/null
is "control: this suite's git refuses a partial clone, however it is asked for, and writes it down" "2 " "$(wc -l <"$T/partial" | tr -d ' ') $(ls -d "$T"/partial-* 2>/dev/null)"; rm -f "$T/partial"
is "R8 control: an installer install is a shallow clone at a tag, with no origin/main" "0 true v1 none" "$RC $("$REALGIT" -C "$D" rev-parse --is-shallow-repository) $(head_is v1) $("$REALGIT" -C "$D" rev-parse -q --verify origin/main || echo none)"
update
is "R8 with no change of theirs, hmd update goes on to the download" yes "$(downloaded)"
installer v2
is "R8 with no change of theirs, install.sh updates it, and keeps no ref" "0 v2 v2 " "$RC $(program) $(head_is v2) $("$REALGIT" -C "$D" for-each-ref --format='%(refname)' refs/hmd)"
update
is "R8 so does hmd update once it has been updated" yes "$(downloaded)"
"$REALGIT" -C "$D" remote set-url origin "$T/nowhere"
update
is "R8 hmd update asks the repository releases come from, not the one this clone came from" yes "$(downloaded)"
run env -u HEIMDALL_REPO GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$SRC.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/randomittin/heimdall.git HEIMDALL_HOME="$D" \
  HEIMDALL_LATEST_OVERRIDE=99.0.0 bash "$D/bin/heimdall" update
is "R8 which is hmd's on GitHub when HEIMDALL_REPO names no other" yes "$(downloaded)"
USE_REPO="$T/nowhere" update
fails "R8 when git cannot tell whose the commits are, hmd update stops"; intact "R8 cannot tell"
is "R8 cannot tell: nothing was downloaded" no "$(downloaded)"
says "R8 cannot tell: it says what to do" "hmd --reinstall"
"$REALGIT" clone -q "$SRC" "$T/moving"   # hmd's repository, where main moves on
onward() { printf '%s\n' "$1" >"$T/moving/bin/program"; GIT_COMMITTER_DATE="$(hours "$2")" "$REALGIT" -C "$T/moving" commit -qam "$1"; }   # onward NAME HOURS: its next commit
of_main() { new_install "$1" main HEIMDALL_REPO="file://$T/moving"; }
onward main-1 1000; of_main updated; of_main reinstalled; onward main-2 999   # by a clock that is an hour behind
is "R8 control: an install of main, which has moved on: its history is cut off there, and nothing names it" "main-1 true 0" \
  "$(program) $("$REALGIT" -C "$D" rev-parse --is-shallow-repository) $("$REALGIT" ls-remote "$T/moving" | grep -c "$("$REALGIT" -C "$D" rev-parse HEAD)")"
for depth in 1 2; do "$REALGIT" clone -q --bare --depth "$depth" "file://$T/moving" "$T/cut-$depth.git"; done   # release repositories whose own history is cut off
USE_REPO="file://$T/cut-2.git" own_commits; is "R8 a release repository that is cut off itself, and holds the commit: it is a release's" "0 none" "$RC $OUT"
USE_REPO="file://$T/cut-1.git" own_commits; is "R8 one that is cut off after it: it counts as theirs" "0 $("$REALGIT" -C "$D" rev-parse HEAD)" "$RC $OUT"
cp -R "$T/moving/.git" "$T/worn.git"; old="$("$REALGIT" -C "$SRC" rev-parse v1:bin/dropped-in-v2)"; rm -f "$T/worn.git/objects/${old:0:2}/${old:2}"   # its first commit cannot be read any more
USE_REPO="file://$T/worn.git" own_commits
is "R8 main's history is asked for from the time of the commit in question on, and no further back" "0 none" "$RC $OUT"
USE_REPO="file://$T/moving" reinstall; finished "R8 hmd --reinstall over an install of main"
is "R8 hmd --reinstall over an install of main: nothing in it was taken for theirs" " " "$(beside) $(kept_ref)"
H="$T/updated"; D="$H/.heimdall"; USE_REPO="file://$T/moving" update
is "R8 hmd update goes on over an install of main" yes "$(downloaded)"
installer v2 HEIMDALL_REPO="file://$T/moving"
is "R8 install.sh updates an install of main, and keeps no ref" "0 v2 v2 " "$RC $(program) $(head_is v2) $(kept_ref)"
"$REALGIT" -C "$T/moving" checkout -q -b older v1 && "$REALGIT" -C "$T/moving" rm -q bin/lib/hmd_own_commits.sh && "$REALGIT" -C "$T/moving" commit -qm older && "$REALGIT" -C "$T/moving" checkout -q main
installer older HEIMDALL_REPO="file://$T/moving"
is "R8 back to a release from before hmd_own_commits.sh, the installed one says that nothing is theirs" "0 v1 " "$RC $(program) $(kept_ref)"
own_commit; installer older HEIMDALL_REPO="file://$T/moving"
is "R8 and with none left to say it, what is checked out counts as theirs, and is kept" "0 v1 $MINE" "$RC $(program) $("$REALGIT" -C "$D" for-each-ref --format='%(objectname)' refs/hmd)"

new_install mine; own_commit
update
is "R8 hmd update leaves a commit of theirs checked out, and downloads nothing" "committed theirs no" "$(where) $(downloaded)"
says "R8 hmd update says why" "1 local commit"
says "R8 and what to do" "hmd --reinstall"
background
is "R8 so does the background update" "committed theirs no" "$(where) $(downloaded)"
is "R8 and its log says why" 1 "$(grep -c 'own-commits=1' "$D/autoupdate.log" 2>/dev/null)"
installer v2
is "R8 install.sh updates over it" "0 v2 v2" "$RC $(program) $(head_is v2)"; intact "R8 install.sh"
ref="$("$REALGIT" -C "$D" for-each-ref --format='%(refname)' --points-at "$MINE" refs/hmd)"
is "R8 and the commit is kept under a ref" yes "$([ -n "$ref" ] && echo yes || echo no)"
says "R8 which it names" "${ref:-refs/hmd/}"
for how in tagged pushed forked proposed branched shortened; do
  new_install "$how"; their_work; "$how"
  update; is "R8 $how: a commit of theirs all the same: hmd update leaves it" "committed theirs no" "$(where) $(downloaded)"
  background; is "R8 $how: so does the background update" "committed theirs no" "$(where) $(downloaded)"
  installer v2; ref="$(kept_ref)"
  is "R8 $how: install.sh updates over it, and keeps the commit with the records it tracks" "0 v2 v2 kept: signing/key" \
    "$RC $(program) $(head_is v2) $("$REALGIT" -C "$D" show "${ref:-none}:signing/key" 2>/dev/null)"
  says "R8 $how: and says where" "${ref:-refs/hmd/}"
done

new_install late v2; GIT_COMMITTER_DATE="$(hours 2000)" own_commit; USE_REPO="file://$T/worn.git" own_commits
is "R8 a commit of theirs newer than main: main's history is asked for from the release it is made on" "0 $MINE" "$RC ${OUT%% *}"

mkdir "$T/temporary" "$T/noperl"
for at in ls-remote clone; do   # clone: main's history is asked for because a commit of theirs is checked out
  new_install "hung-$at"; own_commit
  HANG_GIT=$at HMD_OWN_COMMITS_TIMEOUT_S=3 TMPDIR="$T/temporary" update
  fails "R8 git $at never answers: hmd update stops"
  says "R8 git $at never answers: it cannot tell, and says so" "git could not tell"
  is "R8 git $at never answers: nothing was changed or downloaded" "committed theirs no" "$(where) $(downloaded)"
  is "R8 git $at never answers: all that it started is ended with it, and nothing is left behind" "stopped 0 " "$(ended) $(ls -A "$T/temporary")"
done
HANG_GIT=ls-remote renv perl -e 'setpgrp(0, 0); open my $f, ">", shift; print $f $$; close $f; exec @ARGV' "$T/group" bash "$D/bin/lib/hmd_own_commits.sh" "$D" "$SRC" >/dev/null &
for n in $(seq 100); do [ ! -s "$T/endless" ] || break; sleep 0.1; done
kill -TERM -- "-$(cat "$T/group")"; wait $! 2>/dev/null
is "R8 told to stop while git is asked, it ends git and all that it started" "stopped 0" "$(ended)"
"$REALGIT" -C "$D" checkout -q -b theirs; HANG_GIT="--verify HEAD" HMD_OWN_COMMITS_TIMEOUT_S=3 own_commits   # on a branch, git's own "no such commit" there means that nothing is theirs
is "R8 a time limit that is up is no answer: it is not taken for none" "1  stopped 0" "$RC $OUT $(ended)"
for tool in sh bash awk mktemp rm; do ln -s "$(command -v "$tool")" "$T/noperl/$tool"; done; ln -s "$REALGIT" "$T/noperl/git"
own_commits env PATH="$T/noperl"; is "R8 it tells on a machine without perl too" "0 $MINE" "$RC ${OUT%% *}"
# a home that is a partial clone: asked about a commit it does not have, git would fetch it from origin, from inside the command. This origin serves nothing, and writes down that it was asked
printf '#!/bin/sh\necho asked >>"%s"\nexit 1\n' "$T/asked" >"$T/serve"; chmod +x "$T/serve"
"$REALGIT" -C "$D" config core.repositoryformatversion 1; "$REALGIT" -C "$D" config extensions.partialClone origin
"$REALGIT" -C "$D" config remote.origin.promisor true; "$REALGIT" -C "$D" config remote.origin.uploadpack "$T/serve"
for old in "" 1; do
  OLD_GIT=$old own_commits
  is "R8 a home that is a partial clone${old:+, with an older git}: its origin is asked for nothing" "0 $MINE no" "$RC ${OUT%% *} $([ -e "$T/asked" ] && echo asked || echo no)"
done

new_install on-main; their_work; forked; "$REALGIT" -C "$D" checkout -q -B main
is "R8 control: on the main of a clone of their fork, nothing is ahead of its origin" 0 "$("$REALGIT" -C "$D" rev-list --count origin/main..HEAD)"
update
is "R8 on the main of a clone of their fork: hmd update leaves a commit of theirs" "committed theirs no" "$(where) $(downloaded)"
says "R8 on the main of a clone of their fork: and says what to do" "hmd --reinstall"

new_install channel; their_work   # their branch goes on, and its next commit leaves the key to the disk alone; install.sh is told to install that branch
"$REALGIT" -C "$D" rm -q --cached signing/key && "$REALGIT" -C "$D" commit -qm 'not for git' && "$REALGIT" -C "$D" push -q origin HEAD:refs/heads/channel && "$REALGIT" -C "$D" reset -q "$MINE" || bad "(setup) no such branch"
installer channel
is "R8 a release that has their commit in its history is no reason not to keep it" "0 kept: signing/key" "$RC $("$REALGIT" -C "$D" show "$(kept_ref):signing/key" 2>/dev/null)"
before="$(kept_ref)"; installer channel
is "R8 and with nothing to move, nothing more is kept" "0 $before" "$RC $(kept_ref)"

new_install unkept; own_commit; "$REALGIT" -C "$D" update-ref refs/hmd v1   # a ref of this name leaves no room for one below it
installer v2
fails "R8 when the ref cannot be written, install.sh stops"
is "R8 with nothing changed" "committed theirs" "$(where)"
rm -f "$D/.git/objects/${MINE:0:2}/${MINE:2}"; run env HEIMDALL_HOME="$D" bash "$D/bin/heimdall-autoupdate" own-commits "$D"
is "R8 a commit of theirs that git has lost is not counted as none: there is no number" "1 " "$RC $OUT"

new_install way; printf 'their edit\n' >"$D/bin/program"; printf 'their file\n' >"$D/bin/added-in-v2"; echo bin/added-in-v2 >>"$D/.git/info/exclude"
installer v2
fails "R8 an edit in the way stops install.sh"
is "R8 with nothing changed: the edit, their file, HEAD" "their edit their file v1" "$(program) $(cat "$D/bin/added-in-v2") $(head_is v1)"
says "R8 and the edited file is named" "bin/program"
"$REALGIT" -C "$D" checkout -q -- bin/program
installer v2
fails "R8 so does a file of theirs that git ignores"
is "R8 which is left as it was" "their file v1" "$(cat "$D/bin/added-in-v2") $(head_is v1)"
says "R8 and named" "bin/added-in-v2"

# R9: install.sh stopped while the release goes in
no_clone() { H="$T/$1"; D="$H/.heimdall"; mkdir -p "$D"; seed_state "$D"; choice off; BEFORE="$(sums)"; INODE="$(inode)"; }   # the person's state and nothing else
large() { wc -c <"$D/bin/large" 2>/dev/null | tr -d ' '; }
for how in kill fail short; do
  for shape in no_clone new_install; do
    "$shape" "$how$shape"
    stopped "$how" v2
    fails "R9 $how, $shape"; intact "R9 $how, $shape"
    is "R9 $how, $shape: control: some of the release was in place, not all of it" "yes no" "$([ -e "$D/bin/added-in-v2" ] && echo yes) $([ "$(program) $(large)" = "v2 2000000" ] || echo no)"
    installer v2; finished "R9 $how, $shape, run again"
    is "R9 $how, $shape, run again: every file is whole, nothing is left behind" "2000000 " "$(large) $(left)"
    is "R9 $how, $shape, run again: it is the same kind of install" "$([ "$shape" = no_clone ] && echo upgrading=0 || echo upgrading=1)" "${OUT##*$'\n'}"
  done
done
H="$T/empty"; D="$H/.heimdall"; mkdir -p "$H"
stopped kill v2; fails "R9 kill, empty HOME"
installer v2
is "R9 kill, empty HOME, run again" "0 v2 v2 upgrading=0 " "$RC $(program) $(head_is v2) ${OUT##*$'\n'} $(left)"

H="$T/appears"; D="$H/.heimdall"; mkdir -p "$H"   # a session, say, makes the home and writes a record while the first clone is being fetched
printf 'mkdir -p "$HOME/.heimdall/app" && echo a record >"$HOME/.heimdall/app/record"\n' >"$T/appear"
installer v1 DURING="$T/appear" FAKE_SRC="file://$SRC"; fails "R9 a home that appears during the first fetch"
says "R9 a home that appears: it says so" "$D appeared"
is "R9 a home that appears: nothing is put in it, and nothing is taken out" "app a record" "$(ls -A "$D" | tr '\n' ' ' | sed 's/ $//') $(cat "$D/app/record")"
installer v1
is "R9 a home that appears, run again: the release goes in around what is there" "0 v1 v1 a record " "$RC $(program) $(head_is v1) $(cat "$D/app/record") $(left)"

no_clone fetching; installer v2 KILL_AT_FETCH=1
fails "R9 killed while fetching"; intact "R9 killed while fetching"
is "R9 killed while fetching: control: git's lock is left" yes "$([ -e "$D/.git/shallow.lock" ] && echo yes)"
installer v2; finished "R9 killed while fetching, run again"

new_install edited; printf 'their edit\n' >"$D/bin/program"; installer v2 KILL_AT_FETCH=1; update
is "R9 killed while fetching, an install stays what it was, and hmd update still sees their edit" "their edit v1 no" "$(program) $(head_is v1) $(downloaded)"
says "R9 and says so" "uncommitted local changes"

new_install newer; stopped kill v2; installer v3
is "R9 a newer release came out in between" "0 v3 v3 " "$RC $(program) $(head_is v3) $(left)"; intact "R9 a newer release"

new_install between; printf 'their note\n' >>"$D/bin/heimdall-autoupdate"; stopped kill v2
is "R9 control: an edit the release does not touch does not stop it" "v v1" "$(program) $(head_is v1)"
printf 'theirs\n' >"$D/bin/added-in-v2"
installer v2; fails "R9 a file of theirs written in between"
says "R9 a file of theirs written in between is named" "bin/added-in-v2"
is "R9 and is left as it was" theirs "$(cat "$D/bin/added-in-v2")"
rm -f "$D/bin/added-in-v2"; installer v2
is "R9 with it out of the way, the run finishes, their other edit kept" "0 v2 v2 their note " "$RC $(program) $(head_is v2) $(tail -n 1 "$D/bin/heimdall-autoupdate") $(left)"

# another installer at work: this suite's own shell stands for it, a process that is there for as long as it is needed
at_work() { printf '%s\n%s\n%s\n-\n' "$$" "$1" "$("$REALGIT" -C "$D" rev-parse HEAD)" >"$D/.git/hmd-install"; : >"$D/.git/index.lock"; }
new_install busy; at_work "$(LC_ALL=C TZ=UTC0 ps -o lstart= -p "$$" | tr -s ' ')"
installer v2; fails "R9 while another installer runs"
is "R9 while another installer runs: its lock and the program are untouched" "yes v1" "$([ -e "$D/.git/index.lock" ] && echo yes) $(program)"
at_work "Thu Jan 1 00:00:00 1970 "
installer v2; finished "R9 that installer is gone, and another process has its number"

new_install doors; stopped kill v2; update
is "R9 hmd update takes a half-installed tree for what it is, not for edits" yes "$(downloaded)"
run env HEIMDALL_HOME="$D" HEIMDALL_LATEST_OVERRIDE=1.0.0 bash "$D/bin/heimdall-autoupdate" update
is "R9 nor does the updater call it up to date" yes "$(downloaded)"
reinstall; finished "R9 hmd --reinstall over it"
is "R9 hmd --reinstall leaves no mark of the stopped run" "" "$(marks)"

# R10: a commit of theirs is checked out, and git cannot tell it from a release's, cannot show it whole in a patch, or has lost part of it
had() {  # had LABEL [kept]: the release is in place, and nothing of that commit is lost (`kept`: git could not tell which files were a release's, so none is removed)
  finished "$1" "${2:-}"
  box="$(ls -d "$H"/.heimdall.edits-* 2>/dev/null | head -n 1)"
  is "$1: what they changed is copied beside the home, what they added is where it was" "committed added" "$(cat "$box/files/bin/program" 2>/dev/null) $(cat "$D/bin/theirs" 2>/dev/null)"
  says "$1: the run says where the copy is" "${box:-a copy beside the home}"
}
named() {  # named LABEL: and the commit itself has a name
  is "$1: the commit keeps a name in the clone" "$MINE" "$("$REALGIT" -C "$D" for-each-ref --format='%(objectname)' refs/hmd/before-reinstall)"
  says "$1: which the run says" refs/hmd/before-reinstall/
}
older() { case "$OUT" in *"hmd --reinstall"*) bad "$1" "$OUT" ;; *) says "$1" "$2" ;; esac; }   # older LABEL ADVICE: the --reinstall such a home has removes it, records and all
new_home unlisted; their_work
is "R10 control: their commit tracks a file they added, and records" "bin/theirs signing/key" "$("$REALGIT" -C "$D" ls-files bin/theirs signing/key | tr '\n' ' ' | sed 's/ $//')"
FAIL_GIT=ls-remote reinstall; had "R10 the repository's list cannot be had" kept; named "R10 the repository's list cannot be had"
for how in tagged pushed forked proposed branched shortened; do
  new_home "own-$how"; their_work; "$how"; reinstall; had "R10 they have $how it" "$([ "$how" != shortened ] || echo kept)"; named "R10 they have $how it"
done
new_home merged; "$REALGIT" -C "$D" checkout -q -b side; "$REALGIT" -C "$D" commit -q --allow-empty -m side; "$REALGIT" -C "$D" checkout -q v1
"$REALGIT" -C "$D" merge -q --no-ff --no-commit side; their_work
is "R10 control: the commit is a merge" 2 "$("$REALGIT" -C "$D" rev-list --parents -n 1 HEAD | awk '{print NF - 1}')"
reinstall; had "R10 their change is part of a merge" kept; named "R10 their change is part of a merge"
new_home first; rm -rf "$D/.git"; "$REALGIT" -C "$D" init -q; their_work
reinstall; had "R10 the whole history is theirs" kept; named "R10 the whole history is theirs"
new_home noref; their_work; "$REALGIT" -C "$D" update-ref refs/hmd v1
reinstall; had "R10 no ref can be written"
is "R10 no ref can be written: the patch holds the commit" 1 "$(grep -c '^+committed' "$box/commits.patch" 2>/dev/null)"
new_install older; printf 'their edit\n' >"$D/bin/program"; rm "$D/bin/lib/hmd_reinstall.py"; installer v2; fails "R10 an edit in the way, in a home from before hmd_reinstall.py"
older "R10 it says what to do there" "move the files named above out of $D"
new_home neither; their_work; "$REALGIT" -C "$D" update-ref refs/hmd v1
FAIL_GIT=format-patch reinstall; fails "R10 neither a ref nor a patch"; intact "R10 neither a ref nor a patch"
is "R10 neither a ref nor a patch: it stops with nothing changed" "committed theirs" "$(where)"
says "R10 neither a ref nor a patch: it says why" "'refs/hmd' exists"
new_install lost; their_work; blob="$("$REALGIT" -C "$D" rev-parse HEAD:bin/program)"; rm -f "$D/.git/objects/${blob:0:2}/${blob:2}"
installer v2; fails "R10 the file on disk is the last copy: install.sh stops"
is "R10 with nothing changed" "committed theirs" "$(where)"
says "R10 it names what is lost" "$blob"
says "R10 and says what to do" "hmd --reinstall"
mv "$D/bin/lib/hmd_reinstall.py" "$T/helper.py"; installer v2; mv "$T/helper.py" "$D/bin/lib/hmd_reinstall.py"
older "R10 in a home from before hmd_reinstall.py it says something else" "copy the files you changed out of $D"
reinstall; had "R10 which does it"; named "R10 which does it"

# R11: something of theirs where the release dropped a file
new_home dropped; rm "$D/bin/dropped-in-v2"; mkdir "$D/bin/dropped-in-v2"; printf 'notes\n' >"$D/bin/dropped-in-v2/notes"
reinstall; finished "R11 a directory of that name" kept
is "R11 a directory of that name: it stays, with what is in it" notes "$(cat "$D/bin/dropped-in-v2/notes" 2>/dev/null)"
new_home above; rm -rf "$D/linked" "$D/filed"; mkdir "$T/elsewhere"; printf 'behind\n' >"$T/elsewhere/page"; ln -s "$T/elsewhere" "$D/linked"; printf 'a file\n' >"$D/filed"
reinstall; finished "R11 a link or a file where its directory was"
is "R11 a link or a file where its directory was: both stay, and what is behind the link" "behind a file" "$(cat "$D/linked/page" 2>/dev/null) $(cat "$D/filed" 2>/dev/null)"
new_home needed; rm "$D/bin/program"; mkdir "$D/bin/program"; printf 'notes\n' >"$D/bin/program/notes"
reinstall; fails "R11 control: a directory where the release has a file"; intact "R11 control: a directory where the release has a file"
is "R11 control: it stays, and nothing is replaced" "notes v1 none" "$(cat "$D/bin/program/notes") $(head_is v1) $(cat "$D/bin/added-in-v2" 2>/dev/null || echo none)"
says "R11 control: it is named" "$D/bin/program is a directory"

is "no partial clone was ever asked for" "" "$(cat "$T/partial" 2>/dev/null)"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
