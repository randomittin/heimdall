#!/usr/bin/env bash
# heimdall-inbox-wake.test.sh -- bin/heimdall-inbox-wake: wake an IDLE Claude Code session when a
# phone message lands (hmdapp docs/HANDOFF-TO-HEIMDALL-phone-replies-reach-session.md, 4(b)).
# Oracle: `watch` exits 2 with a FIXED notice (the asyncRewake contract: exit 2 wakes the model) only
# for a pending record the paired phone wrote (an inbox only our tooling can have produced, a live
# companion), while the session is idle, nobody holds the Stop long-poll and nobody types; inside tmux it
# types a FIXED prompt into the session's own pane instead. Tests 15-20 are the security cases: forged
# or dropped inbox, no live companion, text in argv, a pane that is not this session's, exit 2 on bad
# arguments, unquoted interpolation in hooks.json. Tests 21-22 are the link cases: a symlink planted at any level of
# .heimdall/ui/wake (or at one of the files in it) never redirects a write, chmod, unlink or lock outside the repo and
# nothing behind it is believed. Test 26 is the phone's receipt: consumer tmux while the tmux wake path is armed, via tmux for a delivery that
# followed the wake's typed prompt (a mark the wake writes, read by the deliver hook), via prompt for every other one.
# Exit 0 = every proof holds. Own-file run only.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
BIN="$REPO/bin/heimdall-inbox-wake"
HOOKS_JSON="$REPO/hooks/hooks.json"
HOOKS_META="$REPO/hooks/hooks.metadata.json"
PASS=0; FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }
[ -x "$BIN" ] || { echo "FATAL: $BIN missing or not executable"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "FATAL: jq required"; exit 1; }

export CLAUDE_CODE_ENTRYPOINT=cli
unset HMD_AGENT_TYPE HMD_JUDGMENT HMD_INBOX_WAKE HMD_INBOX_WAKE_TMUX_QUIET_S TMUX TMUX_PANE
export HMD_INBOX_WAKE_POLL_S=0.2

TMPS=""
cleanup() { for p in $TMPS; do kill "$p" 2>/dev/null; done; rm -rf "${WORK:-/nonexistent-wake-test}"; }
trap cleanup EXIT
WORK="$(mktemp -d)"
export HEIMDALL_HOME="$WORK/hmd-home"   # scratch key for the sealed fixtures

# newproj -> a repo dir with a private .heimdall/ui, a live companion (connect.json), a fake "claude"
# process (alive, child of this shell), its status file and its SessionStart registration
newproj() {
  D="$(mktemp -d "$WORK/p.XXXXXX")"; mkdir -p "$D/.heimdall/ui/wake" "$D/.heimdall/app" "$D/sessions"
  chmod 700 "$D/.heimdall/ui" "$D/.heimdall/ui/wake"
  sleep 300 & CP=$!; TMPS="$TMPS $CP"
  printf '{"pid":%s,"status":"idle"}' "$CP" > "$D/sessions/$CP.json"
  printf '{"pid":%s,"tty":"/nonexistent-tty","tmux_pane":"","tmux_socket":""}' "$CP" > "$D/.heimdall/ui/wake/$CP.json"; chmod 600 "$D/.heimdall/ui/wake/$CP.json"
  printf '{"mode":"relay","pid_ui":%s,"pid_client":%s,"port":1,"relay":"x","started_at":"t"}\n' "$CP" "$CP" > "$D/.heimdall/app/connect.json"
}
rec() { printf '{"id":"%s","ts":1,"text":"%s","source":"%s"}\n' "$1" "$2" "$3" | python3 -I "$REPO/test/lib/seal-line.py" "$D" >> "$D/.heimdall/ui/inbox.jsonl"; chmod 600 "$D/.heimdall/ui/inbox.jsonl"; }
# watch MAX_S -- runs the watcher; sets OUT (stderr), RC, EL (seconds)
watch() {
  local t0 t1; t0=$(date +%s)
  OUT="$(HMD_CLAUDE_SESSIONS_DIR="$D/sessions" HMD_INBOX_WAKE_MAX_S="$1" "$BIN" watch --repo "$D" --pid "$CP" 2>&1 >/dev/null)"; RC=$?
  t1=$(date +%s); EL=$((t1 - t0))
}
quiet_wake() { [ "$RC" -eq 0 ] && [ -z "$OUT" ]; }

echo "1. register: records the session's own pane + socket at 0600; a malformed pane is not recorded:"
newproj
printf '{"session_id":"s1"}' | TMUX_PANE='%7' TMUX='/tmp/tmux-501/default,123,0' "$BIN" register --repo "$D" --pid "$CP"
F="$D/.heimdall/ui/wake/$CP.json"
[ "$(jq -r '.tmux_pane' "$F")" = '%7' ] && [ "$(jq -r '.tmux_socket' "$F")" = '/tmp/tmux-501/default' ] && ok "pane %7 and its socket recorded" || bad "registration: $(cat "$F")"
[ "$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$F")" = "0o600" ] && ok "registration file is 0600" || bad "mode not 0600"
printf '{}' | TMUX_PANE='%7; touch /tmp/wake-pwned' TMUX='/x/y,1,0' "$BIN" register --repo "$D" --pid "$CP"
[ "$(jq -r '.tmux_pane' "$F")" = "" ] && ok "a pane that is not %N is dropped (never reaches tmux)" || bad "bad pane kept: $(cat "$F")"
printf '{}' | CLAUDE_CODE_ENTRYPOINT=sdk-cli TMUX_PANE='%9' "$BIN" register --repo "$D" --pid "$CP"
[ "$(jq -r '.tmux_pane' "$F")" = "" ] && ok "a headless session does not register (file untouched)" || bad "headless registered"

echo "2. watch: a pending phone record + idle session -> exit 2 with the FIXED notice; no phone text in it; the id is claimed:"
newproj; rec r1 "SECRET-PHONE-TEXT" companion
watch 10
[ "$RC" -eq 2 ] && ok "exit 2 (asyncRewake: wake the model)" || bad "rc=$RC out=$OUT"
printf '%s' "$OUT" | grep -q "waiting in the companion inbox" && ok "the notice says a phone message is waiting" || bad "notice: $OUT"
printf '%s' "$OUT" | grep -q "SECRET-PHONE-TEXT" && bad "the phone text leaked into the wake" || ok "no message text in the wake (the deliver hooks carry it)"
[ "$(jq -r '.woken | keys[0]' "$D/.heimdall/ui/inbox-wake.json")" = "r1" ] && ok "ledger claims r1" || bad "ledger: $(cat "$D/.heimdall/ui/inbox-wake.json" 2>&1)"
grep -q SECRET-PHONE-TEXT "$D/.heimdall/ui/inbox.jsonl" && ok "the wake popped nothing: the message is still queued for the deliver hooks" || bad "wake consumed the message"

echo "3. watch: only the paired phone's records wake (source companion); anything else is ignored:"
newproj; rec x1 "from a script" "script"; printf 'not json\n' >> "$D/.heimdall/ui/inbox.jsonl"
watch 2
quiet_wake && ok "rc 0, no wake for a record from another source or a garbage line" || bad "rc=$RC out=$OUT"

echo "4. watch: a busy session is left to its tool/Stop hooks; the wake comes once it is idle:"
newproj; rec b1 "hi" companion
printf '{"pid":%s,"status":"busy"}' "$CP" > "$D/sessions/$CP.json"
( sleep 3; printf '{"pid":%s,"status":"idle"}' "$CP" > "$D/sessions/$CP.json" ) & TMPS="$TMPS $!"
watch 12
[ "$RC" -eq 2 ] && [ "$EL" -ge 2 ] && ok "no wake while busy; woke ${EL}s in, after idle" || bad "rc=$RC after ${EL}s out=$OUT"

echo "5. watch: a live Stop long-poll (fresh inbox-waiting) is left to deliver; no wake:"
newproj; rec h1 "hi" companion
( for _ in $(seq 1 30); do : > "$D/.heimdall/ui/inbox-waiting"; sleep 0.1; done ) & TMPS="$TMPS $!"
watch 2
quiet_wake && ok "rc 0 while the hold is live" || bad "rc=$RC out=$OUT"

