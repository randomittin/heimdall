#!/usr/bin/env bash
# Journey 12 -- the phone signed into your GitHub account finds your laptop's sessions, with no code and no QR
# (README "The phone companion", docs/superpowers/specs/2026-12-26-github-auto-login.md section 5, L1-L8).
#
#   A developer is signed in to GitHub on the laptop (`gh`) and on their phone. Starting a Claude session in a repo is all they do on the laptop.
#     L8  off means off: HMD_PAIR_WINDOW=0 starts nothing, HMD_ACCOUNT_SYNC=0 keeps today's code window -- no grant is asked for either way
#     L7  a relay with no account sync gets today's one code registration, and `hmd app status` says so
#     L1  the signed-in phone lists the repo's session and claims it; status names the phone and `account sync: on (@login)`, the Claude session is told
#     L2  a second phone of the same account joins the same repo (the window opens the next session beside the first phone)
#     L3  another GitHub account sees nothing
#     L4  `disconnect --device` keeps that phone out until `connect` clears it (which also pairs a phone by QR, kept by L6)
#     L5  `gh` signed out: nothing is offered and the phones stay paired; signing in again brings the roster back with no restart
#     L6  `gh` switches account: the phones paired by account under the old one are revoked, the QR one is not
# Refused binds (no `via`, an unknown one), the other off switches and the races are pinned beside it: test/app-account-sync.test.sh and
# test/app-account-supervisor.test.sh.
#
# The relay and the phones are one python process this journey starts and stops by pid (test/lib/fake_relay_code.py and pair_code_harness.py). `gh` is a
# double whose login is a file this journey rewrites. Account sync keeps its grant in the ACCOUNT's own home, which the account database names and no
# variable moves, so every python process of this journey reads a stand-in entry from it (a sitecustomize on PYTHONPATH) -- proved in effect before
# anything runs, and the real home is checked to hold nothing of this journey's afterwards. That stand-in home is laid out as install.sh lays it out: a
# git clone of the plugin with the .gitignore it ships. A work tree, so every store of this journey (approvals, grants, choices) is kept in one, and what
# hmd keeps there must not read as a local change to the clone, which `hmd update` would take for a developer's edit.
# Waits read state files and the fake relay's own log, not `hmd app status` (seconds a call under load); each wait is bounded.
# Mutants (test/use-cases/mutants.list): HMD_PAIR_WINDOW=0 ignored, a disconnected phone not remembered, no next session after a bind. The checks that
# catch them end the journey at once (`must`), so a mutant costs no more than the path up to it.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
. "$HERE/../lib.sh"
uc_begin 12_sessions_follow_your_github
uc_tree
uc_fakebin
UC_PATH="${HMD_MKTEMP_SHIM_DIR:+$HMD_MKTEMP_SHIM_DIR:}$UC_PATH"
uc_sandbox acct

# the account's own home: a repo pairs by default only from there, and the account database (patched below) says the sandbox HOME is this account's
HH="$UC_HOME/.heimdall"
CTL="$UC_ROOT/acct/relay"
SEEN="$CTL/seen.json"
SHIM="$UC_ROOT/acct/pwdshim"
TOKEN_FILE="$UC_ROOT/acct/gh-token"
TOKEN1="journey-12-fake-github-token-one-0123456789"    # fake on purpose, and looked for verbatim below
TOKEN2="journey-12-fake-github-token-two-0123456789"
REAL_HOME="$(python3 -I -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')"
DRIVER_PID="" CLAUDE_PID="" RELAY="" CMD_N=0 PHONE_RES=""
REPOS="shop off legacy"

