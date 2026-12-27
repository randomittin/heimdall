#!/usr/bin/env bash
# The pair window's account mode (bin/heimdall-app): what its supervisor does about removed phones, a changed GitHub account, a connect --confirm and
# a code it may not offer. A stand-in relay client and a stand-in grant endpoint, all under one sandbox that the account database names as HOME.
# budget: 120 -- it waits on a real supervisor's polls and real process exits
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
W="$(cd "$HERE/.." && pwd)"
S="$(mktemp -d)"; S="$(cd "$S" && pwd -P)"
mkdir -p "$S/home/.heimdall" "$S/ctl" "$S/bin" "$S/shim" "$S/tmp"
PIDS="" RELAY_PID=""
PASS=0 FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; [ -z "${2:-}" ] || echo "      $2"; FAIL=$((FAIL + 1)); }

cat > "$S/shim/sitecustomize.py" <<'PY'
import os, pwd
_h = os.environ.get("UC_PWD_HOME")
if _h:
    _l = pwd.getpwuid
    def getpwuid(uid):
        e = _l(uid)
        return pwd.struct_passwd((e.pw_name, e.pw_passwd, e.pw_uid, e.pw_gid, e.pw_gecos, _h, e.pw_shell))
    pwd.getpwuid = getpwuid
PY
cat > "$S/bin/gh" <<EOF
#!/bin/sh
if [ -r "$S/token" ]; then cat "$S/token"; exit 0; fi
echo 'no oauth token found for github.com' >&2; exit 1
EOF
chmod +x "$S/bin/gh"

cat > "$S/relay.py" <<'PY'
import json, os, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
ctl = sys.argv[1]


class Grants(BaseHTTPRequestHandler):
    def log_message(self, *args):
        return

    def reply(self, status, body):
        raw = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
        with open(os.path.join(ctl, "relay.json")) as f:
            now = json.load(f)
        if self.path != "/identity/github/laptop" or now["mode"] == "old":
            return self.reply(404, {"error": "not found"})
        if now["mode"] == "503":
            return self.reply(503, {"error": "account sync unavailable"})
        if body.get("gh_token") != now["token"]:
            return self.reply(401, {"error": "bad credentials"})
        self.reply(200, {"laptop_grant": "FIXTUREgrant-%d" % now["gh_id"], "gh_id": now["gh_id"], "gh_login": now["gh_login"], "exp": int(time.time()) + 86400})


server = ThreadingHTTPServer(("127.0.0.1", 0), Grants)
with open(os.path.join(ctl, "port"), "w") as f:
    f.write(str(server.server_port))
server.serve_forever()
PY

cat > "$S/bin/heimdall-relay-client" <<'PY'
#!/usr/bin/env python3
# stand-in for the relay client: says how it was started, marks its registration, binds a phone when told, and notes being stopped
import json, os, secrets, signal, sys, time
sys.path.insert(0, os.environ["V_LIB"])
import hmd_account_sync as ACC, hmd_devices as DEV, hmd_private_state as P, hmd_session_login as LOGIN
a = sys.argv[1:]
ctl = os.environ["V_CTL"]
if "--resume-only" in a or "--identity-revoke" in a or "--repo" not in a:
    sys.exit(0)
repo = os.path.realpath(a[a.index("--repo") + 1])
code = a[a.index("--code") + 1] if "--code" in a else ""
account = "--account" in a
kind = "confirm" if "--no-confirm" not in a else "account" if account else "code"


def log(*words):
    with open(os.path.join(ctl, "events"), "a") as f:
        f.write(" ".join(str(w) for w in words) + "\n")


if code:
    sys.stdin.readline()
grant = ACC.grant_load(a[a.index("--relay") + 1], repo) if account else None
mark = "registered-%s.json" % code


def unmark():
    record = P.read_json(repo, ".heimdall/app", mark)
    if record and record.get("pid") == os.getpid():
        P.remove(repo, ".heimdall/app", mark)


def stop(*_):
    log("term", os.getpid(), os.path.basename(repo))
    if code:
        unmark()
    sys.exit(0)


signal.signal(signal.SIGTERM, stop)
if code and kind != "confirm":
    P.write(repo, ".heimdall/app", mark, json.dumps({"code": code, "exp": int(time.time()) + 300, "pid": os.getpid(), "account": grant is not None}).encode())