echo "6. ledger: one wake per record id -- the same id does not wake again, a new id does:"
newproj; rec l1 "hi" companion
watch 10; [ "$RC" -eq 2 ] && ok "first watcher woke for l1" || bad "rc=$RC"
watch 2;  quiet_wake && ok "second watcher: l1 already woken for, no wake loop" || bad "rc=$RC out=$OUT"
rec l2 "hi again" companion
watch 10; [ "$RC" -eq 2 ] && ok "a NEW record id wakes again" || bad "rc=$RC out=$OUT"

echo "7. one watcher per session: a second one exits at once while the first is armed:"
newproj
( HMD_CLAUDE_SESSIONS_DIR="$D/sessions" HMD_INBOX_WAKE_MAX_S=5 "$BIN" watch --repo "$D" --pid "$CP" >/dev/null 2>&1 ) & W1=$!; TMPS="$TMPS $W1"
sleep 1
watch 5
[ "$RC" -eq 0 ] && [ "$EL" -le 1 ] && ok "second watcher returned in ${EL}s (instance lock held by the first)" || bad "rc=$RC after ${EL}s"
wait "$W1" 2>/dev/null

echo "8. watch stands down for a dead session, a headless session and HMD_INBOX_WAKE=off:"
newproj; rec d1 "hi" companion
sleep 0.1 & DEAD=$!; wait "$DEAD" 2>/dev/null
OUT="$(HMD_INBOX_WAKE_MAX_S=5 "$BIN" watch --repo "$D" --pid "$DEAD" 2>&1 >/dev/null)"; RC=$?
quiet_wake && ok "dead claude pid: rc 0, no wake" || bad "rc=$RC out=$OUT"
OUT="$(CLAUDE_CODE_ENTRYPOINT=sdk-cli HMD_CLAUDE_SESSIONS_DIR="$D/sessions" "$BIN" watch --repo "$D" --pid "$CP" 2>&1 >/dev/null)"; RC=$?
quiet_wake && ok "headless session: rc 0, no wake" || bad "rc=$RC out=$OUT"
OUT="$(HMD_INBOX_WAKE=off HMD_CLAUDE_SESSIONS_DIR="$D/sessions" "$BIN" watch --repo "$D" --pid "$CP" 2>&1 >/dev/null)"; RC=$?
quiet_wake && ok "HMD_INBOX_WAKE=off: rc 0, no wake" || bad "rc=$RC out=$OUT"

# tmux: a fake binary on PATH records the arguments and answers list-panes with a pane whose pid is this shell
# (an ancestor of the fake claude, which is this shell's child).
FAKE="$WORK/fakebin"; mkdir -p "$FAKE"
cat > "$FAKE/tmux" <<'FAKETMUX'
#!/bin/sh
printf '%s\n' "$*" >> "$TMUX_RECORD"
case "$*" in *list-panes*) printf '%%7 %s\n%%8 1\n' "$PANE_PID" ;; esac
case "$*" in *send-keys*) [ -z "${TMUX_FAIL_KEYS:-}" ] || exit 1 ;; esac
exit 0
FAKETMUX
chmod +x "$FAKE/tmux"
quiet_tty() { QT="$WORK/qtty.$$"; : > "$QT"; python3 -c 'import os,sys,time; t=time.time()-3600; os.utime(sys.argv[1], (t, t))' "$QT"; }
tmux_proj() {
  newproj; quiet_tty; REC="$WORK/rec.$CP"; : > "$REC"
  printf '{"pid":%s,"tty":"%s","tmux_pane":"%%7","tmux_socket":"/tmp/tmux-501/default"}' "$CP" "$QT" > "$D/.heimdall/ui/wake/$CP.json"
  chmod 600 "$D/.heimdall/ui/wake/$CP.json"
}
# twatch PANE_PID MAX_S [TMUX_PANE [TMUX]] -- the watcher's own environment is the session's (claude's) tmux environment
twatch() { PATH="$FAKE:$PATH" TMUX_RECORD="$REC" PANE_PID="$1" TMUX_PANE="${3-%7}" TMUX="${4-/tmp/tmux-501/default,1,0}" watch "$2"; }

echo "9. tmux: the session's own pane gets the FIXED prompt + Enter (a real user turn); nothing else, no exit 2:"
tmux_proj; rec t1 "SECRET-PHONE-TEXT" companion
twatch "$$" 3
grep -q -- "send-keys -t %7 -l phone message waiting" "$REC" && grep -q -- "send-keys -t %7 Enter" "$REC" && ok "typed 'phone message waiting' + Enter into -t %7" || bad "tmux calls: $(cat "$REC")"
grep -q "SECRET-PHONE-TEXT" "$REC" && bad "phone text reached tmux" || ok "no phone text sent to the pane"
grep -q -- "-S /tmp/tmux-501/default" "$REC" && ok "targets the recorded tmux socket" || bad "no -S socket: $(cat "$REC")"
[ "$RC" -eq 0 ] && ok "rc 0: the watcher keeps watching after a keystroke wake (ledger bounds repeats)" || bad "rc=$RC"

echo "10. tmux: a pane that is NOT an ancestor of the session is never typed into; falls back to the rewake exit:"
tmux_proj; rec t2 "hi" companion
twatch "99999" 10
grep -q "send-keys" "$REC" && bad "typed into a pane that is not the session's: $(cat "$REC")" || ok "no send-keys into a foreign pane"
[ "$RC" -eq 2 ] && ok "rewake (exit 2) used instead" || bad "rc=$RC out=$OUT"

echo "11. tmux: the terminal was read just now (somebody is typing) -> neither keystroke nor wake; their prompt carries the message:"
tmux_proj; rec t3 "hi" companion; touch -a "$QT"
twatch "$$" 2
grep -q "send-keys" "$REC" && bad "typed over a human: $(cat "$REC")" || ok "no keystroke while the terminal is being read"
quiet_wake && ok "no wake either" || bad "rc=$RC out=$OUT"

echo "12. tmux: terminal read 10-30s ago (a draft may be pending) -> no keystroke, rewake instead:"
tmux_proj; rec t4 "hi" companion; python3 -c 'import os,sys,time; t=time.time()-15; os.utime(sys.argv[1], (t, t))' "$QT"
twatch "$$" 10
grep -q "send-keys" "$REC" && bad "typed within the quiet window" || ok "no keystroke inside the quiet window"
[ "$RC" -eq 2 ] && ok "rewake exit used" || bad "rc=$RC"

echo "13. hooks.json: SessionStart register + armed watcher, Stop re-arm; asyncRewake, exec (exit 2 survives the shell), kill switches, sidecar ids:"
for ID in inbox-wake-register inbox-wake-arm-start inbox-wake-arm-stop; do
  C="$(jq -r --arg id "$ID" '[.hooks[][]?.hooks[]? | select((.command // "") | contains("hmd_hook_enabled " + $id + " "))] | .[0].command // empty' "$HOOKS_JSON")"
  [ -n "$C" ] && ok "$ID: wired with the kill-switch prefix" || { bad "$ID: not wired"; continue; }
  [ "$(jq -r --arg id "$ID" '[.hooks[] | select(.id == $id)] | length' "$HOOKS_META")" = "1" ] && ok "$ID: one sidecar entry" || bad "$ID: sidecar count"
  [ "$(jq -r --arg id "$ID" '.hooks[] | select(.id == $id) | .locked' "$HOOKS_META")" = "false" ] && ok "$ID: advisory (the operator can switch it off)" || bad "$ID: locked"
done
for ID in inbox-wake-arm-start inbox-wake-arm-stop; do
  H="$(jq -c --arg id "$ID" '[.hooks[][]?.hooks[]? | select((.command // "") | contains("hmd_hook_enabled " + $id + " "))] | .[0]' "$HOOKS_JSON")"
  [ "$(printf '%s' "$H" | jq -r '.asyncRewake')" = "true" ] && ok "$ID: asyncRewake true" || bad "$ID: not asyncRewake"
  [ "$(printf '%s' "$H" | jq -r '.timeout')" = "28800" ] && ok "$ID: timeout 28800 (the watcher's 8h bound)" || bad "$ID: timeout"
  printf '%s' "$H" | jq -r '.command' | grep -q 'exec "$HOOK" watch --repo' && ok "$ID: exec's the watcher so its exit 2 is the hook's" || bad "$ID: no exec"
