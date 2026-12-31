#!/usr/bin/env bash
# Journey 13 -- from the paired phone, switch the model and the AI of the session that is running on the laptop
# (docs/superpowers/specs/2026-12-29-phone-model-ai-switch.md; written from the spec alone, before the feature, by its test author).
#
#   A developer left `hmd` working in a terminal and has their phone. From the phone they move the same conversation to the models on their own
#   machine, or to another Claude model, and back. Six things they can live through, each with a session, a repo and a pairing of its own, each
#   checked as a trace of what the launcher did to its child (ai, --model, --resume, restart count) against test/fixtures/switch-trace/*.expected:
#     1. busy cloud session, phone picks local:auto: nothing restarts until the turn ends, the same conversation goes on locally, the session is
#        told the phone switched it, pairing and relay session are untouched; then claude:opus, which needs a confirm
#     2. the local server exits on start: the cloud session is not touched and the phone reads failed / local-start-failed
#     3. a session started `hmd via local`: cloud is not-allowed, after consent at the laptop confirm-required, with confirm it switches, then back
#     4. the new claude dies on start: the previous one comes back on the same conversation and the phone reads rolled-back
#     5. a plain `claude` session: the phone reads unsupervised and a forced command is refused
#     6. an update restart of a switched-to-local session comes back on local
#
# What is real: the installer, the launcher, its supervisor and restart gate, `hmd app connect`, the hmd ui and relay client, the sealed wire, the
# local backend's gateway. Doubles, at the boundary only: claude (test/fixtures/fake-claude), llama-server (test/lib/fake_llama.py, loopback),
# the relay and the phone (test/lib/fake_relay_code.py, driven here), `gh`, the keychain, and the process table the gate reads (this launcher's
# descendants only). Nothing here reaches past HOME (see journey 08 for the stand-in account home).
#
# Scenario 6: heimdall-restart-request asks for no restart when claude's parent is the gateway and not the launcher (spec section 9, a known gap
# that is not this feature's to fix), so the journey writes the request that hook would have written and sends the same USR1.
# shellcheck disable=SC2016,SC2329
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
. "$HERE/../lib.sh"
uc_begin 13_phone_switches_model_and_ai
uc_need_crypto
uc_tree
uc_fakebin
UC_PATH="${HMD_MKTEMP_SHIM_DIR:+$HMD_MKTEMP_SHIM_DIR:}$UC_PATH"
uc_sandbox dev

TRACES="$UC_TREE/test/fixtures/switch-trace"
FAKE="$UC_TREE/test/fixtures/fake-claude/fake-claude.sh"
LLAMA="$UC_TREE/test/lib/fake_llama.py"
HH="$UC_HOME/.heimdall"                    # the install clone, and hmd's state with it, as for a real user
HMD="$UC_HOME/.local/bin/hmd"
APP_HMD="$HH/bin/hmd"                      # `hmd app` through the ~/.local/bin link fails on this base ("heimdall-app not found": bin/heimdall resolves it from $0), a fault older than this feature
CANON="$UC_ROOT/canonical-home"
CTL="$UC_ROOT/phone"
SEEN="$CTL/seen.json"
TOKEN="journey-13-fake-github-token-0123456789"
DRIVER_PID=""; LLAMA_PID=""; PTY_PID=""; CONNECT_PID=""; CONNECT_REPO=""; SB=""; CMD_N=0; CLAIM_N=0
HMD_ENV=(HMD_TEST_CANONICAL_HOME="$CANON" HMD_SESSION_LOGIN_STORE=file HMD_RELAY_STREAM_TRANSPORT=ndjson HMD_RELAY_BACKOFF_BASE_MS=200 HMD_TAILSCALE_BIN="$UC_ROOT/no-tailscale")
[ -f "$FAKE" ] || uc_fatal "the fake claude is missing: $FAKE"
[ -f "$LLAMA" ] || uc_fatal "the fake llama server is missing: $LLAMA"

# ------------------------------------------------------------------------------------------------------------------------------------------- waiting
# wait_for SECS CMD... -- poll CMD every 0.2 s until status 0 or SECS pass: a hang detector, never a speed assertion
wait_for() { local n=$(( $1 * 5 )); shift; while [ "$n" -gt 0 ]; do "$@" >/dev/null 2>&1 && return 0; sleep 0.2; n=$((n - 1)); done; return 1; }
seen_is() { jq -e "$1" "$SEEN"; }
log_count_ge() { [ "$(jq -s "[.[] | select($1)] | length" "$SB/claude.log")" -ge "$2" ]; }
gone() { ! kill -0 "$1" 2>/dev/null; }
# check_seen LABEL SECS JQ -- the phone comes to read JQ within SECS
check_seen() {
  if wait_for "$2" seen_is "$3"; then uc_ok "$1"; return 0; fi
  uc_bad "$1" "the phone never read: $3 -- ai_switch now: $(jq -c --arg s "${RSID:-}" '.sessions[$s].state.ai_switch // "absent"' "$SEEN" 2>/dev/null | head -c 500) last ack: $(jq -c '[.cmds[]] | last | .ack' "$SEEN" 2>/dev/null)"
  return 1
}
check_log() {
  if wait_for "$2" log_count_ge "$3" "$4"; then uc_ok "$1"; return 0; fi
  uc_bad "$1" "log: $(tail -c 400 "$SB/claude.log" 2>/dev/null | LC_ALL=C tr '\n' ' ') pty: $(tail -c 300 "$SB/hmd.pty" 2>/dev/null | LC_ALL=C tr '\r\n' '  ')"
  return 1
}