HMD_ENV=(HEIMDALL_HOME="$HH" HMD_SESSION_LOGIN_STORE=file HMD_RELAY_STREAM_TRANSPORT=ndjson HMD_RELAY_BACKOFF_BASE_MS=200
  HMD_TAILSCALE_BIN="$UC_ROOT/acct/no-tailscale" PYTHONPATH="$SHIM" UC_PWD_HOME="$UC_HOME" HMD_ACCOUNT_CHECK_S=1 HMD_ACCOUNT_RETRY_S=1
  HMD_PAIR_WINDOW_POLL_S=1 HMD_PAIR_WINDOW_RESTART_S=1 HMD_RESUME_RECONCILE_S=5)

repo_dir() { printf '%s/%s' "$UC_WORK" "$1"; }
hmd_in() { local repo="$1"; shift; uc_run "$UC_HOME" "$(repo_dir "$repo")" "${HMD_ENV[@]}" HMD_RELAY_URL="$RELAY" -- "$UC_TREE/bin/hmd" "$@"; }
# the SessionStart hook's own command line: session id, the Claude process's pid, the repo. $1 repo, the rest VAR=val for the hook's environment
session_start() {
  local repo="$1"; shift
  uc_run "$UC_HOME" "$(repo_dir "$repo")" "${HMD_ENV[@]}" HMD_RELAY_URL="$RELAY" "$@" -- \
    "$UC_TREE/bin/hmd" app pair-window --session "journey12-$repo" --pid "$CLAUDE_PID" --repo "$(repo_dir "$repo")"
}
session_end() { hmd_in "$1" app pair-window --stop --session "journey12-$1" --repo "$(repo_dir "$1")"; }
code_of() { uc_run "$UC_HOME" "$(repo_dir "$1")" "${HMD_ENV[@]}" -- "$UC_PY" "$UC_TREE/bin/lib/hmd_session_code.py" --repo "$(repo_dir "$1")"; tr -d '\n' < "$UC_OUT"; }

wait_until() { local n=$(( $1 * 2 )); shift; while [ "$n" -gt 0 ]; do "$@" && return 0; sleep 0.5; n=$((n - 1)); done; return 1; }
wait_text() { grep -Eq -- "$2" "$1" 2>/dev/null; }
seen() { jq -e "$@" "$SEEN" >/dev/null 2>&1; }
# must CHECK [DETAIL] -- the journey cannot go on past this one: fail it and end here (exit 1, which is how a mutant is killed)
must() { uc_bad "$@"; uc_finish; }

# phone OP [JSON] -- one command to the relay-and-phone process; its answer is the file PHONE_RES
phone() {
  local json="${2:-}"
  [ -n "$json" ] || json='{}'
  CMD_N=$((CMD_N + 1))
  printf '%s' "$json" | jq -c --arg op "$1" '. + {op: $op}' > "$CTL/cmd-$CMD_N.tmp" && mv "$CTL/cmd-$CMD_N.tmp" "$CTL/cmd-$CMD_N.json"
  PHONE_RES="$CTL/res-$CMD_N.json"
  wait_until 30 test -e "$PHONE_RES"
}
lists_open() { phone list "{\"phone\":\"$1\"}" && jq -e --arg c "$2" 'any(.sessions[]; .code == $c and .state == "open")' "$PHONE_RES" >/dev/null 2>&1; }
# no session offered to PHONE -- of the repo whose code is $2, or of any repo when $2 is empty
lists_nothing_open() { phone list "{\"phone\":\"$1\"}" && jq -e --arg c "${2:-}" '.status == 200 and all(.sessions[] | select($c == "" or .code == $c); .state != "open")' "$PHONE_RES" >/dev/null 2>&1; }
join() { phone join "{\"phone\":\"$1\",\"code\":\"$2\",\"label\":\"$3\"}" && jq -e '.claimed == true' "$PHONE_RES" >/dev/null 2>&1; }
qr_joins() { phone qr "{\"mark\":$1}" && [ -n "$(jq -r '.sid // empty' "$PHONE_RES")" ]; }