done
[ "$(jq -r '[.hooks.Stop[].hooks[] | select(.asyncRewake == true)] | length' "$HOOKS_JSON")" = "1" ] && ok "Stop carries exactly one asyncRewake hook" || bad "Stop asyncRewake count"
"$REPO/bin/heimdall-hooks" check >/dev/null 2>&1 && ok "heimdall-hooks check passes against the sidecar" || bad "heimdall-hooks check fails"

echo "14. the wired Stop command end to end: a phone record lands while the session is idle -> the hook command itself exits 2:"
newproj; rec e1 "SECRET-PHONE-TEXT" companion
printf '{"pid":%s,"status":"idle"}' "$$" > "$D/sessions/$$.json"
printf '{"pid":%s,"tty":"/nonexistent-tty","tmux_pane":"","tmux_socket":""}' "$$" > "$D/.heimdall/ui/wake/$$.json"; chmod 600 "$D/.heimdall/ui/wake/$$.json"
SC="$(jq -r '[.hooks.Stop[].hooks[] | select(.asyncRewake == true)] | .[0].command' "$HOOKS_JSON")"
OUT="$(CLAUDE_PLUGIN_ROOT="$REPO" CLAUDE_PROJECT_DIR="$D" HMD_CLAUDE_SESSIONS_DIR="$D/sessions" HMD_INBOX_WAKE_MAX_S=10 bash -c "$SC" 2>&1 >/dev/null)"; RC=$?
[ "$RC" -eq 2 ] && ok "wired command exits 2" || bad "rc=$RC out=$OUT"
printf '%s' "$OUT" | grep -q "SECRET-PHONE-TEXT" && bad "phone text in the wake" || ok "wired wake carries no phone text"
HMD_DIR="$(mktemp -d "$WORK/h.XXXXXX")"; printf 'inbox-wake-arm-stop\n' > "$HMD_DIR/hooks-disabled"
rm -f "$D/.heimdall/ui/inbox-wake.json"
OUT="$(HEIMDALL_HOME="$HMD_DIR" CLAUDE_PLUGIN_ROOT="$REPO" CLAUDE_PROJECT_DIR="$D" HMD_CLAUDE_SESSIONS_DIR="$D/sessions" HMD_INBOX_WAKE_MAX_S=10 bash -c "$SC" 2>&1 >/dev/null)"; RC=$?
quiet_wake && ok "disabled via heimdall-hooks: no watcher, no wake" || bad "disabled but rc=$RC out=$OUT"

echo "15. SECURITY (who may wake): a record only counts in an inbox this user owns, 0600, not a symlink, in a ui dir nobody else can write -- what a checkout or another account drops never wakes:"
newproj; rec a1 "hi" companion; chmod 644 "$D/.heimdall/ui/inbox.jsonl"
watch 2; quiet_wake && ok "a 0644 inbox.jsonl (all a git checkout can ship) never wakes" || bad "rc=$RC out=$OUT"
chmod 600 "$D/.heimdall/ui/inbox.jsonl"; chmod 777 "$D/.heimdall/ui"
watch 2; quiet_wake && ok "a world-writable .heimdall/ui never wakes" || bad "rc=$RC out=$OUT"
chmod 700 "$D/.heimdall/ui"; mv "$D/.heimdall/ui/inbox.jsonl" "$D/real-inbox"; ln -s "$D/real-inbox" "$D/.heimdall/ui/inbox.jsonl"
watch 2; quiet_wake && ok "a symlinked inbox.jsonl never wakes" || bad "rc=$RC out=$OUT"
rm "$D/.heimdall/ui/inbox.jsonl"; mv "$D/real-inbox" "$D/.heimdall/ui/inbox.jsonl"
watch 10; [ "$RC" -eq 2 ] && ok "the same record in a proper inbox wakes (the gate, not the data, was the difference)" || bad "rc=$RC out=$OUT"

echo "16. SECURITY (authenticated channel): a wake needs a LIVE companion -- no connect.json, dead pids or a shared-writable one means no wake:"
newproj; rec c1 "hi" companion; rm "$D/.heimdall/app/connect.json"
watch 2; quiet_wake && ok "no connect.json: no wake" || bad "rc=$RC out=$OUT"
( : ) & DEADP=$!; wait "$DEADP" 2>/dev/null
printf '{"mode":"relay","pid_ui":%s,"pid_client":%s}\n' "$DEADP" "$DEADP" > "$D/.heimdall/app/connect.json"
watch 2; quiet_wake && ok "connect.json naming dead pids: no wake" || bad "rc=$RC out=$OUT"
printf '{"mode":"direct","pid_ui":%s}\n' "$CP" > "$D/.heimdall/app/connect.json"; chmod 666 "$D/.heimdall/app/connect.json"
watch 2; quiet_wake && ok "a world-writable connect.json: no wake" || bad "rc=$RC out=$OUT"
chmod 600 "$D/.heimdall/app/connect.json"
watch 10; [ "$RC" -eq 2 ] && ok "a live direct-mode companion wakes" || bad "rc=$RC out=$OUT"

echo "17. SECURITY (nothing from the inbox reaches argv): shell metacharacters and tmux key names in a message are never sent; only the three fixed tmux calls run:"
tmux_proj; rec v1 '; touch PWNED # -t %1 Enter $(touch PWNED2) `touch PWNED3`' companion
twatch "$$" 3
BADLINES="$(grep -v -x -F -e '-S /tmp/tmux-501/default list-panes -a -F #{pane_id} #{pane_pid}' -e '-S /tmp/tmux-501/default send-keys -t %7 -l phone message waiting' -e '-S /tmp/tmux-501/default send-keys -t %7 Enter' "$REC")"
[ -z "$BADLINES" ] && [ -s "$REC" ] && ok "every tmux argv is one of the three constant shapes (list-panes, send-keys -l <fixed>, send-keys Enter)" || bad "unexpected tmux argv: $BADLINES"
[ ! -e PWNED ] && [ ! -e PWNED2 ] && [ ! -e PWNED3 ] && ok "nothing was shell-interpreted" || bad "a message reached a shell"

echo "18. SECURITY (own pane only): the SessionStart record must agree with THIS session's own TMUX_PANE/TMUX; another pane, a blank environment or a droppable 0644 record is never typed into:"
tmux_proj; rec m1 "hi" companion
twatch "$$" 10 '%8'
grep -q "send-keys" "$REC" && bad "typed into %8 although the session runs in %7: $(cat "$REC")" || ok "record says %7, session environment says %8: no keystroke"
[ "$RC" -eq 2 ] && ok "falls back to the rewake exit" || bad "rc=$RC"
tmux_proj; rec m2 "hi" companion
twatch "$$" 10 "" ""
grep -q "send-keys" "$REC" && bad "typed with no tmux environment" || ok "no TMUX_PANE in the session environment: no keystroke"
[ "$RC" -eq 2 ] && ok "falls back to the rewake exit" || bad "rc=$RC"
tmux_proj; rec m3 "hi" companion; chmod 644 "$D/.heimdall/ui/wake/$CP.json"
twatch "$$" 10
grep -q "send-keys" "$REC" && bad "trusted a 0644 registration" || ok "a registration file that is not 0600 and ours is ignored"
[ "$RC" -eq 2 ] && ok "falls back to the rewake exit" || bad "rc=$RC"

echo "19. SECURITY (exit 2 means wake): bad arguments exit 0, never 2 -- argparse's own usage-error code would wake the model:"
newproj
"$BIN" watch --repo "$D" --pid notanumber >/dev/null 2>&1; RC=$?
[ "$RC" -eq 0 ] && ok "a non-numeric --pid exits 0" || bad "--pid garbage exited $RC"
"$BIN" frobnicate >/dev/null 2>&1; RC=$?
[ "$RC" -eq 0 ] && ok "an unknown mode exits 0" || bad "unknown mode exited $RC"
"$BIN" watch --repo -x --pid "$CP" >/dev/null 2>&1; RC=$?
[ "$RC" -eq 0 ] && ok "an option-shaped --repo exits 0" || bad "--repo -x exited $RC"