stop_mine() {
  case "$(ps -ww -o command= -p "${1:-0}" 2>/dev/null)" in *"$UC_TREE"*|*"$UC_ROOT"*) kill -TERM "$1" 2>/dev/null ;; esac
  return 0
}

# ------------------------------------------------------------------------------------------------------------------------------------------ teardown
end_session() {
  if [ -n "$PTY_PID" ]; then
    : > "$SB/go"
    if kill -0 "$PTY_PID" 2>/dev/null; then
      ( exec 8<>"$SB/fifo" && printf '/exit\n' >&8 ) 2>/dev/null
      wait_for 30 gone "$PTY_PID" || kill -TERM "$PTY_PID" 2>/dev/null
    fi
    wait "$PTY_PID" 2>/dev/null
    PTY_PID=""
  fi
  if [ -n "$CONNECT_REPO" ]; then
    uc_run "$UC_HOME" "$CONNECT_REPO" "${HMD_ENV[@]}" -- "$APP_HMD" app disconnect --repo "$CONNECT_REPO"
    stop_mine "$CONNECT_PID"
    CONNECT_REPO=""; CONNECT_PID=""
  fi
}
cleanup() {
  end_session
  stop_mine "$DRIVER_PID"
  stop_mine "$LLAMA_PID"
  hmd_private_tmp_rm
}
trap cleanup EXIT

# ------------------------------------------------------------------------------------------------------------------------------------------ the world
mkdir -p "$CTL" "$CANON"
chmod 700 "$CANON"
printf 'a test stand-in for the account home\n' > "$CANON/.hmd-test-canonical-home"
chmod 600 "$CANON/.hmd-test-canonical-home"
# the claude on PATH: the recording double for hmd's own session and for a model probe, the harness's quiet stub for every other call
cat > "$UC_BIN/claude" <<'EOF'
#!/usr/bin/env bash
echo "claude $*" >> "${UC_CLAUDE_LOG:-/dev/null}"
case "${1:-}" in
  --version) echo "2.1.323 (Claude Code)"; exit 0 ;;
  plugin|plugins) exit 0 ;;
esac
case " $* " in *" --agent heimdall "*|*" --agent hmd-local "*|*" --no-session-persistence "*) exec bash "${FAKE_CLAUDE_SH:?}" "$@" ;; esac
exit 0
EOF
cat > "$UC_BIN/gh" <<EOF
#!/bin/sh
if [ "\$1" = auth ] && [ "\$2" = token ]; then printf '%s\n' "$TOKEN"; exit 0; fi
echo 'fake gh: unsupported' >&2
exit 2
EOF
chmod +x "$UC_BIN/claude" "$UC_BIN/gh"

uc_install "$UC_HOME" "$UC_WORK" SHELL=/bin/zsh
uc_rc "(setup) the real installer puts hmd on the machine" 0
[ -x "$HMD" ] || uc_fatal "hmd was not installed"
: > "$HH/setup-done"
: > "$HH/presence-off"

uc_run "$UC_HOME" "$UC_WORK" HMD_TEST_CANONICAL_HOME="$CANON" -- "$UC_PY" -I -B -c \
  'import sys; sys.path.insert(0, sys.argv[1]); import hmd_pair_optin; print("\n".join(hmd_pair_optin.canonical_homes()))' "$HH/bin/lib"
grep -Fxq -- "$CANON" "$UC_OUT" || uc_fatal "the stand-in home is not believed: connect would record its choice in the real ~/.heimdall"

"$UC_PY" -I -B "$LLAMA" --port-file "$UC_ROOT/llama.port" --log "$UC_ROOT/llama.log" > "$UC_ROOT/llama.out" 2>&1 &
LLAMA_PID=$!
wait_for 30 test -s "$UC_ROOT/llama.port" || uc_fatal "the fake llama server did not start: $(head -c 300 "$UC_ROOT/llama.out")"
LLAMA_URL="http://127.0.0.1:$(cat "$UC_ROOT/llama.port")"
: > "$UC_ROOT/llama.log"
printf '{"base_url": "%s"}\n' "$LLAMA_URL" > "$HH/local.json"

# the relay and the phone, one process: it claims a code when told, sends sealed commands when told, and keeps the last state and every ack it opened
cat > "$UC_ROOT/phone.py" <<'PY'
import json
import os
import sys
import time

tree, ctl = sys.argv[1], sys.argv[2]
sys.path.insert(0, os.path.join(tree, "test", "lib"))
import pair_code_harness as H
from fake_relay_code import FakeCodeRelay

e2e = H.load_module("hmd_relay_e2e", H.E2E_PATH)
relay = FakeCodeRelay(ttl_s=900, gh_login="octocat", expect_token=os.environ["JOURNEY_GH_TOKEN"]).start()
phones, keys, seqs, sessions, cmds = dict(), dict(), dict(), dict(), dict()
claims, errors = [], []
read = 0


def put(name, obj):
    path = os.path.join(ctl, name)
    with open(path + ".tmp", "w", encoding="utf-8") as handle:
        json.dump(obj, handle)
    os.replace(path + ".tmp", path)