status_of() { hmd_in "$1" app status --repo "$(repo_dir "$1")"; }
# the paired phones of a repo, from its records (bin/lib/hmd_devices.py), not from `hmd app status`
devices() { uc_run "$UC_HOME" "$(repo_dir "$1")" "${HMD_ENV[@]}" -- "$UC_PY" "$UC_TREE/bin/lib/hmd_devices.py" list --repo "$(repo_dir "$1")"; }
paired() { devices "$1"; jq -e --argjson n "$2" 'length == $n' "$UC_OUT" >/dev/null 2>&1; }
only_qr() { devices "$1"; jq -e 'length == 1 and .[0].via == "qr"' "$UC_OUT" >/dev/null 2>&1; }
grant_files() { find "$UC_HOME/.heimdall/app/account" -name 'grant-*.json' 2>/dev/null; }
no_grant() { [ -z "$(grant_files)" ]; }
grant_of() { local f; for f in $(grant_files); do jq -e --argjson id "$1" '.gh_id == $id' "$f" >/dev/null 2>&1 && return 0; done; return 1; }

stop_mine() {
  case "$(ps -ww -o command= -p "${1:-0}" 2>/dev/null)" in *"$UC_ROOT"*) kill -TERM "$1" 2>/dev/null ;; esac
  return 0
}
mine_running() { ps -axww -o pid=,command= 2>/dev/null | grep -F -- "$UC_WORK" | grep -E 'heimdall-(relay-client|app pair-window-loop)|hmd-ui\.py' | awk '{print $1}'; }
none_of_mine_running() { [ -z "$(mine_running)" ]; }
cleanup() {
  local r app
  if [ -n "$RELAY" ]; then
    for r in $REPOS; do
      app="$(repo_dir "$r")/.heimdall/app"
      if [ -e "$app/pair-window.json" ] || [ -e "$app/connect.json" ]; then
        hmd_in "$r" app disconnect --repo "$(repo_dir "$r")" --forget-local >/dev/null 2>&1
      fi
    done
  fi
  for r in $(mine_running); do stop_mine "$r"; done
  stop_mine "$DRIVER_PID"
  [ -z "$CLAUDE_PID" ] || kill "$CLAUDE_PID" 2>/dev/null
  hmd_private_tmp_rm
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ── the world: repos, a signed-in `gh`, the account-database stand-in, the relay and the phones ─────────────────────────────────────────────────────
mkdir -p "$HH" "$CTL" "$SHIM"
cp "$UC_TREE/.gitignore" "$HH/.gitignore"
uc_run "$UC_HOME" "$UC_WORK" -- git init -q "$HH"
uc_run "$UC_HOME" "$HH" -- git add .gitignore
uc_run "$UC_HOME" "$HH" -- git -c user.email=dev@example.com -c user.name=Dev -c commit.gpgsign=false commit -q -m "the installed plugin"
uc_rc "(setup) hmd's home is a git clone, as install.sh leaves it" 0
: > "$HH/setup-done"
cat > "$SHIM/sitecustomize.py" <<'PY'
# this journey's account database: the entry of the account running it says its home is the sandbox HOME
import os
import pwd

_home = os.environ.get("UC_PWD_HOME")
if _home:
    _lookup = pwd.getpwuid

    def getpwuid(uid):
        entry = _lookup(uid)
        return pwd.struct_passwd((entry.pw_name, entry.pw_passwd, entry.pw_uid, entry.pw_gid, entry.pw_gecos, _home, entry.pw_shell))

    pwd.getpwuid = getpwuid
PY
printf '%s\n' "$TOKEN1" > "$TOKEN_FILE"
cat > "$UC_BIN/gh" <<EOF
#!/bin/sh
echo "gh \$*" >> "$UC_ROOT/gh.log"
if [ "\$1" = auth ] && [ "\$2" = token ]; then
  if [ -r "$TOKEN_FILE" ]; then cat "$TOKEN_FILE"; exit 0; fi
  echo 'no oauth token found for github.com' >&2
  exit 1
fi
echo 'fake gh: unsupported' >&2
exit 2
EOF
chmod +x "$UC_BIN/gh"
: > "$UC_ROOT/gh.log"

for r in $REPOS; do
  uc_run "$UC_HOME" "$UC_WORK" -- git init -q "$(repo_dir "$r")"
  uc_run "$UC_HOME" "$(repo_dir "$r")" -- git -c user.email=dev@example.com -c user.name=Dev -c commit.gpgsign=false commit -q --allow-empty -m "start of $r"
done
sleep 900 &   # the process that stands for Claude Code: a session is alive while it is
CLAUDE_PID=$!

cat > "$UC_ROOT/relay.py" <<'PY'
import json
import os
import sys
import time
import traceback

tree, ctl = sys.argv[1], sys.argv[2]
sys.path.insert(0, os.path.join(tree, "test", "lib"))
import pair_code_harness as H
from fake_relay_code import FakeCodeRelay

e2e = H.load_module("hmd_relay_e2e", H.E2E_PATH)
relay = FakeCodeRelay(ttl_s=360, gh_login="octocat", expect_token=os.environ["J_TOKEN"], gh_id=1).start()
phones = {"p1": relay.register_phone(), "p2": relay.register_phone(), "mallory": relay.register_phone(gh_id=99, gh_login="mallory")}
injected = set()


def put(name, obj):
    path = os.path.join(ctl, name)
    with open(path + ".tmp", "w", encoding="utf-8") as f:
        json.dump(obj, f)
    os.replace(path + ".tmp", path)


def registrations():
    with relay.lock:
        return list(relay.registrations)


def code_of(sid):
    return next((r["code"] for r in reversed(registrations()) if r["session_id"] == sid), None)


def listing(phone):
    status, body = phone.list()
    return status, [dict(entry, code=code_of(entry["session_id"])) for entry in body.get("sessions", [])]


def live_roster(code):
    for reg in reversed(registrations()):
        sess = relay.get(reg["session_id"]) if reg["code"] == code else None
        if sess is not None and sess.roster is not None and not sess.ended and sess.install_fp is None and sess.id not in injected:
            return sess
    return None


def run(cmd):
    op = cmd["op"]
    if op == "list":
        status, sessions = listing(phones[cmd["phone"]])
        return {"status": status, "sessions": sessions}
    if op == "join":
        phone = phones[cmd["phone"]]
        status, sessions = listing(phone)
        found = next((s for s in sessions if s["code"] == cmd["code"] and s["state"] == "open"), None)
        if found is None:
            return {"claimed": False, "why": "not listed", "status": status}
        status, body = phone.claim(found["session_id"], cmd.get("label", "Pixel 9"))
        if status != 200:
            return {"claimed": False, "why": body, "status": status}
        status, body = phone.connect(found["session_id"], body["pairing_code"], H.Phone(e2e).pub_b64url, cmd.get("label", "Pixel 9"))
        return {"claimed": status == 200, "status": status, "session": found["session_id"]}
    if op == "set":
        for key in ("account_mode", "expect_token", "gh_id", "gh_login"):
            if key in cmd:
                setattr(relay, key, cmd[key])
        return {"ok": True}
    if op == "inject":  # a relay that binds a phone to the unclaimed roster session without saying how, or saying something unknown
        sess = live_roster(cmd["code"])
        if sess is None:
            return {"sid": None}
        injected.add(sess.id)
        relay.inject_device_bound(sess.id, H.Phone(e2e).pub_b64url, via=cmd.get("via"), device_label="Intruder", gh_login="octocat")
        return {"sid": sess.id}
    if op == "mark":
        with relay.lock:
            return {"mark": len(relay.order)}
    if op == "qr":  # a phone scans the QR of `hmd app connect`: its session never registered a code (the window holds it)
        with relay.lock:
            fresh = relay.order[cmd["mark"]:]
        registered = {r["session_id"] for r in registrations()}
        sids = [s for s in fresh if s not in registered and not relay.get(s).ended]
        if not sids:
            return {"sid": None}
        relay.inject_device_bound(sids[-1], H.Phone(e2e).pub_b64url, via="qr", device_label="QR Phone")
        return {"sid": sids[-1]}
    raise ValueError("unknown op " + op)


def report():
    with relay.lock:
        regs = [{"session": r["session_id"], "code": r["code"], "account": r["account"], "keys": r["keys"], "token_ok": r["token_ok"]} for r in relay.registrations]
        grants = len(relay.grant_requests)
        revokes = list(relay.revokes)
    put("seen.json", {"registrations": regs, "grant_requests": grants, "revokes": revokes})


with open(os.path.join(ctl, "port"), "w", encoding="utf-8") as f:
    f.write(str(relay.port))
done = 0
while True:
    pending = os.path.join(ctl, "cmd-%d.json" % (done + 1))
    if os.path.exists(pending):
        done += 1
        try:
            with open(pending, encoding="utf-8") as f:
                answer = run(json.load(f))
        except Exception:  # told to the journey, which fails on it
            answer = {"error": traceback.format_exc()}
        put("res-%d.json" % done, answer)
    report()
    time.sleep(0.2)
PY
J_TOKEN="$TOKEN1" "$UC_PY" -I -B "$UC_ROOT/relay.py" "$UC_TREE" "$CTL" > "$UC_ROOT/relay.log" 2>&1 &
DRIVER_PID=$!
if wait_until 30 wait_text "$CTL/port" '^[0-9]+$'; then
  RELAY="http://127.0.0.1:$(cat "$CTL/port")"
  uc_ok "(setup) the relay and the phones are up on $RELAY"
else
  uc_fatal "the relay did not start: $(head -c 400 "$UC_ROOT/relay.log" | LC_ALL=C tr '\n' ' ')"
fi
for r in $REPOS; do
  uc_run "$UC_HOME" "$(repo_dir "$r")" "${HMD_ENV[@]}" -- "$UC_PY" "$UC_TREE/bin/lib/hmd_relay_approval.py" approve --relay="$RELAY" --repo="$(repo_dir "$r")"
  [ "$UC_RC" -eq 0 ] || must "(setup) hmd cannot keep a relay approval in an installed (git clone) home" "$(head -c 300 "$UC_ERR" | LC_ALL=C tr '\n' ' ')"
done
# before anything can write: the whole product chain (hmd -> heimdall-app -> python) reads the sandbox as this account's home, or nothing runs
status_of shop
if grep -q '^account sync: ' "$UC_OUT" && ! grep -q 'HOME is not this account' "$UC_OUT"; then
  uc_ok "(setup) every process of this journey keeps account state under the sandbox HOME, not the real one"
else
  uc_fatal "the sandbox is not this account's home for the product: account sync would use the real ~/.heimdall ($(head -c 300 "$UC_OUT" | LC_ALL=C tr '\n' ' '))"
fi
SHOP="$(code_of shop)" OFF="$(code_of off)" LEGACY="$(code_of legacy)"
[ -n "$SHOP" ] && [ -n "$OFF" ] && [ "$SHOP" != "$OFF" ] || uc_fatal "the repos have no session codes"

# ── L8. off means off ───────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
session_start off HMD_PAIR_WINDOW=0
if grep -q 'pair window off' "$UC_OUT" && [ ! -e "$(repo_dir off)/.heimdall/app/pair-window.json" ]; then
  uc_ok "L8 HMD_PAIR_WINDOW=0: no window"
else
  must "L8 HMD_PAIR_WINDOW=0 did not keep the window off" "$(head -c 300 "$UC_OUT" | LC_ALL=C tr '\n' ' ')"
fi
session_start off HMD_ACCOUNT_SYNC=0
if wait_until 30 seen --arg c "$OFF" 'any(.registrations[]; .code == $c)' && seen --arg c "$OFF" 'all(.registrations[] | select(.code == $c); .account == false)'; then
  uc_ok "L8 HMD_ACCOUNT_SYNC=0: today's code window, registered with the token, no roster"
else
  uc_bad "L8 HMD_ACCOUNT_SYNC=0 did not keep the plain code window" "$(jq -c '.registrations' "$SEEN")"
fi
session_end off
if seen '.grant_requests == 0'; then uc_ok "L8 neither asked the relay for a grant"; else uc_bad "L8 a grant was asked for while switched off" "$(jq -c '.grant_requests' "$SEEN")"; fi

# ── L7. a relay with no account sync ────────────────────────────────────────────────────────────────────────────────────────────────────────────────
phone set '{"account_mode":"old"}'
session_start legacy
if wait_until 30 seen --arg c "$LEGACY" 'any(.registrations[]; .code == $c)' && seen --arg c "$LEGACY" 'all(.registrations[] | select(.code == $c); .account == false and .token_ok == true)'; then
  uc_ok "L7 an old relay gets one code registration, with the token, as before"
else
  uc_bad "L7 an old relay did not get a plain code registration" "$(jq -c '.registrations' "$SEEN")"
fi
status_of legacy
uc_has "L7 hmd app status says why account sync is off" "$UC_OUT" '^account sync: off \(relay has no account sync\)$'
hmd_in legacy app disconnect --repo "$(repo_dir legacy)" --forget-local
phone set '{"account_mode":"on"}'

# ── L1. the signed-in phone finds the session ───────────────────────────────────────────────────────────────────────────────────────────────────────
session_start shop
if wait_until 40 lists_open p1 "$SHOP"; then uc_ok "L1 the phone signed into the same GitHub account lists the repo's session, with no code typed"; else must "L1 the phone lists no session" "$(head -c 600 "$PHONE_RES" 2>/dev/null)"; fi
if join p1 "$SHOP" "Pixel 9 one" && wait_until 30 paired shop 1; then uc_ok "L1 the phone claims it, connects and is paired"; else must "L1 the phone did not pair" "$(head -c 400 "$PHONE_RES")"; fi
status_of shop
uc_has "L1 hmd app status lists it, named as it was claimed, with its account" "$UC_OUT" '^  device: Pixel 9 one  id [^ ]+  @octocat  '
uc_has "L1 …and says account sync is on" "$UC_OUT" '^account sync: on \(@octocat\)$'
INBOX="$(repo_dir shop)/.heimdall/ui/inbox.jsonl"
if wait_until 20 wait_text "$INBOX" 'Pixel 9 one'; then uc_ok "L1 the Claude session is told a phone paired"; else uc_bad "L1 no notice for the session" "$(head -c 300 "$INBOX" 2>/dev/null)"; fi
if seen --arg a "$SHOP" 'all(.registrations[] | select(.code == $a and .account); .keys == ["code","hmd_commit","laptop_grant","roster"])'; then uc_ok "L1 the account registrations carry the grant and roster, never the token"; else uc_bad "L1 a roster registration carried something else" "$(jq -c '.registrations' "$SEEN")"; fi

# ── L2. a second phone ──────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
if wait_until 30 lists_open p2 "$SHOP"; then uc_ok "L2 the window opens the next session of the repo beside the first phone"; else must "L2 no session is offered after the first phone took one" "$(head -c 400 "$PHONE_RES")"; fi
if join p2 "$SHOP" "Pixel 9 two" && wait_until 30 paired shop 2; then uc_ok "L2 a second phone of the account joins"; else must "L2 the second phone did not join" "$(head -c 400 "$PHONE_RES")"; fi

# ── L3. others stay out ─────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
if phone list '{"phone":"mallory"}' && jq -e '.sessions == []' "$PHONE_RES" >/dev/null 2>&1; then uc_ok "L3 a phone of another GitHub account sees no session"; else uc_bad "L3 another account sees sessions" "$(head -c 300 "$PHONE_RES")"; fi

# ── L4. removed means out, until connect ────────────────────────────────────────────────────────────────────────────────────────────────────────────
hmd_in shop app disconnect --repo "$(repo_dir shop)" --device "Pixel 9 two"
uc_rc "L4 disconnect --device removes one phone" 0
wait_until 30 paired shop 1 || must "L4 the removed phone is still paired" "$(head -c 300 "$UC_OUT" 2>/dev/null)"
l4_sid="" l4_ok=false l4_n=60
while [ "$l4_n" -gt 0 ]; do
  if lists_open p1 "$SHOP"; then
    l4_sid="$(jq -r --arg c "$SHOP" '.sessions[] | select(.code == $c and .state == "open") | .session_id' "$PHONE_RES" 2>/dev/null | head -n 1)"
    if lists_nothing_open p2 "$SHOP"; then
      if join p2 "$SHOP" "Pixel 9 two"; then
        must "L4 the removed phone came back" "$(head -c 300 "$PHONE_RES")"
      fi
      # Re-read p1 on the same session_id so a window replacement between p1 and p2 cannot make a broken denylist look excluded.
      if [ -n "$l4_sid" ] && lists_open p1 "$SHOP" && jq -e --arg id "$l4_sid" 'any(.sessions[]; .session_id == $id and .state == "open")' "$PHONE_RES" >/dev/null 2>&1 && paired shop 1; then
        l4_ok=true
        break
      fi
    elif jq -e --arg c "$SHOP" 'any(.sessions[]; .code == $c and .state == "open")' "$PHONE_RES" >/dev/null 2>&1; then
      must "L4 the removed phone is still offered the session" "$(head -c 300 "$PHONE_RES")"
    fi
  fi
  sleep 0.5
  l4_n=$((l4_n - 1))
done
if [ "$l4_ok" = true ]; then
  uc_ok "L4 the removed phone is offered no session, another phone still is"
  uc_ok "L4 …and cannot claim one"
else
  must "L4 no open session stayed up to check the removed phone" "$(head -c 300 "$PHONE_RES" 2>/dev/null)"
fi
phone mark
MARK="$(jq -r '.mark' "$PHONE_RES")"
hmd_in shop app connect --bg --relay "$RELAY" --repo "$(repo_dir shop)" --port 0
uc_rc "L4 hmd app connect (clears the refusals, pairs by QR)" 0
if wait_until 40 lists_open p2 "$SHOP" && join p2 "$SHOP" "Pixel 9 two" && wait_until 30 paired shop 2; then uc_ok "L4 after connect the phone is accepted again"; else uc_bad "L4 connect did not let the phone back in" "$(head -c 300 "$PHONE_RES")"; fi
if wait_until 30 qr_joins "$MARK" && wait_until 30 paired shop 3; then uc_ok "(setup) a third phone pairs by QR through connect"; else uc_bad "(setup) the QR phone did not pair" "$(head -c 300 "$PHONE_RES") $(head -c 300 "$UC_OUT" | LC_ALL=C tr '\n' ' ')"; fi

# ── L5. signed out ──────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
rm -f "$TOKEN_FILE"
if wait_until 30 no_grant; then uc_ok "L5 signed out: the grant is dropped"; else uc_bad "L5 the grant survives a sign-out" "$(grant_files)"; fi
status_of shop
uc_has "L5 …status says why account sync is off" "$UC_OUT" '^account sync: off \(gh signed out\)$'
uc_has "L5 …every phone stays paired" "$UC_OUT" '^devices: 3 paired'
if wait_until 30 lists_nothing_open p1; then uc_ok "L5 …and nothing is offered"; else uc_bad "L5 sessions are still offered with gh signed out" "$(head -c 300 "$PHONE_RES")"; fi
printf '%s\n' "$TOKEN1" > "$TOKEN_FILE"
if wait_until 40 lists_open p1 "$SHOP"; then uc_ok "L5 signing in brings the roster back with no restart"; else uc_bad "L5 nothing is offered after signing in" "$(head -c 400 "$PHONE_RES")"; fi

# ── L6. the account changes ─────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
phone set "{\"expect_token\":\"$TOKEN2\",\"gh_id\":2,\"gh_login\":\"hubot\"}"
printf '%s\n' "$TOKEN2" > "$TOKEN_FILE"
if wait_until 40 only_qr shop; then uc_ok "L6 the phones paired under the old account are revoked, the QR one is not"; else uc_bad "L6 the old account's phones are not the ones revoked" "$(head -c 500 "$UC_OUT" | LC_ALL=C tr '\n' ' ')"; fi
if wait_until 30 grant_of 2; then uc_ok "L6 the relay is asked for a grant of the new account"; else uc_bad "L6 no grant of the new account" "$(grant_files)"; fi
status_of shop
uc_has "L6 …and status names it" "$UC_OUT" '^account sync: on \(@hubot\)$'
hmd_in shop app disconnect --repo "$(repo_dir shop)" --forget-local

# ── the end: nothing left, nothing leaked ───────────────────────────────────────────────────────────────────────────────────────────────────────────
ps -axww -o command= > "$UC_ROOT/ps.out" 2>/dev/null
if [ -s "$UC_ROOT/ps.out" ] && ! grep -qF -e "$TOKEN1" -e "$TOKEN2" "$UC_ROOT/ps.out"; then uc_ok "no gh token is on any command line"; else uc_bad "a gh token is on a command line (or ps listed nothing)"; fi
if wait_until 30 none_of_mine_running; then uc_ok "no supervisor or relay client of this journey is left running"; else uc_bad "a process is left running" "$(ps -axww -o command= | grep -F "$UC_TREE/bin/heimdall-" | head -3 | cut -c1-200)"; fi
uc_run "$UC_HOME" "$HH" -- git status --porcelain --untracked-files=all -- app continue handoff
if [ "$UC_RC" -eq 0 ] && [ ! -s "$UC_OUT" ] && [ -n "$(find "$HH/app" -type f 2>/dev/null | head -n 1)" ]; then
  uc_ok "what hmd kept in its installed clone is not a local change to it: hmd update is not blocked by these records"
else
  uc_bad "records in the installed clone read as local changes (or none were kept)" "$(head -c 300 "$UC_OUT" | LC_ALL=C tr '\n' ' ')"
fi
LEAKS="$(grep -rlF -e "$TOKEN1" -e "$TOKEN2" "$UC_HOME" "$HH" "$UC_WORK" "$UC_TMP" 2>/dev/null | head -3 | LC_ALL=C tr '\n' ' ')"
if [ -z "$LEAKS" ]; then uc_ok "no gh token is in any file under HOME, hmd's home, the repos or the temp dir"; else uc_bad "a gh token was written to a file" "$LEAKS"; fi
if ! grep -lq FIXTUREgrant "$REAL_HOME/.heimdall/app/account"/* 2>/dev/null; then uc_ok "the real ~/.heimdall holds no grant of this journey"; else uc_bad "a grant of this journey reached the real ~/.heimdall"; fi
if [ ! -s "$UC_CLAUDE_LOG" ]; then uc_ok "no model session was started"; else uc_bad "a claude session was started" "$(head -c 200 "$UC_CLAUDE_LOG")"; fi
if [ ! -s "$UC_SECURITY_LOG" ]; then uc_ok "the keychain was never asked"; else uc_bad "the keychain was asked" "$(head -c 200 "$UC_SECURITY_LOG")"; fi

uc_finish