echo "20. SECURITY (hooks.json): the wake commands quote every interpolated value and never eval, backtick or feed the payload into a shell:"
for ID in inbox-wake-register inbox-wake-arm-start inbox-wake-arm-stop; do
  C="$(jq -r --arg id "$ID" '[.hooks[][]?.hooks[]? | select((.command // "") | contains("hmd_hook_enabled " + $id + " "))] | .[0].command // empty' "$HOOKS_JSON")"
  case "$C" in *'--repo "${CLAUDE_PROJECT_DIR:-.}" --pid "$PPID"'*) ok "$ID: --repo and --pid are double-quoted" ;; *) bad "$ID: unquoted --repo/--pid: $C" ;; esac
  printf '%s' "$C" | grep -q -E 'eval |`|INPUT=|jq |\| *(ba)?sh' && bad "$ID: evals or interpolates the payload" || ok "$ID: no eval, backtick, jq or payload variable"
  printf '%s' "$C" | grep -q '"$HOOK"' && ok "$ID: the binary path is quoted" || bad "$ID: unquoted binary path"
done

echo "21. SECURITY (links in the tree): a symlink at .heimdall, .heimdall/ui, .heimdall/ui/wake or .heimdall/app never redirects a write, chmod, unlink or lock outside the repo, and nothing behind it is believed:"
# The attacker is a repository (or another process) that ships a symlink at one level of the wake state, pointing OUTSIDE the
# repo. Each case builds a perfectly valid project (private ui, live companion, a pending phone record, a dead pid's
# leftovers), moves ONE level of it out into the victim directory $V and leaves a symlink in its place, so the link is the
# only thing wrong. $V is snapshotted first: after the run every entry (mode, size, mtime, content) must be what it was.
snap() {
  python3 - "$1" <<'PYSNAP'
import hashlib, os, sys
root = sys.argv[1]
rows = ["ROOT %o %d" % (os.lstat(root).st_mode, os.lstat(root).st_mtime_ns)]
for dp, dns, fns in os.walk(root):
    for n in dns + fns:
        p = os.path.join(dp, n)
        st = os.lstat(p)
        h = hashlib.sha1(open(p, "rb").read()).hexdigest() if os.path.isfile(p) and not os.path.islink(p) else "-"
        rows.append("%s %o %d %d %s" % (os.path.relpath(p, root), st.st_mode, st.st_size, st.st_mtime_ns, h))
print("\n".join(sorted(rows)))
PYSNAP
}
newvictim() { V="$(mktemp -d "$WORK/victim.XXXXXX")"; chmod 755 "$V"; printf 'SENTINEL' > "$V/foreign"; chmod 644 "$V/foreign"; }
untouched() { [ "$(snap "$V")" = "$BEFORE" ]; }
shown() { diff <(printf '%s\n' "$BEFORE") <(snap "$V") | head -4 | tr '\n' ' '; }
reg() { printf '{"session_id":"s9"}' | "$BIN" register --repo "$D" --pid "$CP"; RC=$?; }
linked() {
  newproj; rec k1 "hi" companion; newvictim
  sleep 0.1 & KD=$!; wait "$KD" 2>/dev/null
  for f in "$KD.json" "$KD.lock"; do printf '{}' > "$D/.heimdall/ui/wake/$f"; chmod 600 "$D/.heimdall/ui/wake/$f"; done
  case "$1" in
    heimdall) mv "$D/.heimdall" "$V/t"; ln -s "$V/t" "$D/.heimdall" ;;
    ui)       mv "$D/.heimdall/ui" "$V/t"; ln -s "$V/t" "$D/.heimdall/ui" ;;
    wake)     mv "$D/.heimdall/ui/wake" "$V/t"; ln -s "$V/t" "$D/.heimdall/ui/wake" ;;
    app)      mv "$D/.heimdall/app" "$V/t"; ln -s "$V/t" "$D/.heimdall/app" ;;
  esac
  chmod 755 "$V/t"; BEFORE="$(snap "$V")"
}
for L in heimdall ui wake; do
  linked "$L"; reg
  [ "$RC" -eq 0 ] && untouched && ok "register through a symlinked $L: exit 0; nothing behind the link written, chmod'ed, created or pruned" || bad "register via $L link: rc=$RC changed: $(shown)"
done
for L in heimdall ui wake app; do
  linked "$L"; watch 2
  quiet_wake && untouched && ok "watch through a symlinked $L: no wake; no lock, ledger or registration touched behind the link" || bad "watch via $L link: rc=$RC out=$OUT changed: $(shown)"
done
linked heimdall; OUT="$("$BIN" status --repo "$D")"
[ "$OUT" = '{"registered": 0, "pending": 0}' ] && untouched && ok "status through a symlinked .heimdall sees no sessions and no pending record" || bad "status via link: $OUT changed: $(shown)"
newproj; newvictim; rm -rf "$D/.heimdall"; ln -s "$V" "$D/.heimdall"; BEFORE="$(snap "$V")"; reg
[ "$RC" -eq 0 ] && untouched && ok "register: .heimdall linked to an empty outside directory -- nothing is created inside it" || bad "created behind the link: rc=$RC $(shown)"
newproj; newvictim; rm -rf "$D/.heimdall/ui/wake"; ln -s "$V/not-there" "$D/.heimdall/ui/wake"; BEFORE="$(snap "$V")"; reg
[ "$RC" -eq 0 ] && untouched && [ ! -e "$V/not-there" ] && ok "register: wake is a dangling link -- the target is not created" || bad "dangling wake link: rc=$RC $(shown)"