def claim(n, order):
    with relay.lock:
        sids = [r["session_id"] for r in relay.registrations if r["code"] == order["code"]]
    for sid in reversed(sids):
        sess = relay.get(sid)
        if sess is not None and not sess.ended and sid not in phones:
            phones[sid] = H.Phone(e2e)
            relay.inject_device_bound(sid, phones[sid].pub_b64url, via="code", device_label="Pixel 9a", gh_login="octocat")
            claims.append({"n": n, "session": sid})
            return
    claims.append({"n": n, "session": None})


def look():
    global read
    with relay.lock:
        fresh = list(relay.frames[read:])
    for sid, env in fresh:
        if sid not in phones:
            read += 1
            continue
        if env.get("type") == "key_reveal":
            hmd_pub = H.b64_any(env["payload"]["hmd_pubkey"])
            keys[sid] = e2e.derive_session_key(phones[sid].priv, hmd_pub, sid)
        elif sid in keys and env.get("type") in ("state", "ack"):
            body = json.loads(e2e.open_(keys[sid], env["seq"], "hmd", env["nonce"], env["ciphertext"]))
            mine = sessions.setdefault(sid, {"state": {}, "caps": [], "blocked": [], "statuses": []})
            if env["type"] == "state":
                mine["state"] = body.get("state") or {}
                mine["caps"] = body.get("caps") or []
                pending = (mine["state"].get("ai_switch") or {}).get("pending") or {}
                for field, key in (("blocked", "blocked"), ("statuses", "status")):
                    if pending.get(key) and pending[key] not in mine[field]:
                        mine[field].append(pending[key])
            else:
                for cmd in cmds.values():
                    if cmd["session"] == sid and cmd["seq"] == body.get("of_seq"):
                        cmd["ack"] = body
        read += 1


def command(n, order):
    sid = order["session"]
    seqs[sid] = seqs.get(sid, 0) + 1
    plain = json.dumps({"action": order["action"], "params": order["params"]}).encode("utf-8")
    nonce, ciphertext = e2e.seal(keys[sid], seqs[sid], "device", plain)
    cmds[str(n)] = {"session": sid, "seq": seqs[sid], "ack": None}
    relay.get(sid).outbox.put(json.dumps({"v": 1, "session_id": sid, "seq": seqs[sid], "sender": "device", "type": "command",
                                          "nonce": nonce, "ciphertext": ciphertext, "payload": None}, separators=(",", ":")))


def report():
    with relay.lock:
        regs = [r["session_id"] for r in relay.registrations]
        revokes = list(relay.revokes)
    put("seen.json", {"registrations": regs, "revokes": revokes, "claims": claims, "sessions": sessions, "cmds": cmds, "errors": errors})


with open(os.path.join(ctl, "port"), "w", encoding="utf-8") as handle:
    handle.write(str(relay.port))
done = {"claim": 0, "cmd": 0}
while True:
    try:
        for kind, act in (("claim", claim), ("cmd", command)):
            path = os.path.join(ctl, "%s-%d.json" % (kind, done[kind] + 1))
            if os.path.exists(path):
                with open(path, encoding="utf-8") as handle:
                    order = json.load(handle)
                done[kind] += 1
                act(done[kind], order)
        look()
        report()
    except Exception as exc:  # reported to the journey, which fails on any
        if repr(exc) not in errors:
            errors.append(repr(exc))
        report()
    time.sleep(0.2)
PY
JOURNEY_GH_TOKEN="$TOKEN" "$UC_PY" -I -B "$UC_ROOT/phone.py" "$UC_TREE" "$CTL" > "$UC_ROOT/phone.log" 2>&1 &
DRIVER_PID=$!
wait_for 30 test -s "$CTL/port" && wait_for 30 seen_is '.errors == []' || uc_fatal "the relay and the phone did not start: $(head -c 400 "$UC_ROOT/phone.log")"
RELAY="http://127.0.0.1:$(cat "$CTL/port")"

cat > "$UC_ROOT/gate.sh" <<'EOF'
#!/bin/sh
# the REAL gate, its answer recorded and passed on unchanged
out=$("$SC_PLUGIN/bin/heimdall-restart-gate" "$@")
rc=$?
printf '%s %s %s\n' "$(date +%s)" "$out" "$*" >> "$SC_DIR/gate.log"
printf '%s\n' "$out"
exit "$rc"
EOF
cat > "$UC_ROOT/ps.sh" <<'EOF'
#!/bin/sh
# the process table of ONE session: the launcher's descendants only, without the fake claude's `sleep`s and forked subshells
ps -axww -o pid=,ppid=,command= | awk -v root="${HMD_LAUNCHER_PID:-0}" '
  { ppid[$1] = $2; row[$1] = $0; name = $3; sub(/.*\//, "", name); base[$1] = name; c = ""; for (i = 3; i <= NF; i++) c = c (i > 3 ? " " : "") $i; cmd[$1] = c }
  END {
    mark[root] = 1
    do { grew = 0; for (p in ppid) if (!(p in mark) && (ppid[p] in mark)) { mark[p] = 1; grew = 1 } } while (grew)
    for (p in mark) {
      if (p == root || !(p in row)) continue
      if (base[p] == "sleep") continue
      if ((ppid[p] in cmd) && cmd[p] == cmd[ppid[p]]) continue
      print row[p]
    }
  }'
EOF
cat > "$UC_ROOT/pty.py" <<'EOF'
import fcntl
import os
import select
import signal
import struct
import subprocess
import sys
import termios
import time

timeout_s, out_path, rc_path, cmd = float(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4:]
master, slave = os.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))


def own_tty():
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)