log("launch", os.getpid(), os.path.basename(repo), kind)
told = os.path.join(ctl, "bind-%d" % os.getpid())
while True:
    if os.path.exists(told):
        with open(told) as f:
            phone = json.load(f)
        os.remove(told)
        device_id = DEV.device_id(secrets.token_bytes(32))
        DEV.write_record(repo, {"v": 1, "id": device_id, "label": phone["label"], "gh_login": "octocat", "via": phone.get("via", "account"),
                                "code": code, "bound_at": int(time.time()), "last_seen": int(time.time()), "caps": [], "push_fps": [], "pid": os.getpid(),
                                "install_fp": phone.get("install_fp"), "gh_id": phone.get("gh_id", 1), "last_delivered_at": None})
        LOGIN.save(repo, a[a.index("--relay") + 1], secrets.token_hex(8), {"token": "fixture-token", "priv": "fixture-key"}, device_id=device_id,
                   pid=os.getpid(), bound_at=int(time.time()))
        unmark()
    time.sleep(0.05)
PY
chmod +x "$S/bin/heimdall-relay-client"

relay_says() {  # MODE GH_ID LOGIN TOKEN
  printf '{"mode":"%s","gh_id":%s,"gh_login":"%s","token":"%s"}' "$1" "$2" "$3" "$4" > "$S/ctl/relay.tmp" && mv "$S/ctl/relay.tmp" "$S/ctl/relay.json"
}
TOKEN1=supervisor-suite-fake-token-one-0123456789 TOKEN2=supervisor-suite-fake-token-two-0123456789 TOKEN3=supervisor-suite-fake-token-three-012345
relay_says ok 1 octocat "$TOKEN1"
printf '%s\n' "$TOKEN1" > "$S/token"
: > "$S/ctl/events"
python3 -I -B "$S/relay.py" "$S/ctl" > "$S/relay.log" 2>&1 & RELAY_PID=$!
i=0; while [ ! -s "$S/ctl/port" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
RELAY="http://127.0.0.1:$(cat "$S/ctl/port")"

# HEIMDALL_HOME is the account's own home (the patched account database names it): a repo pairs by default only from there
ENVV=(HOME="$S/home" HEIMDALL_HOME="$S/home/.heimdall" TMPDIR="$S/tmp" PYTHONPATH="$S/shim" UC_PWD_HOME="$S/home"
  PATH="$S/bin:$(dirname "$(command -v git)"):$(dirname "$(command -v jq)"):/usr/bin:/bin:/usr/sbin:/sbin" HMD_SESSION_LOGIN_STORE=file
  HEIMDALL_RELAY_CLIENT_BIN="$S/bin/heimdall-relay-client" V_LIB="$W/bin/lib" V_CTL="$S/ctl" HMD_RELAY_URL="$RELAY" HMD_TAILSCALE_BIN="$S/no-tailscale"
  HMD_ACCOUNT_CHECK_S=1 HMD_ACCOUNT_RETRY_S=1 HMD_PAIR_WINDOW_POLL_S=0.2 HMD_PAIR_WINDOW_RESTART_S=1 HMD_RESUME_RECONCILE_S=2)
run() { env -i "${ENVV[@]}" "$@"; }
app() { run bash "$W/bin/heimdall-app" "$@"; }
until_ok() { local n=$(($1 * 5)); shift; while [ "$n" -gt 0 ]; do "$@" >/dev/null 2>&1 && return 0; sleep 0.2; n=$((n - 1)); done; return 1; }
repo_of() { printf '%s/%s' "$S" "$1"; }
launches() { grep -c "^launch [0-9]* $1 $2\$" "$S/ctl/events"; }  # REPO-NAME KIND
launched_at_least() { [ "$(launches "$1" "$2")" -ge "$3" ]; }
last_pid() { grep "^launch [0-9]* $1 $2\$" "$S/ctl/events" | tail -1 | cut -d' ' -f2; }
stopped() { grep -q "^term $1 " "$S/ctl/events"; }
term_line() { grep -n "^term $1 " "$S/ctl/events" | head -1 | cut -d: -f1; }
state_is() { jq -e --arg s "$2" '.state == $s' "$(repo_of "$1")/.heimdall/app/pair-window.json"; }
window_pid() { jq -r .pid "$(repo_of "$1")/.heimdall/app/pair-window.json" 2>/dev/null; }
devices() { run python3 "$W/bin/lib/hmd_devices.py" list --repo "$(repo_of "$1")"; }
phone_gone() { ! devices "$1" | jq -e --arg l "$2" 'any(.[]; .label == $l)'; }
phone_there() { devices "$1" | jq -e --arg l "$2" 'any(.[]; .label == $l)'; }
bind() { printf '%s' "$2" > "$S/ctl/bind-$1.tmp" && mv "$S/ctl/bind-$1.tmp" "$S/ctl/bind-$1"; }
# pair REPO LABEL JSON -- the window's newest unbound client takes this phone; 0 once its record is there
pair() { local p; p="$(last_pid "$1" account)"; bind "$p" "$3"; until_ok 10 phone_there "$1" "$2"; }
deny_fp() { run python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import hmd_account_sync as S; S.deny(sys.argv[2], sys.argv[3])' "$W/bin/lib" "$(repo_of "$1")" "$2"; }
FP() { python3 -c 'import base64, hashlib, sys; print(base64.urlsafe_b64encode(hashlib.sha256(sys.argv[1].encode()).digest()).decode().rstrip("="))' "$1"; }
start() {  # REPO-NAME, then VAR=val for this session start's environment
  local name="$1"; shift
  sleep 900 & local cpid=$!
  PIDS="$PIDS $cpid"; eval "CLAUDE_$name=$cpid"
  env -i "${ENVV[@]}" "$@" bash "$W/bin/heimdall-app" pair-window --session "sup-$name" --pid "$cpid" --repo "$(repo_of "$name")" > "$S/start-$name.out" 2>&1
}
# connect_like REPO-NAME [ARG…] -- a code-offering client as `connect` (no --code-only) or `add-device` (--code-only) starts it; CLIENT is its pid
connect_like() {
  local name="$1"; shift
  env -i "${ENVV[@]}" "$S/bin/heimdall-relay-client" --relay "$RELAY" --repo "$(repo_of "$name")" --ui-port 0 --code TESTCODE --no-confirm "$@" <<< "fixture" &
  CLIENT=$!
  PIDS="$PIDS $CLIENT"
  until_ok 10 grep -q "^launch $CLIENT " "$S/ctl/events"
}
finish() { app disconnect --repo "$(repo_of "$1")" --forget-local >/dev/null 2>&1; }
cleanup() {
  local p r
  for r in r1 r2 r3 r4 r5 r6 r7; do [ -d "$(repo_of "$r")" ] && finish "$r"; done
  for p in $PIDS $RELAY_PID; do kill "$p" 2>/dev/null; done
  for p in $(ps -axww -o pid=,command= | grep -F "$S" | grep -E 'heimdall-relay-client|pair-window-loop|hmd-ui' | grep -v grep | awk '{print $1}'); do kill "$p" 2>/dev/null; done
  rm -rf "$S"
}
trap cleanup EXIT

for r in r1 r2 r3 r4 r5 r6 r7; do
  git init -q "$(repo_of "$r")"
  run python3 "$W/bin/lib/hmd_relay_approval.py" approve --relay="$RELAY" --repo="$(repo_of "$r")" >/dev/null
done
if ! app status --repo "$(repo_of r1)" | grep -q '^account sync: ' || app status --repo "$(repo_of r1)" | grep -q 'HOME is not this account'; then
  echo "FAIL: the sandbox is not this account's home for the product -- nothing is run (the real ~/.heimdall would be used)"
  exit 1
fi

# ── 1. disconnect --device: the window that still carries the old deny list is withdrawn BEFORE the phone is revoked ────────────────────────────────
start r1
if until_ok 20 launched_at_least r1 account 1 && pair r1 one "{\"label\":\"one\",\"install_fp\":\"$(FP one)\"}" && until_ok 20 launched_at_least r1 account 2; then
  first="$(grep "^launch [0-9]* r1 account$" "$S/ctl/events" | head -1 | cut -d' ' -f2)"; window="$(last_pid r1 account)"
  app disconnect --repo "$(repo_of r1)" --device one > "$S/disc.out" 2>&1
  until_ok 15 stopped "$window"
  if [ -n "$(term_line "$window")" ] && [ -n "$(term_line "$first")" ] && [ "$(term_line "$window")" -lt "$(term_line "$first")" ]; then
    ok "disconnect --device stops the unclaimed window first, then revokes the phone"
  else
    bad "the phone was revoked while a window with the old deny list was still offered" "window term line $(term_line "$window"), phone term line $(term_line "$first"): $(head -c 300 "$S/disc.out")"
  fi
  until_ok 20 launched_at_least r1 account 3
  window="$(last_pid r1 account)"
  deny_fp r1 "$(FP intruder)"
  bind "$window" "{\"label\":\"intruder\",\"install_fp\":\"$(FP intruder)\"}"
  if until_ok 10 grep -q "^term $window " "$S/ctl/events" && until_ok 10 phone_gone r1 intruder; then
    ok "a phone the repo refuses that reached the window is revoked, not kept"
  else
    bad "a refused phone was kept" "$(devices r1 | head -c 300)"
  fi
else
  bad "setup 1: no account window" "$(cat "$S/start-r1.out") $(tail -3 "$S/ctl/events")"
fi
finish r1

# ── 2. the account changes while the window is full, and while it is only held: the previous account's phones go, a QR phone stays ──────────────────
start r2 HMD_PAIR_MAX_DEVICES=2
if until_ok 20 launched_at_least r2 account 1 && pair r2 a1 '{"label":"a1","gh_id":1}' && until_ok 20 launched_at_least r2 account 2 \
    && pair r2 qr '{"label":"qr","via":"qr","gh_id":null}' && until_ok 20 state_is r2 full; then
  relay_says 503 2 hubot "$TOKEN2"; printf '%s\n' "$TOKEN2" > "$S/token"
  sleep 3
  if phone_there r2 a1 >/dev/null && ! state_is r2 signed-out >/dev/null 2>&1; then ok "a 503 account sync unavailable revokes nothing and is not a sign-out"; else bad "a 503 was acted on" "$(cat "$(repo_of r2)/.heimdall/app/pair-window.json")"; fi
  relay_says ok 2 hubot "$TOKEN2"
  if until_ok 20 phone_gone r2 a1 && phone_there r2 qr >/dev/null; then ok "full window: the previous account's phone is revoked, the QR one is not"; else bad "full window: the account change was not reconciled" "$(devices r2 | head -c 400)"; fi
  n="$(launches r2 account)"
  until_ok 20 launched_at_least r2 account $((n + 1))
  pair r2 a2 '{"label":"a2","gh_id":2}'
  eval "kill \$CLAUDE_r2" 2>/dev/null
  sleep 2
  relay_says ok 3 third "$TOKEN3"; printf '%s\n' "$TOKEN3" > "$S/token"
  if until_ok 20 phone_gone r2 a2 && phone_there r2 qr >/dev/null; then ok "held window: the previous account's phone is revoked, the QR one is not"; else bad "held window: the account change was not reconciled" "$(devices r2 | head -c 400)"; fi
else
  bad "setup 2: no full window" "$(cat "$S/start-r2.out") $(tail -3 "$S/ctl/events")"
fi
finish r2
relay_says ok 1 octocat "$TOKEN1"; printf '%s\n' "$TOKEN1" > "$S/token"

# ── 3. a connect --confirm compares every phone: nothing is offered beside it ───────────────────────────────────────────────────────────────────────
start r3
if until_ok 20 launched_at_least r3 account 1; then
  window="$(last_pid r3 account)"
  env -i "${ENVV[@]}" "$S/bin/heimdall-relay-client" --relay "$RELAY" --repo "$(repo_of r3)" --ui-port 0 < /dev/null & sim=$!
  PIDS="$PIDS $sim"
  until_ok 10 launched_at_least r3 confirm 1
  run python3 -c 'import json, sys; sys.path.insert(0, sys.argv[1]); import hmd_private_state as P
P.write(sys.argv[2], ".heimdall/app", "connect.json", json.dumps({"mode": "relay", "pid_client": int(sys.argv[3]), "confirm": True}).encode())' "$W/bin/lib" "$(repo_of r3)" "$sim"
  n="$(launches r3 account)"
  if until_ok 10 stopped "$window" && sleep 3 && [ "$(launches r3 account)" = "$n" ]; then ok "a live connect --confirm: the window's unclaimed client is stopped and none is started"; else bad "a window is offered beside a connect --confirm" "$(tail -4 "$S/ctl/events")"; fi
  kill "$sim" 2>/dev/null; rm -f "$(repo_of r3)/.heimdall/app/connect.json"
  if until_ok 20 launched_at_least r3 account $((n + 1)); then ok "...and offered again when it is over"; else bad "no window after the connect --confirm ended" "$(cat "$(repo_of r3)/.heimdall/app/pair-window.json")"; fi
  rm -f "$S/token"
  until_ok 30 state_is r3 signed-out
  pid="$(window_pid r3)"
  run python3 - "$S" "$W/bin/heimdall-app" "$(repo_of r3)" "$RELAY" <<'PY' > "$S/pty.out" 2>&1
import os, pty, select, signal, sys, time
sandbox, app, repo, relay = sys.argv[1:]
events = os.path.join(sandbox, "ctl", "events")


def confirm_launches():
    with open(events) as f:
        return f.read().count(" r3 confirm")


before = confirm_launches()
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", app, "connect", "--confirm", "--relay", relay, "--repo", repo, "--port", "0"])
end, seen = time.time() + 40, False
while time.time() < end and not seen:
    if select.select([fd], [], [], 0.2)[0]:
        try:
            sys.stdout.write(os.read(fd, 4096).decode("utf-8", "replace"))
        except OSError:
            break
    seen = confirm_launches() > before
print("\nCLIENT-STARTED" if seen else "\nNO-CLIENT")
os.killpg(pid, signal.SIGTERM)
time.sleep(1)
try:
    os.killpg(pid, signal.SIGKILL)
except OSError as exc:
    print("connect already gone: %s" % exc)
PY
  if grep -q '^CLIENT-STARTED' "$S/pty.out" && ! kill -0 "$pid" 2>/dev/null; then ok "connect --confirm stops the pair window whatever its state (here signed out)"; else bad "the pair window outlives a connect --confirm" "$(tail -c 600 "$S/pty.out")"; fi
  printf '%s\n' "$TOKEN1" > "$S/token"
else
  bad "setup 3: no account window" "$(cat "$S/start-r3.out")"
fi
finish r3

# ── 6. disconnect --device: every client offering a code with no phone goes, `connect`'s and `add-device`'s too; one serving a phone stays ──────────
start r6
if until_ok 20 launched_at_least r6 account 1 && pair r6 one "{\"label\":\"one\",\"install_fp\":\"$(FP one)\"}" && until_ok 20 launched_at_least r6 account 2; then
  first="$(grep "^launch [0-9]* r6 account$" "$S/ctl/events" | head -1 | cut -d' ' -f2)"
  connect_like r6; c1="$CLIENT"
  connect_like r6 --code-only; c2="$CLIENT"
  connect_like r6; kept="$CLIENT"
  bind "$kept" "{\"label\":\"kept\",\"via\":\"code\",\"install_fp\":\"$(FP kept)\"}"
  until_ok 10 phone_there r6 kept
  app disconnect --repo "$(repo_of r6)" --device one > "$S/disc6.out" 2>&1
  until_ok 15 stopped "$c1"
  until_ok 15 stopped "$c2"
  if [ -n "$(term_line "$c1")" ] && [ -n "$(term_line "$c2")" ] && [ -n "$(term_line "$first")" ] \
      && [ "$(term_line "$c1")" -lt "$(term_line "$first")" ] && [ "$(term_line "$c2")" -lt "$(term_line "$first")" ]; then
    ok "disconnect --device closes a connect's and an add-device's code window before the phone is revoked"
  else
    bad "a client still offering the old list was left" "c1 $(term_line "$c1") c2 $(term_line "$c2") phone $(term_line "$first"): $(head -c 300 "$S/disc6.out")"
  fi
  if ! stopped "$kept" && kill -0 "$kept" 2>/dev/null && phone_there r6 kept >/dev/null; then ok "...and never one that serves a phone"; else bad "a client serving a phone was stopped" "$(devices r6 | head -c 300)"; fi
else
  bad "setup 6: no account window" "$(cat "$S/start-r6.out") $(tail -3 "$S/ctl/events")"
fi
finish r6

# ── 7. removing a phone that named no install: it cannot be refused by one, so nothing automatic or typed is offered until connect ──────────────────
start r7
if until_ok 20 launched_at_least r7 account 1 && pair r7 qr '{"label":"qr","via":"qr","gh_id":null,"install_fp":null}' && until_ok 20 launched_at_least r7 account 2; then
  window="$(last_pid r7 account)"
  app disconnect --repo "$(repo_of r7)" --device qr > "$S/disc7.out" 2>&1
  until_ok 15 stopped "$window"
  n="$(launches r7 account)"
  sleep 3
  if grep -q 'cannot be refused individually' "$S/disc7.out" && grep -q 'QR' "$S/disc7.out" && stopped "$window" \
      && [ "$(launches r7 account)" = "$n" ] && [ "$(launches r7 code)" = 0 ] && state_is r7 qr-only >/dev/null; then
    ok "removing a phone with no install fingerprint: the window is withdrawn, nothing is offered but the QR, and the user is told"
  else
    bad "a removed phone with no fingerprint may come back" "$(cat "$S/disc7.out") | $(tail -3 "$S/ctl/events") | $(cat "$(repo_of r7)/.heimdall/app/pair-window.json")"
  fi
  if app status --repo "$(repo_of r7)" | grep -q 'cannot be refused individually'; then ok "...and hmd app status says why"; else bad "status does not say why" "$(app status --repo "$(repo_of r7)")"; fi
  env -i "${ENVV[@]}" bash "$W/bin/heimdall-app" connect --repo "$(repo_of r7)" --relay "$RELAY" --port 0 < /dev/null > "$S/connect7.out" 2>&1 & conn=$!
  PIDS="$PIDS $conn"
  if until_ok 20 launched_at_least r7 account $((n + 1)); then ok "...until hmd app connect clears it: the window offers again"; else bad "connect did not clear it" "$(tail -c 400 "$S/connect7.out")"; fi
  kill "$conn" 2>/dev/null
  wait "$conn" 2>/dev/null
else
  bad "setup 7: no account window" "$(cat "$S/start-r7.out") $(tail -3 "$S/ctl/events")"
fi
finish r7

# ── 4, 5. removed phones and no grant path: no typed code at all, only the QR, said in one line ────────────────────────────────────────────────────
deny_fp r4 "$(FP gone)"
start r4 HMD_ACCOUNT_SYNC=0
sleep 4
if [ "$(launches r4 code)" = 0 ] && state_is r4 qr-only >/dev/null && ! grep -q 'session code' "$S/start-r4.out" && grep -q 'no typed code' "$S/start-r4.out"; then
  ok "account sync off and a removed phone: no code is registered and the start says why"
else
  bad "a code was offered that cannot keep the removed phone out" "launches $(launches r4 code): $(cat "$S/start-r4.out")"
fi
if env -i "${ENVV[@]}" HMD_ACCOUNT_SYNC=0 bash "$W/bin/heimdall-app" status --repo "$(repo_of r4)" | grep -q '^pairing code: none'; then ok "...and hmd app status says it"; else bad "status does not say there is no code"; fi
finish r4
relay_says old 1 octocat "$TOKEN1"
rm -f "$S/home/.heimdall/app/account"/grant-*.json  # a relay that never had account sync holds no grant of this laptop
deny_fp r5 "$(FP gone)"
start r5
if until_ok 20 state_is r5 qr-only && sleep 2 && [ "$(launches r5 code)" = 0 ] && [ "$(launches r5 account)" = 0 ]; then
  ok "a relay with no account sync and a removed phone: no code is registered, no client is respawned"
else
  bad "a code was offered through a relay that cannot keep the removed phone out" "code $(launches r5 code) account $(launches r5 account): $(cat "$(repo_of r5)/.heimdall/app/pair-window.json")"
fi
finish r5

echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