echo "22. SECURITY (links at the file): a link at the registration, a lock, the ledger, a dead pid's leftover or a heartbeat is replaced or ignored -- never written, chmod'ed, locked or believed:"
mode_of() { python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$1"; }
newproj; newvictim; BEFORE="$(snap "$V")"; ln -sf "$V/foreign" "$D/.heimdall/ui/wake/$CP.json"; reg
[ "$RC" -eq 0 ] && untouched && [ ! -L "$D/.heimdall/ui/wake/$CP.json" ] && [ "$(jq -r .pid "$D/.heimdall/ui/wake/$CP.json")" = "$CP" ] && ok "registration: a link at wake/<pid>.json is replaced by the real record; the file it pointed at is untouched" || bad "registration link: rc=$RC $(shown)"
newproj; newvictim; sleep 0.1 & KD=$!; wait "$KD" 2>/dev/null
ln -s "$V/foreign" "$D/.heimdall/ui/wake/$KD.json"; ln -s "$V/missing" "$D/.heimdall/ui/wake/$KD.lock"; BEFORE="$(snap "$V")"; reg
[ "$RC" -eq 0 ] && untouched && [ ! -e "$V/missing" ] && [ ! -L "$D/.heimdall/ui/wake/$KD.json" ] && [ ! -L "$D/.heimdall/ui/wake/$KD.lock" ] && ok "prune: a dead pid's leftover that is a link goes as a link; what it pointed at stays" || bad "prune of links: rc=$RC $(shown)"
newproj; newvictim; rec k2 hi companion; ln -s "$V/foreign" "$D/.heimdall/ui/wake/$CP.lock"; BEFORE="$(snap "$V")"; watch 2
quiet_wake && untouched && ok "instance lock: wake/<pid>.lock linked to a foreign file -- never opened or locked, no wake" || bad "instance lock link: rc=$RC out=$OUT $(shown)"
newproj; newvictim; rec k3 hi companion; ln -s "$V/created-through-link" "$D/.heimdall/ui/wake/$CP.lock"; BEFORE="$(snap "$V")"; watch 2
quiet_wake && untouched && [ ! -e "$V/created-through-link" ] && ok "instance lock: a dangling link at wake/<pid>.lock is not created through" || bad "dangling instance lock: rc=$RC out=$OUT $(shown)"
newproj; newvictim; rec k4 hi companion; ln -s "$V/foreign" "$D/.heimdall/ui/inbox-wake.lock"; BEFORE="$(snap "$V")"; watch 2
quiet_wake && untouched && ok "ledger lock: inbox-wake.lock linked to a foreign file -- not opened, not chmod'ed, no wake" || bad "ledger lock link: rc=$RC out=$OUT $(shown)"
newproj; newvictim; rec k5 hi companion; ln -s "$V/created-through-link" "$D/.heimdall/ui/inbox-wake.lock"; BEFORE="$(snap "$V")"; watch 2
quiet_wake && untouched && [ ! -e "$V/created-through-link" ] && ok "ledger lock: a dangling link at inbox-wake.lock is not created through" || bad "dangling ledger lock: rc=$RC out=$OUT $(shown)"
newproj; newvictim; rec k6 hi companion; printf '{"woken": {"k6": 1}}' > "$V/foreign"; BEFORE="$(snap "$V")"; ln -s "$V/foreign" "$D/.heimdall/ui/inbox-wake.json"; watch 10
[ "$RC" -eq 2 ] && untouched && [ ! -L "$D/.heimdall/ui/inbox-wake.json" ] && [ "$(jq -r '.woken | keys[0]' "$D/.heimdall/ui/inbox-wake.json")" = "k6" ] && ok "ledger: a link at inbox-wake.json is not believed (it cannot silence a wake), is replaced by the real ledger, and its target is untouched" || bad "ledger link: rc=$RC out=$OUT $(shown)"
newproj; newvictim; rec k7 hi companion; : > "$V/hb"
( for _ in $(seq 1 100); do : > "$V/hb"; sleep 0.1; done ) & TMPS="$TMPS $!"
ln -s "$V/hb" "$D/.heimdall/ui/inbox-waiting"; watch 10
[ "$RC" -eq 2 ] && ok "heartbeat: inbox-waiting linked to a fresh file is not a live Stop hold (a link cannot silence a wake)" || bad "heartbeat link: rc=$RC out=$OUT"
newproj; newvictim; rec k8 hi companion; printf '{"pid":%s,"status":"busy"}' "$CP" > "$V/busy.json"
rm "$D/sessions/$CP.json"; ln -s "$V/busy.json" "$D/sessions/$CP.json"; watch 10
[ "$RC" -eq 2 ] && ok "session status: sessions/<pid>.json linked to a 'busy' record is not believed" || bad "status link: rc=$RC out=$OUT"
newproj; newvictim; rec k9 hi companion; mv "$D/.heimdall/app/connect.json" "$V/connect.json"; ln -s "$V/connect.json" "$D/.heimdall/app/connect.json"; watch 2
quiet_wake && ok "connect.json: a link to a valid record never counts as a live companion" || bad "connect.json link: rc=$RC out=$OUT"
tmux_proj; newvictim; rec k10 hi companion; mv "$D/.heimdall/ui/wake/$CP.json" "$V/reg.json"; ln -s "$V/reg.json" "$D/.heimdall/ui/wake/$CP.json"
twatch "$$" 10
grep -q "send-keys" "$REC" && bad "typed into the pane a linked registration named" || ok "registration: a link at wake/<pid>.json is not believed -- no keystroke"
[ "$RC" -eq 2 ] && ok "falls back to the rewake exit" || bad "rc=$RC"
newproj; rec g1 hi companion; : > "$D/.heimdall/ui/inbox-wake.lock"; chmod 644 "$D/.heimdall/ui/inbox-wake.lock"; watch 10
[ "$RC" -eq 2 ] && [ "$(mode_of "$D/.heimdall/ui/inbox-wake.lock")" = "0o600" ] && [ "$(mode_of "$D/.heimdall/ui/inbox-wake.json")" = "0o600" ] && [ "$(mode_of "$D/.heimdall/ui/wake/$CP.lock")" = "0o600" ] && ok "control: an ordinary tree wakes, and the lock files and ledger are 0600 (a looser lock is tightened)" || bad "modes: rc=$RC lock=$(mode_of "$D/.heimdall/ui/inbox-wake.lock") ledger=$(mode_of "$D/.heimdall/ui/inbox-wake.json")"
newproj; sleep 0.1 & KD=$!; wait "$KD" 2>/dev/null; W="$D/.heimdall/ui/wake"
for f in "$KD.json" "$KD.lock"; do printf '{}' > "$W/$f"; done; printf 'keep' > "$W/notes.txt"; reg
[ ! -e "$W/$KD.json" ] && [ ! -e "$W/$KD.lock" ] && [ -f "$W/$CP.json" ] && [ -f "$W/notes.txt" ] && ok "control: an ordinary tree still prunes a dead pid's files and keeps the live session's and everything else" || bad "prune control: $(ls "$W" | tr '\n' ' ')"

echo "23. --tmux (optin): the pane recorded is one tmux itself lists as THIS session's own, on a socket this user owns -- a read-only question, nothing typed, nothing written:"
SOCK="$WORK/tmux.sock"; python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$SOCK"
optin_proj() {            # tmux_proj, but the registration names a real unix socket of ours (what `hmd app connect --tmux` demands)
  newproj; quiet_tty; REC="$WORK/rec.$CP"; : > "$REC"
  printf '{"pid":%s,"tty":"%s","tmux_pane":"%%7","tmux_socket":"%s"}' "$CP" "$QT" "$SOCK" > "$D/.heimdall/ui/wake/$CP.json"
  chmod 600 "$D/.heimdall/ui/wake/$CP.json"
}
# optin PANE_PID -- `optin` with the fake tmux (list-panes answers %7 -> PANE_PID); sets OUT (stdout), ERR (stderr), RC
optin() { ERR="$WORK/optin.err"; OUT="$(PATH="$FAKE:$PATH" TMUX_RECORD="$REC" PANE_PID="$1" "$BIN" optin --repo "$D" 2>"$ERR")"; RC=$?; }
optin_proj; BEFORE="$(snap "$D")"; optin "$$"
[ "$RC" -eq 0 ] && [ "$(printf '%s' "$OUT" | jq -c .)" = "[{\"pid\":$CP,\"pane\":\"%7\",\"socket\":\"$SOCK\"}]" ] && ok "prints the verified session: its claude pid, pane %7 and socket" || bad "rc=$RC out=$OUT err=$(cat "$ERR")"
[ "$(snap "$D")" = "$BEFORE" ] && ok "optin changes nothing on disk (no state is written by the check itself)" || bad "optin wrote: $(diff <(printf '%s\n' "$BEFORE") <(snap "$D") | head -4 | tr '\n' ' ')"
BADLINES="$(grep -v -x -F -e "-S $SOCK list-panes -a -F #{pane_id} #{pane_pid}" "$REC")"
[ -z "$BADLINES" ] && [ -s "$REC" ] && ok "the only tmux call is the read-only list-panes on the recorded socket (nothing typed)" || bad "unexpected tmux argv: $BADLINES"

echo "24. --tmux (optin) refusals: each one says WHY on stderr, exits 1 and prints nothing on stdout:"
NOTMUX="$WORK/nopath"; mkdir -p "$NOTMUX"; ln -sf "$(command -v ps)" "$NOTMUX/ps"
PYBIN="$(python3 -c 'import sys; print(sys.executable)')"       # the interpreter itself: a python3 shim on PATH may need bash, which the tmux-less PATH below lacks
optin_proj; ERR="$WORK/optin.err"; OUT="$(PATH="$NOTMUX" "$PYBIN" "$BIN" optin --repo "$D" 2>"$ERR")"; RC=$?
[ "$RC" -eq 1 ] && [ -z "$OUT" ] && grep -q "tmux was not found on PATH" "$ERR" && ok "tmux missing: refused" || bad "rc=$RC out=$OUT err=$(cat "$ERR")"
newproj; REC="$WORK/rec.none"; : > "$REC"; optin "$$"
[ "$RC" -eq 1 ] && [ -z "$OUT" ] && grep -q "not running inside tmux" "$ERR" && ok "a session registered with no tmux pane: refused as not in tmux" || bad "rc=$RC out=$OUT err=$(cat "$ERR")"
optin_proj; rm "$D/.heimdall/ui/wake/$CP.json"; optin "$$"
[ "$RC" -eq 1 ] && [ -z "$OUT" ] && grep -q "no Claude Code session of this repo has registered" "$ERR" && ok "no registered session: refused" || bad "rc=$RC out=$OUT err=$(cat "$ERR")"
optin_proj; chmod 644 "$D/.heimdall/ui/wake/$CP.json"; optin "$$"
[ "$RC" -eq 1 ] && [ -z "$OUT" ] && grep -q "no Claude Code session of this repo has registered" "$ERR" && ok "a registration that is not 0600 and ours is not a session (a checkout can drop one)" || bad "rc=$RC out=$OUT err=$(cat "$ERR")"
optin_proj; optin 99999
[ "$RC" -eq 1 ] && [ -z "$OUT" ] && grep -q "as this session's own" "$ERR" && ok "tmux's pane %7 has a process that is not an ancestor of the session: refused" || bad "rc=$RC out=$OUT err=$(cat "$ERR")"
optin_proj; printf '{"pid":%s,"tty":"%s","tmux_pane":"%%7","tmux_socket":"%s"}' "$CP" "$QT" "$WORK/not-a-socket" > "$D/.heimdall/ui/wake/$CP.json"; : > "$WORK/not-a-socket"; optin "$$"
[ "$RC" -eq 1 ] && [ -z "$OUT" ] && grep -q "not a socket this user owns" "$ERR" && ok "a registered socket that is not a unix socket of ours: refused, the reason names the socket" || bad "rc=$RC out=$OUT err=$(cat "$ERR")"
[ ! -s "$REC" ] && ok "...before tmux is asked anything about it" || bad "asked tmux about a socket that is not ours: $(cat "$REC")"

echo "25. --tmux (watch): connect.json naming the session's pane makes tmux the delivery path -- a draft's quiet window is waited out, not answered with the exit-2 notice; nothing else loosens:"
optin_conn() {            # connect.json as `hmd app connect --tmux` writes it: the `tmux` list names pane + socket
  printf '{"mode":"relay","pid_ui":%s,"pid_client":%s,"port":1,"relay":"x","started_at":"t","tmux":[{"pid":%s,"pane":"%s","socket":"%s"}]}\n' "$CP" "$CP" "$CP" "${1-%7}" "$SOCK" > "$D/.heimdall/app/connect.json"
}
# swatch PANE_PID MAX_S -- twatch with the opted-in socket in the session's own environment
swatch() { PATH="$FAKE:$PATH" TMUX_RECORD="$REC" PANE_PID="$1" TMUX_PANE="%7" TMUX="$SOCK,1,0" watch "$2"; }
aged() { python3 -c 'import os,sys,time; t=time.time()-float(sys.argv[2]); os.utime(sys.argv[1], (t, t))' "$QT" "$1"; }
optin_proj; rec p0 "hi" companion; aged 15
swatch "$$" 10
[ "$RC" -eq 2 ] && ! grep -q "send-keys" "$REC" && ok "control: WITHOUT the opt-in a terminal read 15s ago gets the exit-2 notice (test 12)" || bad "control: rc=$RC rec=$(cat "$REC")"
optin_proj; optin_conn; rec p1 "SECRET-PHONE-TEXT" companion; aged 15
swatch "$$" 3
quiet_wake && ! grep -q "send-keys" "$REC" && ok "opted in, terminal read 15s ago (a draft may be pending): no notice and no keystroke" || bad "rc=$RC out=$OUT rec=$(cat "$REC")"
[ ! -e "$D/.heimdall/ui/inbox-wake.json" ] && ok "...and the record is left unclaimed, so the wake still comes once the terminal is quiet" || bad "claimed while waiting: $(cat "$D/.heimdall/ui/inbox-wake.json")"
optin_proj; optin_conn; rec p2 "SECRET-PHONE-TEXT" companion
swatch "$$" 3
grep -q -- "-S $SOCK send-keys -t %7 -l phone message waiting" "$REC" && grep -q -- "-S $SOCK send-keys -t %7 Enter" "$REC" && ok "opted in, terminal quiet: the FIXED prompt + Enter go into the session's own pane" || bad "tmux calls: $(cat "$REC")"
grep -q "SECRET-PHONE-TEXT" "$REC" && bad "phone text reached tmux" || ok "no phone text sent to the pane"
[ "$RC" -eq 0 ] && ok "rc 0: no notice after a keystroke wake" || bad "rc=$RC out=$OUT"
optin_proj; optin_conn; rec p3 "hi" companion
swatch "99999" 10
! grep -q "send-keys" "$REC" && [ "$RC" -eq 2 ] && ok "opted in but the pane is not provably the session's: nothing typed, the exit-2 notice is the fallback (never stuck)" || bad "rc=$RC out=$OUT rec=$(cat "$REC")"
optin_proj; optin_conn "%8"; rec p4 "hi" companion; aged 15
swatch "$$" 10
[ "$RC" -eq 2 ] && ! grep -q "send-keys" "$REC" && ok "an opt-in that names another pane is not this session's: the default behaviour stands (exit-2 notice)" || bad "rc=$RC rec=$(cat "$REC")"
optin_proj; optin_conn; rec p5 "hi" companion
HMD_INBOX_WAKE=rewake swatch "$$" 10
[ "$RC" -eq 2 ] && ! grep -q "send-keys" "$REC" && ok "HMD_INBOX_WAKE=rewake still means no keystrokes, opt-in or not (a restriction always wins)" || bad "rc=$RC rec=$(cat "$REC")"
optin_proj; optin_conn; rec p6 "hi" companion
HMD_INBOX_WAKE=off swatch "$$" 2
quiet_wake && ! grep -q "send-keys" "$REC" && ok "HMD_INBOX_WAKE=off still wakes nothing" || bad "rc=$RC out=$OUT rec=$(cat "$REC")"
optin_proj; optin_conn; rec p7 "hi" companion; chmod 666 "$D/.heimdall/app/connect.json"
swatch "$$" 2
quiet_wake && ! grep -q "send-keys" "$REC" && ok "a world-writable connect.json (its opt-in included) is not believed: no wake, no keystroke" || bad "rc=$RC out=$OUT rec=$(cat "$REC")"

echo "26. receipts (what the phone sees): consumer tmux while the tmux wake path is armed; via tmux once the prompt hook pops a message the wake typed for; via prompt for every other delivery:"
unset HMD_TMUX_TARGET
DELIVER="$REPO/bin/heimdall-inbox-deliver"
# slice -- the inbox slice /api/state serves for $D, from the library hmd ui itself imports
slice() {
  python3 - "$REPO/bin/lib" "$D" <<'PYSLICE'
import json, sys
sys.path.insert(0, sys.argv[1])
import companion_ui_inbox as M
print(json.dumps(M.summary(sys.argv[2])))
PYSLICE
}
consumer_is() { [ "$(slice | jq -r .consumer)" = "$1" ]; }
# armed MAX_S -- the session's real watcher in the background (AW), started once its instance lock exists; disarm kills it
armed() {
  PATH="$FAKE:$PATH" TMUX_RECORD="$REC" PANE_PID="$$" TMUX_PANE="%7" TMUX="$SOCK,1,0" HMD_CLAUDE_SESSIONS_DIR="$D/sessions" HMD_INBOX_WAKE_MAX_S="$1" "$BIN" watch --repo "$D" --pid "$CP" >/dev/null 2>&1 &
  AW=$!; TMPS="$TMPS $AW"
  for _ in $(seq 1 50); do [ -e "$D/.heimdall/ui/wake/$CP.lock" ] && break; sleep 0.1; done
}
disarm() { kill "$AW" 2>/dev/null; wait "$AW" 2>/dev/null; }
# deliver_prompt TEXT -- the UserPromptSubmit hook for a submitted prompt TEXT (DOUT: what it handed the session); via_of ID -- the archive's via
deliver_prompt() { DOUT="$(jq -nc --arg p "$1" --arg cwd "$D" '{hook_event_name:"UserPromptSubmit",prompt:$p,cwd:$cwd}' | "$DELIVER" prompt --repo "$D" 2>/dev/null)"; }
via_of() { jq -r --arg id "$1" 'select(.id == $id) | .via // "none"' "$D/.heimdall/ui/inbox-delivered.jsonl"; }
typed_text() { sed -n 's/.*send-keys -t %7 -l //p' "$REC"; }       # what the wake typed into the pane
optin_proj; optin_conn; armed 30
consumer_is tmux && ok "armed watcher + registration naming pane %7 + connect.json's tmux list naming it: consumer tmux" || bad "slice: $(slice)"
[ "$(slice | jq -c 'keys')" = '["consumer","delivered","expired","oldest_age_s","pending"]' ] && ok "...inside the unchanged five-key slice" || bad "slice: $(slice)"
optin_conn "%8"
consumer_is wake && ok "a tmux list naming another pane: consumer wake (the default wake path, which may answer with the notice)" || bad "slice: $(slice)"
printf '{"mode":"relay","pid_ui":%s,"pid_client":%s,"port":1,"relay":"x","started_at":"t"}\n' "$CP" "$CP" > "$D/.heimdall/app/connect.json"
consumer_is wake && ok "no tmux opt-in recorded in connect.json: consumer wake" || bad "slice: $(slice)"
optin_conn; chmod 666 "$D/.heimdall/app/connect.json"
consumer_is none && ok "a world-writable connect.json is no companion and its opt-in is not believed: consumer none" || bad "slice: $(slice)"
chmod 600 "$D/.heimdall/app/connect.json"; disarm
consumer_is none && ok "watcher gone: consumer none (a registration and an opt-in alone arm nothing)" || bad "slice: $(slice)"

optin_proj; optin_conn; rec w1 "SECRET-PHONE-TEXT" companion; L="$D/.heimdall/ui/inbox-wake.json"
swatch "$$" 3
[ "$(jq -r '.typed | keys | join(",")' "$L" 2>&1)" = "w1" ] && [ "$(jq -r '.woken | keys | join(",")' "$L")" = "w1" ] && ok "the keystroke wake records w1 as woken AND typed-for in the ledger" || bad "ledger: $(cat "$L" 2>&1)"
[ "$(typed_text)" = "phone message waiting" ] && ok "(what it typed is the fixed prompt)" || bad "typed: $(typed_text)"
deliver_prompt "$(typed_text)"
[ "$(via_of w1)" = "tmux" ] && ok "the prompt hook answering the typed prompt archives w1 via tmux, not prompt" || bad "via=$(via_of w1)"
printf '%s' "$DOUT" | grep -q "SECRET-PHONE-TEXT" && ok "...and the same call hands the message to the session" || bad "deliver output: $DOUT"
[ "$(slice | jq -r '.delivered[0] | "\(.id) \(.via)"')" = "w1 tmux" ] && ok "inbox.delivered[] (the phone's receipt) reads via tmux" || bad "receipts: $(slice | jq -c .delivered)"

optin_proj; optin_conn; rec w2 "hello" companion
deliver_prompt "just an ordinary prompt"
[ "$(via_of w2)" = "prompt" ] && [ "$(slice | jq -r '.delivered[0].via')" = "prompt" ] && ok "an ordinary prompt delivery (nothing typed) stays via prompt, in the archive and in the receipt" || bad "via=$(via_of w2)"
optin_proj; optin_conn; rec w3 "hi" companion
deliver_prompt "phone message waiting"
[ "$(via_of w3)" = "prompt" ] && ok "the same words typed by the operator with no wake behind them: via prompt (words alone are no evidence)" || bad "via=$(via_of w3)"
newproj; rec w4 "hi" companion; watch 10
deliver_prompt "$OUT"
[ "$RC" -eq 2 ] && [ "$(via_of w4)" = "prompt" ] && [ "$(jq -r '.typed | length' "$D/.heimdall/ui/inbox-wake.json")" = "0" ] && ok "the exit-2 notice wakes a turn nobody typed: via prompt and nothing recorded as typed" || bad "rc=$RC via=$(via_of w4) ledger=$(cat "$D/.heimdall/ui/inbox-wake.json")"

optin_proj; optin_conn; rec w5 "hi" companion
swatch "$$" 3; deliver_prompt "my own prompt, submitted before the wake's"
[ "$(via_of w5)" = "prompt" ] && ok "a typed-for record popped by a prompt that is not the wake's own typed text: via prompt" || bad "via=$(via_of w5)"
optin_proj; optin_conn; rec w6 "hi" companion; L="$D/.heimdall/ui/inbox-wake.json"
swatch "$$" 3; jq -c '.typed |= with_entries(.value -= 3600)' "$L" > "$WORK/aged.json" && cat "$WORK/aged.json" > "$L"
deliver_prompt "$(typed_text)"
[ "$(via_of w6)" = "prompt" ] && ok "a typed mark an hour old is not what this prompt answers: via prompt" || bad "via=$(via_of w6)"
optin_proj; optin_conn; rec w7 "hi" companion; L="$D/.heimdall/ui/inbox-wake.json"
TMUX_FAIL_KEYS=1 swatch "$$" 10
[ "$RC" -eq 2 ] && [ "$(jq -r '.typed | length' "$L")" = "0" ] && ok "keys that did not go in leave no typed mark, and the notice is the fallback" || bad "rc=$RC ledger=$(cat "$L" 2>&1)"
deliver_prompt "phone message waiting"
[ "$(via_of w7)" = "prompt" ] && ok "...so that delivery is via prompt" || bad "via=$(via_of w7)"

optin_proj; optin_conn; rec w8 "hi" companion; L="$D/.heimdall/ui/inbox-wake.json"
swatch "$$" 3; cp "$L" "$WORK/forged.json"; chmod 600 "$WORK/forged.json"; cp "$WORK/forged.json" "$WORK/forged.orig"; rm "$L"; ln -s "$WORK/forged.json" "$L"
deliver_prompt "$(typed_text)"
[ "$(via_of w8)" = "prompt" ] && cmp -s "$WORK/forged.json" "$WORK/forged.orig" && ok "a LINK at the ledger is not believed (and not written): via prompt" || bad "via=$(via_of w8)"
optin_proj; optin_conn; rec w9 "hi" companion; L="$D/.heimdall/ui/inbox-wake.json"
swatch "$$" 3; chmod 644 "$L"; deliver_prompt "$(typed_text)"
[ "$(via_of w9)" = "prompt" ] && ok "a ledger other users can read (all a checkout can ship) is not believed: via prompt" || bad "via=$(via_of w9)"

echo "27. quota auto-continue (asyncRewake + tmux + security gates):"
qproj() {
  newproj
  rm -f "$D/.heimdall/app/connect.json"
  mkdir -p "$D/.planning"
}
qwrite() {
  local st="$1" det="$2" rst="$3" raw="${4:-Hit your session limit · resets 5pm (UTC)}"
  jq -n --arg st "$st" --argjson det "$det" --argjson rst "$rst" --arg raw "$raw" --arg repo "$D" \
    '{schema:"hmd-quota-stop@1", repo:$repo, branch:"feat/quota-wake", head_sha:"deadbeef",
      detected_epoch:$det, resolved:true, reset_epoch:$rst, reset_local:"5pm", reset_tz:"UTC",
      commits_ahead_of_main:2, uncommitted_count:1, uncommitted_files:["secret.txt"],
      raw_text:$raw, status:$st}' > "$D/.planning/QUOTA-STOP.json"
}
qwatch() {
  local now="$1" max_s="$2"
  shift 2
  local t0 t1; t0=$(date +%s)
  OUT="$(env "$@" HEIMDALL_QUOTA_NOW_EPOCH="$now" HMD_CLAUDE_SESSIONS_DIR="$D/sessions" HMD_INBOX_WAKE_MAX_S="$max_s" "$BIN" watch --repo "$D" --pid "$CP" 2>&1 >/dev/null)"; RC=$?
  t1=$(date +%s); EL=$((t1 - t0))
}