proc = subprocess.Popen(cmd, stdin=slave, stdout=slave, stderr=slave, close_fds=True, start_new_session=True, preexec_fn=own_tty)
os.close(slave)


def kill_group():
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except OSError:
        return


def on_term(_signo, _frame):
    kill_group()
    sys.exit(143)


signal.signal(signal.SIGTERM, on_term)
deadline = time.time() + timeout_s
rc = None
with open(out_path, "wb") as out:
    while True:
        if time.time() > deadline:
            kill_group()
            rc = 124
            break
        ready, _, _ = select.select([master], [], [], 0.2)
        if ready:
            try:
                chunk = os.read(master, 65536)
            except OSError:
                chunk = b""
            if chunk:
                out.write(chunk)
                out.flush()
                continue
        if proc.poll() is not None:
            break
    if rc is None:
        rc = proc.wait()
with open(rc_path, "w") as handle:
    handle.write(str(rc if rc >= 0 else 128 - rc) + "\n")
EOF
chmod +x "$UC_ROOT/gate.sh" "$UC_ROOT/ps.sh"

# the environment of a terminal in the sandbox
uc_run "$UC_HOME" "$UC_WORK" -- env
SANDBOX_ENV=()
while IFS= read -r line; do
  case "$line" in [A-Za-z_]*=*) SANDBOX_ENV[${#SANDBOX_ENV[@]}]="$line" ;; esac
done < "$UC_OUT"

# --------------------------------------------------------------------------------------------------------------------------------------- a scenario's parts
# new_scene NAME SID -- its own repo, fake claude log and script, and a transcript of a conversation of 48211 tokens answered by claude-opus-5-6
new_scene() {
  SB="$UC_ROOT/$1"; REPO="$SB/shop"; CSID="$2"; RSID=""
  mkdir -p "$REPO" "$SB/tasks" "$UC_HOME/.claude/projects/-shop"
  uc_run "$UC_HOME" "$UC_WORK" -- git init -q "$REPO"
  uc_run "$UC_HOME" "$REPO" -- git -c user.email=dev@example.com -c user.name=Dev -c commit.gpgsign=false commit -q --allow-empty -m "start of the shop"
  TRANSCRIPT="$UC_HOME/.claude/projects/-shop/$CSID.jsonl"
  printf '%s\n' "{\"type\":\"user\",\"isSidechain\":false,\"sessionId\":\"$CSID\",\"message\":{\"role\":\"user\",\"content\":\"add a basket\"}}" \
    "{\"type\":\"assistant\",\"isSidechain\":false,\"sessionId\":\"$CSID\",\"message\":{\"role\":\"assistant\",\"model\":\"claude-opus-5-6\",\"content\":[{\"type\":\"text\",\"text\":\"done\"}],\"usage\":{\"input_tokens\":1000,\"cache_read_input_tokens\":40000,\"cache_creation_input_tokens\":6211,\"output_tokens\":1000}}}" > "$TRANSCRIPT"
  : > "$SB/claude.log"; : > "$SB/gate.log"; : > "$SB/tty"
  touch -t 202001010000 "$SB/tty"
  mkfifo "$SB/fifo"
  printf '@0 set status=idle sessionId=%s version=2.1.322\n@1 set status=idle\n@2 set status=idle\n@3 set status=idle\n' "$CSID" > "$SB/script"
}

fake_env() {
  SESSION_ENV=(
    ANTHROPIC_API_KEY=sk-ant-use-case-journey-13 HEIMDALL_NO_INTRO=1 "${HMD_ENV[@]}"
    HMD_FAKE_CLAUDE=1 FAKE_CLAUDE_SH="$FAKE" FAKE_CLAUDE_LOG="$SB/claude.log" FAKE_CLAUDE_SCRIPT="$SB/script" FAKE_CLAUDE_FIFO="$SB/fifo" FAKE_CLAUDE_TTY_FILE="$SB/tty"
    FAKE_CLAUDE_TERM=graceful FAKE_CLAUDE_STOP_HOOK='while [ ! -e "$SC_DIR/go" ]; do sleep 0.2; done'
    HMD_RESTART_TTY="$SB/tty" HMD_RESTART_QUIET_S=3 HMD_RESTART_SETTLE_S=1 HMD_RESTART_SESSION_MIN_AGE_S=0 HMD_RESTART_POLL_S=1 HMD_RESTART_RECHECK_S=1
    HMD_RESTART_GATE_CMD="$UC_ROOT/gate.sh" HMD_RESTART_PS_CMD="$UC_ROOT/ps.sh" HMD_AGENT_TASKDIR="$SB/tasks"
    SC_DIR="$SB" SC_PLUGIN="$HH"
  )
}

# in_terminal CMD... -- the command as typed in a terminal in the repo, left running
in_terminal() {
  fake_env
  ( cd "$REPO" && exec env -i "${SANDBOX_ENV[@]}" "${SESSION_ENV[@]}" "$UC_PY" -I "$UC_ROOT/pty.py" 420 "$SB/hmd.pty" "$SB/hmd.rc" "$@" ) </dev/null >"$SB/pty.out" 2>"$SB/pty.err" &
  PTY_PID=$!
  check_log "(setup) claude is running in the developer's terminal" 90 '.event == "status" and .status == "idle"' 1
}

# pair_phone -- `hmd app connect` left running, the phone types the code, and reads the first state. RSID = the relay session, CODE = the code
pair_phone() {
  local out="$SB/connect.out"
  : > "$out"
  CONNECT_REPO="$REPO"
  uc_run "$UC_HOME" "$REPO" "${HMD_ENV[@]}" -- sh -c 'out=$1; pidfile=$2; shift 2; "$@" >"$out" 2>&1 </dev/null & echo $! >"$pidfile"' sh "$out" "$SB/connect.pid" \
    "$APP_HMD" app connect --relay "$RELAY" --repo "$REPO" --port 0
  CONNECT_PID="$(cat "$SB/connect.pid" 2>/dev/null)"
  if ! wait_for 60 grep -Eq '^  SESSION CODE: [A-Z2-9]{5}$' "$out"; then uc_bad "(setup) hmd app connect shows a code" "$(head -c 400 "$out" | LC_ALL=C tr '\n' ' ')"; return 1; fi
  CODE="$(sed -n 's/^  SESSION CODE: \([A-Z2-9]\{5\}\)$/\1/p' "$out" | head -1)"
  CLAIM_N=$((CLAIM_N + 1))
  printf '{"code":"%s"}\n' "$CODE" > "$CTL/claim.tmp" && mv "$CTL/claim.tmp" "$CTL/claim-$CLAIM_N.json"
  wait_for 30 seen_is "any(.claims[]; .n == $CLAIM_N)"
  RSID="$(jq -r ".claims[] | select(.n == $CLAIM_N) | .session // empty" "$SEEN")"
  check_seen "(setup) the paired phone reads the session's state" 60 ".sessions[\"$RSID\"].state.identity.session_code == \"$CODE\""
}

S() { printf '.sessions["%s"]' "$RSID"; }     # the phone's view of this scenario's session, as a jq path
AI() { printf '.sessions["%s"].state.ai_switch' "$RSID"; }

# phone_switch CHOICE [confirm] -- the sealed session-switch command; its ack in ACK (a file). A rate limit is waited out, as the app would.
phone_switch() {
  local params try=0
  ACK="$SB/ack.json"
  while :; do
    CMD_N=$((CMD_N + 1))
    params="$(jq -cn --arg c "$1" --arg r "j13-$CMD_N" --arg k "${2:-}" '{choice: $c, rid: $r} + (if $k == "confirm" then {confirm: true} else {} end)')"
    printf '{"session":"%s","action":"session-switch","params":%s}\n' "$RSID" "$params" > "$CTL/cmd.tmp" && mv "$CTL/cmd.tmp" "$CTL/cmd-$CMD_N.json"
    if ! wait_for 30 seen_is ".cmds[\"$CMD_N\"].ack != null"; then echo '{}' > "$ACK"; uc_bad "the phone got no ack for $1"; return 1; fi
    jq -c ".cmds[\"$CMD_N\"].ack" "$SEEN" > "$ACK"
    if [ "$try" -lt 2 ] && jq -e '.detail == "rate-limited"' "$ACK" >/dev/null 2>&1; then
      try=$((try + 1)); sleep "$(jq -r '.retry_after_s // 20' "$ACK")"; continue
    fi
    return 0
  done
}
accepted() { uc_jq "$1" ".ok == true and (.id | test(\"^w-[0-9a-f]{8}\$\")) and .result.choice == \"$2\" and .result.effective == \"$3\"" "$ACK"; jq -e '.ok == true' "$ACK" >/dev/null 2>&1; }
refused() { uc_jq "$1" ".ok == false and .detail == \"$2\"" "$ACK"; }
outcome() {  # outcome LABEL OUTCOME [REASON] -- state.ai_switch.last reports the acked request
  local id reason=""
  id="$(jq -r '.id // "none"' "$ACK")"
  [ -z "${3:-}" ] || reason=" and .reason == \"$3\""
  check_seen "$1" 150 "$(AI).last | .id == \"$id\" and .outcome == \"$2\"$reason"
}

# trace NAME -- what the launcher did to its child, from the double's log, against the expected file
trace() {
  jq -rs '
    def ai: if .gateway then "local" else "cloud" end;
    reduce .[] as $e ({lines: [], failed: false};
      if $e.event == "start" then
        (if $e.gateway then (if $e.model == "none" then "none" elif $e.resume == "none" then $e.model else "set" end)
         elif .failed and ($e.model == "none" or $e.model == "default") then "previous"
         else $e.model end) as $m
        | .lines += ["START ai=\($e | ai) model=\($m) resume=\($e.resume) restarts=\($e.env.HMD_RESTART_COUNT // "0")"] | .failed = false
      elif $e.event == "probe" then .lines += ["PROBE ai=\($e | ai) model=\($e.model)"]
      elif $e.event == "signal" then .lines += ["SIGNAL \($e.signal)"]
      elif $e.event == "exit" then .lines += ["EXIT rc=\($e.rc)"] | .failed = ($e.rc != 143)
      elif $e.event == "mark" then .lines += ["MARK \($e.name)"]
      else . end) | .lines[]' "$SB/claude.log" > "$SB/trace.actual"
  grep -v '^#' "$TRACES/$1.expected" > "$SB/trace.expected"
  if diff -u "$SB/trace.expected" "$SB/trace.actual" > "$SB/trace.diff" 2>&1; then
    uc_ok "the launcher's trace is $1.expected"
  else
    uc_bad "the launcher's trace differs from $1.expected" "$(tail -n +3 "$SB/trace.diff" | LC_ALL=C tr '\n' '|' | head -c 600)"
  fi
}
mark() { printf '{"ts":%s000,"event":"mark","name":"%s"}\n' "$(date +%s)" "$1" >> "$SB/claude.log"; }
child_pid() { jq -rs '[.[] | select(.event == "start")] | last | .pid' "$SB/claude.log"; }
child_env() { jq -rs "[.[] | select(.event == \"start\")] | last | .env.$1 // empty" "$SB/claude.log"; }

# notice_hooks -- what claude does on the next prompt: run the notice hooks hooks.json of the installed plugin registers, in this child's environment
notice_hooks() {
  local cmd
  : > "$SB/notice.out"
  jq -r '.hooks.UserPromptSubmit[].hooks[].command | select(contains("heimdall-switch-notice"))' "$HH/hooks/hooks.json" > "$SB/notice.cmds"
  printf '{"session_id":"%s","hook_event_name":"UserPromptSubmit","cwd":"%s","prompt":"go on"}\n' "$CSID" "$REPO" > "$SB/notice.payload"
  while IFS= read -r cmd; do
    uc_run "$UC_HOME" "$REPO" "${HMD_ENV[@]}" CLAUDE_PLUGIN_ROOT="$HH" HMD_LAUNCHER_PID="$(child_env HMD_LAUNCHER_PID)" HMD_RESTART_DIR="$(child_env HMD_RESTART_DIR)" -- \
      sh -c 'bash -c "$1" < "$2"' sh "$cmd" "$SB/notice.payload"
    cat "$UC_OUT" >> "$SB/notice.out"
  done < "$SB/notice.cmds"
}

# --------------------------------------------------------------------------------------------------------------- 1. busy cloud session -> local -> opus
scene_busy_cloud_to_local() {
  local pid regs client want before
  echo "-- 1. a busy cloud session, the phone picks local models"
  new_scene s1 sid-13a
  printf '@0 set status=idle sessionId=%s version=2.1.322\n@0 set status=busy\n@0 stop-hook\n@0 set status=idle\n@1 set status=idle\n@2 set status=idle\n' "$CSID" > "$SB/script"
  in_terminal "$HMD" || return
  check_log "(setup) the developer's hmd session is in the middle of a turn" 60 '.event == "stop-hook"' 1 || return
  pair_phone || return
  pid="$(child_pid)"
  regs="$(jq -c '.registrations' "$SEEN")"
  client="$(jq -r '.pid_client // empty' "$REPO/.heimdall/app/connect.json")"
  before="$(cd "$REPO" && cat "$HH/local.json" "$HH/ai-backend" .planning/settings.json 2>/dev/null | shasum -a 256)"

  check_seen "the phone is told this session can be switched: v1, cloud, default model, 48211 tokens" 20 \
    "$(AI) | .v == 1 and .supported == true and .reason == null and .origin == \"claude\" and .current.ai == \"claude\" and .current.choice == \"claude:default\" and .current.model == \"claude-opus-5-6\" and .session_tokens == 48211" || return
  check_seen "hmd lists the capability switch-v1" 5 "$(S).caps | index(\"switch-v1\") != null"
  check_seen "session-switch is among the controls usable now" 5 "$(S).state.controls.actions | index(\"session-switch\") != null"
  want='["claude:default","claude:haiku","claude:opus","claude:sonnet","local:auto","local:fast","local:strong"]'
  check_seen "the choices are the closed table, without fable in a repo that did not opt in" 20 "[$(AI).choices[].id] | sort == $want"
  check_seen "local:auto and local:fast are available and need no confirm" 20 "[$(AI).choices[] | select(.id == \"local:auto\" or .id == \"local:fast\") | select(.available == true and .confirm == false)] | length == 2"
  check_seen "local:strong (32768) is unavailable: context-too-small" 20 "$(AI).choices[] | select(.id == \"local:strong\") | .available == false and .reason == \"context-too-small\""
  check_seen "another Claude model needs a confirm" 5 "$(AI).choices[] | select(.id == \"claude:opus\") | .confirm == true"

  phone_switch local:auto || return
  accepted "local:auto is accepted, to take effect when the session is idle" local:auto at-idle || return
  check_seen "while the turn runs the request waits, and the phone is told why: not-idle" 60 "$(AI).pending | .choice == \"local:auto\" and .status == \"queued\" and .blocked == \"not-idle\""
  if kill -0 "$pid" 2>/dev/null && log_count_ge '.event == "start"' 1 && ! log_count_ge '.event == "signal" or .event == "start" and .n > 0' 1; then uc_ok "nothing was restarted while the turn runs"; else uc_bad "the busy session was disturbed"; fi
  if jq -se 'any(.[]; .path == "/v1/messages" and .max_tokens == 1)' "$UC_ROOT/llama.log" >/dev/null 2>&1; then uc_ok "the local target was proved with a one-token request while the old session still ran"; else uc_bad "no one-token request reached the local server before the swap"; fi

  mark turn-ends
  : > "$SB/go"
  check_log "when the turn ends the same conversation starts again on local models" 90 '.event == "start" and .gateway == true and .resume == "sid-13a"' 1 || return
  outcome "the phone reads done" done
  check_seen "the phone reads that it is on local models now, and that the session began on cloud" 30 "$(AI) | .current.ai == \"local\" and .current.choice == \"local:auto\" and .origin == \"claude\" and .pending == null"
  tr -d '\r' < "$SB/hmd.pty" > "$SB/hmd.txt"
  uc_has "the terminal says the phone switched the session" "$SB/hmd.txt" '^\[heimdall\] phone switched this session: .+ -> .+ - same conversation'
  notice_hooks
  if jq -se 'any(.[]; (.systemMessage | type) == "string" and (.systemMessage | test("switch"; "i")) and ((.hookSpecificOutput.additionalContext // "") | test("switch"; "i")))' "$SB/notice.out" >/dev/null 2>&1; then
    uc_ok "the next prompt is told: a message to the developer and context for the model"
  else
    uc_bad "the session is not told it was switched" "$(head -c 300 "$SB/notice.out")"
  fi
  notice_hooks
  if [ ! -s "$SB/notice.out" ] || ! grep -qi 'switch' "$SB/notice.out"; then uc_ok "...once"; else uc_bad "the notice was given twice"; fi

  if [ "$(jq -c '.registrations' "$SEEN")" = "$regs" ] && jq -e ".revokes | index(\"$RSID\") == null" "$SEEN" >/dev/null && [ "$(jq -r '.pid_client // empty' "$REPO/.heimdall/app/connect.json")" = "$client" ] && kill -0 "$client" 2>/dev/null; then
    uc_ok "pairing is untouched: the same relay session, the same relay client, nothing registered or revoked"
  else
    uc_bad "the switch disturbed the pairing"
  fi
  check_seen "...and the session code is the same" 5 "$(S).state.identity.session_code == \"$CODE\""
  if [ "$(cd "$REPO" && cat "$HH/local.json" "$HH/ai-backend" .planning/settings.json 2>/dev/null | shasum -a 256)" = "$before" ]; then uc_ok "the saved settings are unchanged: the switch is for this launcher only"; else uc_bad "the switch changed a saved setting"; fi

  mark phone-picks-opus
  phone_switch claude:opus || return
  refused "going back to the cloud without confirm is refused: confirm-required" confirm-required
  phone_switch claude:opus confirm || return
  accepted "with confirm it is accepted" claude:opus at-idle || return
  outcome "the phone reads done" done
  check_seen "the phone reads claude:opus" 30 "$(AI).current | .ai == \"claude\" and .choice == \"claude:opus\""
  trace 01-busy-cloud-to-local
}

# ------------------------------------------------------------------------------------------------------------------------- 2. the local server will not start
scene_local_preflight_fails() {
  local pid port hash
  echo "-- 2. the local server exits on start"
  new_scene s2 sid-13b
  port="$("$UC_PY" -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
  printf '#!/bin/sh\necho ran >> "%s"\necho "cannot load the model" >&2\nexit 1\n' "$SB/serve.ran" > "$SB/serve"
  chmod +x "$SB/serve"
  printf '{"base_url": "http://127.0.0.1:%s", "serve": ["%s"]}\n' "$port" "$SB/serve" > "$HH/local.json"
  in_terminal "$HMD" || return
  pair_phone || return
  pid="$(child_pid)"
  hash="$(shasum -a 256 < "$TRANSCRIPT")"
  check_seen "a server that is down but can be started is still offered" 20 "$(AI).choices[] | select(.id == \"local:auto\") | .available == true" || return
  phone_switch local:auto || return
  accepted "local:auto is accepted" local:auto at-idle || return
  outcome "the phone reads failed: local-start-failed" failed local-start-failed
  if [ -s "$SB/serve.ran" ]; then uc_ok "hmd did try to start the server"; else uc_bad "the serve command never ran"; fi
  if kill -0 "$pid" 2>/dev/null && [ "$(child_pid)" = "$pid" ] && [ "$(shasum -a 256 < "$TRANSCRIPT")" = "$hash" ]; then uc_ok "the same cloud claude is still running on an untouched transcript"; else uc_bad "a failed preflight touched the session"; fi
  check_seen "and the phone reads it is still on the cloud" 10 "$(AI).current | .ai == \"claude\" and .choice == \"claude:default\""
  trace 02-local-preflight-fails
}

# ------------------------------------------------------------------------------------------------------------------- 3. started via local -> cloud -> back
scene_local_origin() {
  echo "-- 3. a session started via local, the phone picks the cloud"
  new_scene s3 sid-13c
  printf '{"base_url": "%s"}\n' "$LLAMA_URL" > "$HH/local.json"
  in_terminal "$HMD" via local || return
  pair_phone || return
  check_seen "the phone reads a local session that cannot go to the cloud yet" 30 \
    "$(AI) | .origin == \"local\" and .current.ai == \"local\" and ([.choices[] | select(.id | startswith(\"claude:\"))] | length >= 4 and all(.[]; .available == false and .reason == \"laptop-consent-needed\"))" || return
  phone_switch claude:default confirm || return
  refused "without consent at the laptop the cloud is not-allowed, even with confirm" not-allowed
  : > "$SB/consent.pty"
  uc_run "$UC_HOME" "$REPO" "${HMD_ENV[@]}" -- "$UC_PY" -I "$UC_ROOT/pty.py" 60 "$SB/consent.pty" "$SB/consent.rc" "$APP_HMD" via claude-code app remote-cloud on
  if [ "$(cat "$SB/consent.rc" 2>/dev/null)" = 0 ]; then uc_ok "the developer allows it at a terminal: hmd via claude-code app remote-cloud on"; else uc_bad "remote-cloud on failed" "$(head -c 300 "$SB/consent.pty" | LC_ALL=C tr '\r\n' '  ')"; return; fi
  check_seen "the phone now reads the cloud choices as available" 30 "$(AI).choices[] | select(.id == \"claude:default\") | .available == true and .confirm == true" || return
  phone_switch claude:default || return
  refused "without confirm: confirm-required" confirm-required
  mark phone-confirms-cloud
  phone_switch claude:default confirm || return
  accepted "with confirm it is accepted" claude:default at-idle || return
  outcome "the phone reads done" done
  check_seen "the phone reads the cloud, in a session that began local" 30 "$(AI) | .current.ai == \"claude\" and .origin == \"local\""
  mark phone-picks-local
  phone_switch local:auto || return
  accepted "back to local needs no confirm" local:auto at-idle || return
  outcome "the phone reads done" done
  check_seen "the phone reads local again" 30 "$(AI).current.ai == \"local\""
  trace 03-local-origin-cloud-and-back
}

# --------------------------------------------------------------------------------------------------------------------------- 4. the new claude dies on start
scene_new_child_dies() {
  echo "-- 4. the new claude dies on start"
  new_scene s4 sid-13d
  printf '@0 set status=idle sessionId=%s version=2.1.322\n@1 exit 1\n@2 set status=idle\n' "$CSID" > "$SB/script"
  in_terminal "$HMD" || return
  pair_phone || return
  check_seen "the phone is offered local:auto" 20 "$(AI).choices[] | select(.id == \"local:auto\") | .available == true" || return
  phone_switch local:auto || return
  accepted "local:auto is accepted" local:auto at-idle || return
  check_log "the previous claude comes back on the same conversation" 120 '.event == "start" and .gateway == false and .resume == "sid-13d"' 1 || return
  outcome "the phone reads rolled-back: start-failed" rolled-back start-failed
  check_seen "and that it is still on the cloud" 30 "$(AI).current | .ai == \"claude\" and .choice == \"claude:default\""
  trace 04-new-child-dies
}

# ------------------------------------------------------------------------------------------------------------------------------------- 5. a plain claude
scene_plain_claude() {
  echo "-- 5. a plain claude session"
  new_scene s5 sid-13e
  in_terminal "$UC_BIN/claude" --agent heimdall || return
  pair_phone || return
  check_seen "the phone reads that this session cannot be switched: unsupervised, no choices" 20 "$(AI) | .supported == false and .reason == \"unsupervised\" and ((.choices // []) | length) == 0" || return
  check_seen "switch-v1 is not listed" 5 "$(S).caps | index(\"switch-v1\") == null"
  check_seen "session-switch is not among the usable controls" 5 "$(S).state.controls.actions | index(\"session-switch\") == null"
  phone_switch local:auto || return
  refused "a forced command is refused: unsupervised" unsupervised
  trace 05-plain-claude
}

# ---------------------------------------------------------------------------------------------------------------- 6. an update restart of a switched session
scene_update_restart() {
  local cpid lpid rdir old new stop_ts
  echo "-- 6. an update restart of a session the phone switched to local"
  new_scene s6 sid-13f
  in_terminal "$HMD" || return
  pair_phone || return
  check_seen "the phone is offered local:auto" 20 "$(AI).choices[] | select(.id == \"local:auto\") | .available == true" || return
  phone_switch local:auto || return
  accepted "local:auto is accepted" local:auto at-idle || return
  outcome "(setup) the session is switched to local" done || return
  cpid="$(child_pid)"; lpid="$(child_env HMD_LAUNCHER_PID)"; rdir="$(child_env HMD_RESTART_DIR)"; old="$(child_env HMD_LAUNCHER_START_HMD)"
  new="${old%.*}.$((10#${old##*.} + 1))"
  jq --arg v "$new" '.version = $v' "$HH/.claude-plugin/plugin.json" > "$SB/plugin.json" && cat "$SB/plugin.json" > "$HH/.claude-plugin/plugin.json"
  wait_for 30 jq -e '.status == "idle"' "$UC_HOME/.claude/sessions/$cpid.json"
  stop_ts="$(jq -r '.statusUpdatedAt / 1000' "$UC_HOME/.claude/sessions/$cpid.json")"
  mark update-restart
  jq -n --arg sid "$CSID" --argjson pid "$cpid" --argjson ts "$stop_ts" --arg a "$old" --arg b "$new" \
    '{session_id: $sid, claude_pid: $pid, stop_ts: $ts, pending: {hmd: [$a, $b]}}' > "$rdir/req.tmp" && mv "$rdir/req.tmp" "$rdir/req.json"
  kill -USR1 "$lpid" 2>/dev/null
  check_log "the update restart brings the conversation back on local models" 90 '.event == "start" and .env.HMD_RESTART_COUNT == "1" and .gateway == true and .resume == "sid-13f"' 1 || return
  check_seen "the phone still reads local, from a session that began on cloud" 60 "$(AI) | .current.ai == \"local\" and .current.choice == \"local:auto\" and .origin == \"claude\""
  trace 06-update-restart-stays-local
}

for scene in busy_cloud_to_local local_preflight_fails local_origin new_child_dies plain_claude update_restart; do
  printf '{"base_url": "%s"}\n' "$LLAMA_URL" > "$HH/local.json"
  "scene_$scene"
  end_session
done

uc_jq "the relay and the phone ran to the end without an error of their own" '.errors == []' "$SEEN"
if [ ! -s "$UC_SECURITY_LOG" ]; then uc_ok "the keychain was never asked"; else uc_bad "the journey asked the keychain" "$(head -c 200 "$UC_SECURITY_LOG")"; fi
uc_finish