# Before reset_epoch + grace -> silent
qproj; qwrite "waiting" 1000 1100
qwatch 1105 1 HMD_QUOTA_WAKE_GRACE_S=10
quiet_wake && [ "$(jq -r .status "$D/.planning/QUOTA-STOP.json")" = "waiting" ] \
  && ok "quota wake stays silent before reset_epoch + grace" \
  || bad "woke too early: rc=$RC status=$(jq -r .status "$D/.planning/QUOTA-STOP.json") out=$OUT"

# HMD_AUTO_CONTINUE=off -> silent even past reset_epoch + grace
qproj; qwrite "waiting" 1000 1100
qwatch 1120 1 HMD_AUTO_CONTINUE=off HMD_QUOTA_WAKE_GRACE_S=10
quiet_wake && [ "$(jq -r .status "$D/.planning/QUOTA-STOP.json")" = "waiting" ] \
  && ok "HMD_AUTO_CONTINUE=off disables quota wake" \
  || bad "HMD_AUTO_CONTINUE=off failed: rc=$RC out=$OUT"

# Exceeded HMD_AUTO_CONTINUE_MAX_WAIT_S -> silent
qproj; qwrite "waiting" 1000 5000
qwatch 5020 1 HMD_AUTO_CONTINUE_MAX_WAIT_S=1800 HMD_QUOTA_WAKE_GRACE_S=10
quiet_wake && [ "$(jq -r .status "$D/.planning/QUOTA-STOP.json")" = "waiting" ] \
  && ok "quota wake stays silent when (reset_epoch - detected_epoch) exceeds max_wait" \
  || bad "max_wait exceeded still woke: rc=$RC out=$OUT"

# A STALE record never wakes: reset_epoch more than max_wait in the past (a copy committed to a repo, or a stop a session left long
# ago) must not fire an autonomous wake at any later time. The watcher says so on stderr, once, and leaves the file alone.
# max_wait 800 from reset 1100 closes the window at 1900: the window is still open AT 1900, stale from 1901.
qproj; qwrite "waiting" 1000 1100
qwatch 1901 1 HMD_QUOTA_WAKE_GRACE_S=10 HMD_AUTO_CONTINUE_MAX_WAIT_S=800
[ "$RC" -eq 0 ] && [ "$(jq -r .status "$D/.planning/QUOTA-STOP.json")" = "waiting" ] \
  && ! printf '%s' "$OUT" | grep -q "Quota limit window has reset" \
  && [ "$(printf '%s\n' "$OUT" | grep -ci 'stale')" -eq 1 ] \
  && ok "quota wake never fires for a stale record (reset more than max_wait ago): file untouched, ONE stale line logged" \
  || bad "stale record woke or was not logged exactly once: rc=$RC status=$(jq -r .status "$D/.planning/QUOTA-STOP.json") out=$OUT"
qproj; qwrite "waiting" 1000 1100
qwatch 1900 5 HMD_QUOTA_WAKE_GRACE_S=10 HMD_AUTO_CONTINUE_MAX_WAIT_S=800
[ "$RC" -eq 2 ] && [ "$(jq -r .status "$D/.planning/QUOTA-STOP.json")" = "auto_woken" ] \
  && ok "quota wake still fires at exactly max_wait past the reset (the window closes only after it)" \
  || bad "wake at the last second of the window failed: rc=$RC status=$(jq -r .status "$D/.planning/QUOTA-STOP.json") out=$OUT"

# A stop another backend recorded is not this Claude pane's to wake (bin/heimdall-agy-sidecar filters the same way). A record with no
# backend (the case above), "claude" and "claude-code" (what hmd records under its claude-code backend) are this pane's.
qbackend() { jq --arg b "$1" '.backend = $b' "$D/.planning/QUOTA-STOP.json" > "$D/.planning/q.tmp" && mv "$D/.planning/q.tmp" "$D/.planning/QUOTA-STOP.json"; }
qproj; qwrite "waiting" 1000 1100; qbackend agy
qwatch 1120 1 HMD_QUOTA_WAKE_GRACE_S=10
quiet_wake && [ "$(jq -r .status "$D/.planning/QUOTA-STOP.json")" = "waiting" ] \
  && ok "an agy-recorded stop never wakes a Claude pane (file untouched)" \
  || bad "agy-recorded stop woke a Claude pane: rc=$RC status=$(jq -r .status "$D/.planning/QUOTA-STOP.json") out=$OUT"
for BE in claude claude-code; do
  qproj; qwrite "waiting" 1000 1100; qbackend "$BE"
  qwatch 1120 5 HMD_QUOTA_WAKE_GRACE_S=10
  [ "$RC" -eq 2 ] && [ "$(jq -r .status "$D/.planning/QUOTA-STOP.json")" = "auto_woken" ] \
    && ok "a stop recorded by backend '$BE' still wakes its Claude pane" \
    || bad "backend '$BE' stop did not wake: rc=$RC status=$(jq -r .status "$D/.planning/QUOTA-STOP.json") out=$OUT"
done

# Symlink at QUOTA-STOP.json or .planning -> refused, target untouched
qproj; newvictim; qwrite "waiting" 1000 1100
mv "$D/.planning/QUOTA-STOP.json" "$V/q.json"; ln -s "$V/q.json" "$D/.planning/QUOTA-STOP.json"
BEFORE="$(snap "$V")"
qwatch 1120 1 HMD_QUOTA_WAKE_GRACE_S=10
quiet_wake && untouched \
  && ok "symlinked QUOTA-STOP.json never wakes and target is untouched" \
  || bad "symlinked QUOTA-STOP.json: rc=$RC out=$OUT $(shown)"

qproj; newvictim; qwrite "waiting" 1000 1100
mv "$D/.planning" "$V/pdir"; ln -s "$V/pdir" "$D/.planning"
BEFORE="$(snap "$V")"
qwatch 1120 1 HMD_QUOTA_WAKE_GRACE_S=10
quiet_wake && untouched \
  && ok "symlinked .planning dir never wakes and target is untouched" \
  || bad "symlinked .planning dir: rc=$RC out=$OUT $(shown)"

# Past reset_epoch + grace (no tmux) -> exit 2 with sanitized notice, no raw prose, status=auto_woken, wakes only ONCE
qproj; qwrite "waiting" 1000 1100 'INJECTED-RAW-PROSE <script>pwn</script>'
qwatch 1110 5 HMD_QUOTA_WAKE_GRACE_S=10
[ "$RC" -eq 2 ] && [ "$(jq -r .status "$D/.planning/QUOTA-STOP.json")" = "auto_woken" ] \
  && ok "quota wake past reset_epoch + grace exits 2 and marks status=auto_woken" \
  || bad "quota wake failed: rc=$RC status=$(jq -r .status "$D/.planning/QUOTA-STOP.json") out=$OUT"
printf '%s' "$OUT" | grep -q "feat/quota-wake" && ! printf '%s' "$OUT" | grep -q "INJECTED-RAW-PROSE" \
  && ok "QUOTA_WAKE_NOTICE includes safe branch token and excludes raw untrusted prose" \
  || bad "QUOTA_WAKE_NOTICE sanitization wrong: $OUT"
qwatch 1115 1 HMD_QUOTA_WAKE_GRACE_S=10
quiet_wake && ok "second watch after auto_woken stays silent (never double-wakes)" \
  || bad "double wake: rc=$RC out=$OUT"

# Proven tmux pane -> types fixed QUOTA_WAKE_PROMPT + Enter, rc 0, status=auto_woken
tmux_proj; rm -f "$D/.heimdall/app/connect.json"; mkdir -p "$D/.planning"
qwrite "waiting" 1000 1100
OUT="$(PATH="$FAKE:$PATH" TMUX_RECORD="$REC" PANE_PID="$$" TMUX_PANE='%7' TMUX='/tmp/tmux-501/default,1,0' HEIMDALL_QUOTA_NOW_EPOCH=1120 HMD_QUOTA_WAKE_GRACE_S=10 HMD_CLAUDE_SESSIONS_DIR="$D/sessions" HMD_INBOX_WAKE_MAX_S=2 "$BIN" watch --repo "$D" --pid "$CP" 2>&1 >/dev/null)"; RC=$?
[ "$RC" -eq 0 ] && grep -q -- "send-keys -t %7 -l quota limit reset — continue work and re-initiate interrupted agents" "$REC" \
  && grep -q -- "send-keys -t %7 Enter" "$REC" \
  && [ "$(jq -r .status "$D/.planning/QUOTA-STOP.json")" = "auto_woken" ] \
  && ok "tmux proven pane receives fixed QUOTA_WAKE_PROMPT + Enter and marks status=auto_woken" \
  || bad "tmux quota wake failed: rc=$RC rec=$(cat "$REC") status=$(jq -r .status "$D/.planning/QUOTA-STOP.json")"

echo ""
echo "heimdall-inbox-wake.test.sh: $PASS passed, $FAIL failed."
[ "$FAIL" -eq 0 ] || exit 1
exit 0
