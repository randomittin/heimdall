#!/usr/bin/env bash
#
# headroom-failsafe.test.sh — acceptance for FAIL-SAFE routing through the local
# Headroom proxy (bin/lib/hmd-headroom-chain.sh).
#
# THE INCIDENT THIS PINS (2026-10-06). The proxy on 127.0.0.1:8787 exited on a signal
# and nothing brought it back for 16m27s. Every live Claude session and subagent had
# ANTHROPIC_BASE_URL pinned to it at launch, so every request died with ECONNREFUSED.
# Two code facts made it worse, and both are asserted here:
#   · a launch from inside such a session inherited the dead ANTHROPIC_BASE_URL — the
#     chain said "not routing" and the tool launched straight into the dead port anyway;
#   · the chain could block ~5s on a listener that accepts but never answers, and then
#     start a SECOND proxy on top of it.
#
# THE CONTRACT. Routing never points a session at a port that is not answering:
#   probe (<=1s)  ->  dead? try the existing start path  ->  still down? DIRECT, with a
#   one-line stderr warning, and the inherited ANTHROPIC_BASE_URL dropped iff it is OUR
#   loopback proxy URL (an operator's own URL is never touched).
#
# HERMETIC. Every proxy here is a stdlib http.server on an ephemeral 2xxxx port. The
# real proxy on :8787 is never contacted, signalled or restarted. `launchctl` is ALWAYS
# the recorder in this file (LAUNCHCTL=...), and HOME is a throwaway, so no case can
# reach the real launchd domain.
#
# Sections:
#   1  dead port -> the start path runs once, proxy detached into its OWN process group
#   2  start path fails -> declines, one stderr warning, bounded wait
#   3  inherited dead ANTHROPIC_BASE_URL is dropped (and said so, in ONE line)
#   4  an operator's own ANTHROPIC_BASE_URL is never dropped
#   5  hung listener -> declines inside ~1s, does NOT start a second proxy on top of it
#   6  healthy proxy -> reused untouched (no start, no warning)
#   7  hmd_headroom_port_state: dead / silent / answering, each inside its budget
#   8  a stranger that answers HTTP is refused, and no proxy is started over it
#   9  opted-in launchd supervision: the chain asks launchd, never spawns beside it
#  10  launchd is unreachable from a synthetic HOME unless launchctl is shimmed
#  11  hmd_headroom_drop_if_dead (the shim re-entry arm's cheap check)

# Every case below runs in its OWN ( ) subshell on purpose, so the env it exports
# (FAKE_HEADROOM_MODE, ANTHROPIC_BASE_URL, ...) never leaks into the next case; the
# parent then reads those names back from files, never from its own scope.
# shellcheck disable=SC2030,SC2031
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
CHAIN="$ROOT/bin/lib/hmd-headroom-chain.sh"

command -v python3 >/dev/null 2>&1 || { echo "error: python3 is required" >&2; exit 2; }
command -v curl    >/dev/null 2>&1 || { echo "error: curl is required" >&2; exit 2; }
command -v jq      >/dev/null 2>&1 || { echo "error: jq is required" >&2; exit 2; }
command -v perl    >/dev/null 2>&1 || { echo "error: perl is required" >&2; exit 2; }

PASS=0; FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; [ $# -gt 1 ] && printf '       %s\n' "$2"; FAIL=$((FAIL+1)); return 0; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/headroom-failsafe.XXXXXX")"
PIDS="$TMP/pids"; : > "$PIDS"
cleanup() {
  local p f
  while read -r p; do [ -n "$p" ] && kill "$p" >/dev/null 2>&1; done < "$PIDS"
  for f in "$TMP"/home-*/.heimdall/headroom/proxy.pid; do
    [ -s "$f" ] && kill "$(cat "$f")" >/dev/null 2>&1
  done
  rm -rf "$TMP"
  return 0
}
trap cleanup EXIT

now()  { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
secs() { awk -v a="$1" -v b="$2" 'BEGIN{printf "%.2f", b-a}'; }
lt()   { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a<b)}'; }
lines(){ [ -s "$1" ] && wc -l < "$1" | tr -d ' ' || echo 0; }

# ── fixtures ────────────────────────────────────────────────────────────────────────
SERVER_PY="$TMP/fake_http_server.py"
cat > "$SERVER_PY" <<'PYEOF'
import os, sys, json
from http.server import BaseHTTPRequestHandler, HTTPServer

port = int(sys.argv[1])
service = os.environ.get("FAKE_SERVICE", "headroom-proxy")


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        return None

    def do_GET(self):
        body = json.dumps(
            {
                "service": service,
                "checks": {"upstream": {"url": "https://api.anthropic.com"}},
                "config": {"pid": os.getpid()},
            }
        ).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


HTTPServer(("127.0.0.1", port), Handler).serve_forever()
PYEOF

BLACKHOLE_PY="$TMP/blackhole.py"
cat > "$BLACKHOLE_PY" <<'PYEOF'
import socket, sys, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1])))
s.listen(1)
time.sleep(120)
PYEOF

# A fake `headroom` CLI. Every launch appends one line to $FAKE_START_LOG (so "how many
# times was a proxy started, and from where" is a count, not a guess) including the
# process group it ran in. FAKE_HEADROOM_MODE=die models a proxy that exits at once.
FAKE_BIN="$TMP/fake-headroom"
cat > "$FAKE_BIN" <<EOSH
#!/usr/bin/env bash
case "\${1:-}" in
  proxy)
    port=""; prev=""
    for a in "\$@"; do [ "\$prev" = "--port" ] && port="\$a"; prev="\$a"; done
    printf 'start port=%s pgid=%s\n' "\$port" "\$(ps -o pgid= -p \$\$ | tr -d ' ')" >> "\${FAKE_START_LOG:?}"
    [ "\${FAKE_HEADROOM_MODE:-}" = die ] && exit 3
    exec python3 "$SERVER_PY" "\$port" "\$@"
    ;;
  --version) echo "headroom, version FAKE" ;;
  *) exit 2 ;;
esac
EOSH
chmod +x "$FAKE_BIN"

# launchctl RECORDER, standing in for launchd. `bootstrap`/`kickstart` really start the
# fake proxy (as launchd would) and log it to $LC_SPAWN_LOG, so "launchd started it" and
# "the chain spawned it itself" are two different counters. `print` answers from a flag
# file; FAKE_LAUNCHCTL_MODE=fail makes every verb refuse.
LC_SHIM="$TMP/launchctl-recorder"
cat > "$LC_SHIM" <<EOSH
#!/usr/bin/env bash
echo "\$*" >> "\${LC_CALLS:?}"
[ "\${FAKE_LAUNCHCTL_MODE:-}" = fail ] && exit 1
spawn() {
  FAKE_START_LOG="\${LC_SPAWN_LOG:?}" nohup "$FAKE_BIN" proxy --host 127.0.0.1 --port "\${HEADROOM_PORT:?}" --lossless >/dev/null 2>&1 &
  echo \$! >> "$PIDS"
}
case "\$1" in
  print)     [ -f "\${LC_LOADED:?}" ]; exit \$? ;;
  bootstrap) : > "\${LC_LOADED:?}"; spawn ;;
  kickstart) spawn ;;
  bootout)   rm -f "\${LC_LOADED:?}" ;;
esac
exit 0
EOSH
chmod +x "$LC_SHIM"

MODSTATE="$TMP/modstate"; mkdir -p "$MODSTATE/headroom"; printf '{}\n' > "$MODSTATE/headroom/receipt.json"

# setup_env <tag> <port> — the per-case environment, run INSIDE each case's subshell.
setup_env() {
  export HMD_HEADROOM_BIN="$FAKE_BIN" HMD_MODULES_STATE="$MODSTATE"
  export HOME="$TMP/home-$1"; mkdir -p "$HOME"
  export HEIMDALL_HOME="$HOME/.heimdall" HEADROOM_PORT="$2"
  export FAKE_START_LOG="$TMP/start-$1.log" LC_CALLS="$TMP/lc-$1.calls" LC_SPAWN_LOG="$TMP/lcspawn-$1.log"
  export LC_LOADED="$TMP/lc-$1.loaded"
  export HMD_HEADROOM_READY_POLLS=8
  # ALWAYS the recorder + a throwaway LaunchAgents dir: no case can reach real launchd.
  export LAUNCHCTL="$LC_SHIM" HEIMDALL_LAUNCH_AGENTS_DIR="$TMP/la-$1"
  unset ANTHROPIC_BASE_URL HMD_HEADROOM_DISABLE HMD_MODULE_OPTOUT HEADROOM_LOSSLESS FAKE_HEADROOM_MODE FAKE_LAUNCHCTL_MODE
  : > "$FAKE_START_LOG"; : > "$LC_CALLS"; : > "$LC_SPAWN_LOG"
}

BASE=$((20000 + ($$ % 4000) * 2))
NEXT=0
# Sets $P. NOT a command substitution: a $(...) call would increment NEXT in a subshell and
# hand every case the same port, which makes the cases interfere with one another.
nextport() { NEXT=$((NEXT+1)); P=$((BASE + NEXT)); }

serve() { # serve <port> [extra args...] — a live fake proxy, tracked for cleanup
  local port="$1"; shift
  python3 "$SERVER_PY" "$port" "$@" >/dev/null 2>&1 &
  echo $! >> "$PIDS"
  local i=0
  while [ "$i" -lt 40 ]; do curl -s -o /dev/null --max-time 1 "http://127.0.0.1:$port/livez" && return 0; sleep 0.1; i=$((i+1)); done
  return 1
}
listening() { # listening <port> — poll (<=6s) until something LISTENs there; python start-up time varies
  local i=0
  while [ "$i" -lt 60 ]; do lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1 && return 0; sleep 0.1; i=$((i+1)); done
  return 1
}
blackhole() { # blackhole <port> — accepts into the backlog, never answers
  python3 "$BLACKHOLE_PY" "$1" >/dev/null 2>&1 &
  echo $! >> "$PIDS"
  listening "$1"
}

echo
echo "0 — the chain parses"
if bash -n "$CHAIN"; then ok "bin/lib/hmd-headroom-chain.sh parses (bash -n)"; else bad "syntax error in the chain lib"; fi

# ══════════════════════════════════════════════════════════════════════════════════════
echo
echo "1 — dead port -> the start path runs ONCE and the proxy is detached into its own process group"
nextport; OUT="$TMP/out1"; ERR="$TMP/err1"
(
  # shellcheck source=../bin/lib/hmd-headroom-chain.sh disable=SC1091
  . "$CHAIN"; setup_env c1 "$P"
  hmd_headroom_chain "$TMP" 2>"$ERR"; rc=$?
  printf 'rc=%s\nbase=%s\ndown=%s\nwarned=%s\n' "$rc" "$HMD_HEADROOM_BASE_URL" "${HMD_HEADROOM_DOWN:-}" "${HMD_HEADROOM_WARNED:-}" > "$OUT"
)
if grep -q '^rc=0$' "$OUT"; then ok "1a chain returns 0 when it can bring the proxy up"; else bad "1a chain did not route after a start" "$(cat "$OUT" "$ERR" 2>/dev/null)"; fi
if grep -q "^base=http://127.0.0.1:$P\$" "$OUT"; then ok "1b base URL points at the proxy it started"; else bad "1b wrong base URL" "$(cat "$OUT")"; fi
if [ "$(lines "$TMP/start-c1.log")" = 1 ]; then ok "1c the start path ran exactly once"; else bad "1c start count != 1" "$(cat "$TMP/start-c1.log")"; fi
if [ ! -s "$ERR" ]; then ok "1d no warning on a successful start"; else bad "1d unexpected stderr on success" "$(cat "$ERR")"; fi
if [ ! -s "$TMP/lc-c1.calls" ]; then ok "1e launchctl untouched when supervision was never opted into"; else bad "1e launchctl was called without opt-in" "$(cat "$TMP/lc-c1.calls")"; fi
PG="$(sed -n 's/.*pgid=\([0-9]*\).*/\1/p' "$TMP/start-c1.log" | head -1)"
MYPG="$(ps -o pgid= -p $$ | tr -d ' ')"
PIDREC="$(cat "$TMP/home-c1/.heimdall/headroom/proxy.pid" 2>/dev/null)"
if [ -n "$PG" ] && [ "$PG" != "$MYPG" ] && [ "$PG" = "$PIDREC" ]; then
  ok "1f the proxy leads its OWN process group (a terminal's ^C/SIGHUP to the launching session cannot reach it)"
else
  bad "1f the proxy shares the launching session's process group" "proxy pgid=$PG launcher pgid=$MYPG proxy.pid=$PIDREC"
fi

# ══════════════════════════════════════════════════════════════════════════════════════
echo
echo "2 — start path fails -> decline, ONE stderr warning, bounded wait, never a dead URL"
nextport; OUT="$TMP/out2"; ERR="$TMP/err2"
T0=$(now)
(
  # shellcheck source=../bin/lib/hmd-headroom-chain.sh disable=SC1091
  . "$CHAIN"; setup_env c2 "$P"; export FAKE_HEADROOM_MODE=die
  hmd_headroom_chain "$TMP" 2>"$ERR"; rc=$?
  printf 'rc=%s\nbase=%s\ndown=%s\nwarned=%s\nurl=%s\nwhy=%s\n' "$rc" "$HMD_HEADROOM_BASE_URL" "${HMD_HEADROOM_DOWN:-}" "${HMD_HEADROOM_WARNED:-}" "${ANTHROPIC_BASE_URL:-unset}" "$HMD_HEADROOM_WHY" > "$OUT"
)
EL=$(secs "$T0" "$(now)")
if grep -q '^rc=1$' "$OUT"; then ok "2a chain declines when the proxy never comes up"; else bad "2a chain did not decline" "$(cat "$OUT")"; fi
if grep -q '^base=$' "$OUT"; then ok "2b no base URL is offered"; else bad "2b a base URL was offered for a dead proxy" "$(cat "$OUT")"; fi
if grep -q '^url=unset$' "$OUT"; then ok "2c ANTHROPIC_BASE_URL stays unset (direct)"; else bad "2c ANTHROPIC_BASE_URL was set" "$(cat "$OUT")"; fi
if [ "$(lines "$TMP/start-c2.log")" = 1 ]; then ok "2d the restart was attempted exactly once"; else bad "2d restart attempts != 1" "$(cat "$TMP/start-c2.log")"; fi
if grep -q '^down=1$' "$OUT" && grep -q '^warned=1$' "$OUT"; then ok "2e HMD_HEADROOM_DOWN / HMD_HEADROOM_WARNED are set"; else bad "2e down/warned flags not set" "$(cat "$OUT")"; fi
if [ "$(lines "$ERR")" = 1 ] && grep -q "headroom not routing" "$ERR" && grep -q "running direct" "$ERR"; then
  ok "2f exactly ONE stderr line: 'headroom not routing ... running direct'"
else
  bad "2f expected a single 'headroom not routing ... running direct' stderr line" "$(cat "$ERR")"
fi
if lt "$EL" 6; then ok "2g the wait is bounded (${EL}s with 8 readiness polls)"; else bad "2g wait not bounded: ${EL}s"; fi

# ══════════════════════════════════════════════════════════════════════════════════════
echo
echo "3 — an inherited ANTHROPIC_BASE_URL that is OUR dead proxy is dropped, in one line"
nextport; OUT="$TMP/out3"; ERR="$TMP/err3"
(
  # shellcheck source=../bin/lib/hmd-headroom-chain.sh disable=SC1091
  . "$CHAIN"; setup_env c3 "$P"; export FAKE_HEADROOM_MODE=die
  export ANTHROPIC_BASE_URL="http://127.0.0.1:$P"
  hmd_headroom_chain "$TMP" 2>"$ERR"; rc=$?
  printf 'rc=%s\nurl=%s\n' "$rc" "${ANTHROPIC_BASE_URL:-unset}" > "$OUT"
)
if grep -q '^url=unset$' "$OUT"; then ok "3a the stale URL is unset: the tool launches DIRECT"; else bad "3a a dead ANTHROPIC_BASE_URL survived the decline" "$(cat "$OUT")"; fi
if [ "$(lines "$ERR")" = 1 ] && grep -q "dropped the inherited ANTHROPIC_BASE_URL" "$ERR"; then
  ok "3b one stderr line says the inherited URL was dropped"
else
  bad "3b expected one 'dropped the inherited ANTHROPIC_BASE_URL' line" "$(cat "$ERR")"
fi

# ══════════════════════════════════════════════════════════════════════════════════════
echo
echo "4 — an operator's OWN ANTHROPIC_BASE_URL is never dropped"
nextport; OUT="$TMP/out4"; ERR="$TMP/err4"
(
  # shellcheck source=../bin/lib/hmd-headroom-chain.sh disable=SC1091
  . "$CHAIN"; setup_env c4 "$P"; export FAKE_HEADROOM_MODE=die
  export ANTHROPIC_BASE_URL="https://example.invalid"
  hmd_headroom_chain "$TMP" 2>"$ERR"; rc=$?
  printf 'rc=%s\nurl=%s\n' "$rc" "${ANTHROPIC_BASE_URL:-unset}" > "$OUT"
)
if grep -q '^url=https://example.invalid$' "$OUT"; then ok "4a the operator's URL is untouched"; else bad "4a the operator's ANTHROPIC_BASE_URL was clobbered" "$(cat "$OUT")"; fi
if ! grep -q "dropped" "$ERR"; then ok "4b nothing claims a drop that did not happen"; else bad "4b warning claims a drop" "$(cat "$ERR")"; fi

# ══════════════════════════════════════════════════════════════════════════════════════
echo
echo "5 — a hung listener (accepts, never answers) declines inside ~1s and is NOT built over"
nextport; OUT="$TMP/out5"; ERR="$TMP/err5"
blackhole "$P"
T0=$(now)
(
  # shellcheck source=../bin/lib/hmd-headroom-chain.sh disable=SC1091
  . "$CHAIN"; setup_env c5 "$P"
  hmd_headroom_chain "$TMP" 2>"$ERR"; rc=$?
  printf 'rc=%s\ndown=%s\nwhy=%s\n' "$rc" "${HMD_HEADROOM_DOWN:-}" "$HMD_HEADROOM_WHY" > "$OUT"
)
EL=$(secs "$T0" "$(now)")
if grep -q '^rc=1$' "$OUT"; then ok "5a chain declines"; else bad "5a chain did not decline" "$(cat "$OUT")"; fi
if lt "$EL" 2.5; then ok "5b the launch is never held by a hung listener (${EL}s < 2.5s)"; else bad "5b a hung listener blocked the launch for ${EL}s"; fi
if grep -q '^why=.*did not answer' "$OUT"; then ok "5c the reason names the hung listener"; else bad "5c reason does not say the listener is not answering" "$(cat "$OUT")"; fi
if [ "$(lines "$TMP/start-c5.log")" = 0 ]; then ok "5d no second proxy was started on top of it"; else bad "5d a proxy was started over a live listener" "$(cat "$TMP/start-c5.log")"; fi
if [ "$(lines "$ERR")" = 1 ] && grep -q "headroom not routing" "$ERR"; then ok "5e one stderr warning"; else bad "5e expected one stderr warning" "$(cat "$ERR")"; fi

# ══════════════════════════════════════════════════════════════════════════════════════
echo
echo "6 — a healthy proxy is reused untouched (no start, no warning)"
nextport; OUT="$TMP/out6"; ERR="$TMP/err6"
serve "$P" --lossless
(
  # shellcheck source=../bin/lib/hmd-headroom-chain.sh disable=SC1091
  . "$CHAIN"; setup_env c6 "$P"
  hmd_headroom_chain "$TMP" 2>"$ERR"; rc=$?
  printf 'rc=%s\nbase=%s\nwhy=%s\n' "$rc" "$HMD_HEADROOM_BASE_URL" "$HMD_HEADROOM_WHY" > "$OUT"
)
if grep -q '^rc=0$' "$OUT" && grep -q "^base=http://127.0.0.1:$P\$" "$OUT"; then ok "6a a live proxy is routed into"; else bad "6a live proxy not reused" "$(cat "$OUT" "$ERR")"; fi
if [ "$(lines "$TMP/start-c6.log")" = 0 ] && [ ! -s "$ERR" ]; then ok "6b nothing started, nothing warned"; else bad "6b reuse started something or warned" "$(cat "$TMP/start-c6.log" "$ERR" 2>/dev/null)"; fi

# ══════════════════════════════════════════════════════════════════════════════════════
echo
echo "7 — hmd_headroom_port_state: dead / silent / answering, each inside its budget"
nextport; PD=$P; nextport; PS=$P; nextport; PA=$P
blackhole "$PS"; serve "$PA" --lossless
(
  # shellcheck source=../bin/lib/hmd-headroom-chain.sh disable=SC1091
  . "$CHAIN"
  t0=$(now); d="$(hmd_headroom_port_state "$PD")"; td=$(secs "$t0" "$(now)")
  t0=$(now); s="$(hmd_headroom_port_state "$PS")"; ts=$(secs "$t0" "$(now)")
  a="$(hmd_headroom_port_state "$PA")"
  printf 'd=%s td=%s s=%s ts=%s a=%s\n' "$d" "$td" "$s" "$ts" "$a"
) > "$TMP/out7" 2>&1
read -r line < "$TMP/out7"
d="$(printf '%s' "$line" | sed -n 's/.*d=\([a-z]*\) .*/\1/p')"; td="$(printf '%s' "$line" | sed -n 's/.*td=\([0-9.]*\) .*/\1/p')"
s="$(printf '%s' "$line" | sed -n 's/.* s=\([a-z]*\) .*/\1/p')"; ts="$(printf '%s' "$line" | sed -n 's/.*ts=\([0-9.]*\) .*/\1/p')"
a="$(printf '%s' "$line" | sed -n 's/.* a=\([a-z]*\)$/\1/p')"
if [ "$d" = dead ] && lt "${td:-9}" 0.8; then ok "7a refused connection -> dead, instantly (${td}s)"; else bad "7a dead port misread" "$line"; fi
if [ "$s" = silent ] && lt "${ts:-9}" 1.6; then ok "7b accepts-but-silent -> silent, within the 1s budget (${ts}s)"; else bad "7b hung listener misread or slow" "$line"; fi
if [ "$a" = answering ]; then ok "7c a live listener -> answering"; else bad "7c live proxy misread" "$line"; fi

# ══════════════════════════════════════════════════════════════════════════════════════
echo
echo "8 — a stranger that answers HTTP is refused, and no proxy is started over it"
nextport; OUT="$TMP/out8"; ERR="$TMP/err8"
FAKE_SERVICE=not-headroom serve "$P"
(
  # shellcheck source=../bin/lib/hmd-headroom-chain.sh disable=SC1091
  . "$CHAIN"; setup_env c8 "$P"
  hmd_headroom_chain "$TMP" 2>"$ERR"; rc=$?
  printf 'rc=%s\nwhy=%s\n' "$rc" "$HMD_HEADROOM_WHY" > "$OUT"
)
if grep -q '^rc=1$' "$OUT" && grep -q 'not a Headroom proxy' "$OUT"; then ok "8a refused, reason says it is not a Headroom proxy"; else bad "8a stranger not refused" "$(cat "$OUT")"; fi
if [ "$(lines "$TMP/start-c8.log")" = 0 ]; then ok "8b nothing started over the stranger"; else bad "8b started a proxy over a stranger" "$(cat "$TMP/start-c8.log")"; fi
STRANGER_PID="$(tail -1 "$PIDS")"
if grep -q "held by pid $STRANGER_PID" "$OUT"; then ok "8c the refusal NAMES the port holder (pid $STRANGER_PID) — an owner mismatch is reported, not guessed"; else bad "8c refusal does not name the port holder" "$(cat "$OUT") (expected pid $STRANGER_PID)"; fi

# ══════════════════════════════════════════════════════════════════════════════════════
echo
echo "9 — opted-in launchd supervision: the chain asks launchd and never spawns beside it"
LABEL9="dev.runheimdall.headroom.test"
UIDN="$(id -u)"

# 9a: plist present, agent not loaded -> bootstrap (which starts it), no direct spawn
nextport; OUT="$TMP/out9a"; ERR="$TMP/err9a"
(
  # shellcheck source=../bin/lib/hmd-headroom-chain.sh disable=SC1091
  . "$CHAIN"; setup_env c9a "$P"; export HMD_HEADROOM_SUPERVISOR_LABEL="$LABEL9"
  mkdir -p "$HEIMDALL_LAUNCH_AGENTS_DIR"; : > "$HEIMDALL_LAUNCH_AGENTS_DIR/$LABEL9.plist"
  hmd_headroom_chain "$TMP" 2>"$ERR"; rc=$?
  printf 'rc=%s\nwhy=%s\nsupervised=%s\n' "$rc" "$HMD_HEADROOM_WHY" "$(hmd_headroom_supervised && echo yes || echo no)" > "$OUT"
)
if grep -q '^rc=0$' "$OUT"; then ok "9a chain routes once launchd has started the proxy"; else bad "9a supervised start failed" "$(cat "$OUT" "$ERR" "$TMP/lc-c9a.calls" 2>/dev/null)"; fi
if grep -q "^bootstrap gui/$UIDN $TMP/la-c9a/$LABEL9.plist\$" "$TMP/lc-c9a.calls"; then ok "9b not loaded -> launchctl bootstrap gui/<uid> <plist>"; else bad "9b no bootstrap recorded" "$(cat "$TMP/lc-c9a.calls")"; fi
if [ "$(lines "$TMP/start-c9a.log")" = 0 ] && [ "$(lines "$TMP/lcspawn-c9a.log")" = 1 ]; then ok "9c exactly one proxy, started by launchd — the chain did NOT also spawn one"; else bad "9c double start or no start" "chain-spawns=$(lines "$TMP/start-c9a.log") launchd-spawns=$(lines "$TMP/lcspawn-c9a.log")"; fi
if grep -q '^why=.*launchd' "$OUT"; then ok "9d the reason says launchd started it"; else bad "9d reason does not mention launchd" "$(cat "$OUT")"; fi
if grep -q '^supervised=yes$' "$OUT"; then ok "9e hmd_headroom_supervised follows the plist (the opt-in marker)"; else bad "9e supervised not detected" "$(cat "$OUT")"; fi

# 9f: already loaded -> kickstart only, never a second bootstrap
nextport; OUT="$TMP/out9f"; ERR="$TMP/err9f"
(
  # shellcheck source=../bin/lib/hmd-headroom-chain.sh disable=SC1091
  . "$CHAIN"; setup_env c9f "$P"; export HMD_HEADROOM_SUPERVISOR_LABEL="$LABEL9"
  mkdir -p "$HEIMDALL_LAUNCH_AGENTS_DIR"; : > "$HEIMDALL_LAUNCH_AGENTS_DIR/$LABEL9.plist"; : > "$LC_LOADED"
  hmd_headroom_chain "$TMP" 2>"$ERR"; rc=$?
  printf 'rc=%s\n' "$rc" > "$OUT"
)
if grep -q "^kickstart gui/$UIDN/$LABEL9\$" "$TMP/lc-c9f.calls" && ! grep -q '^bootstrap' "$TMP/lc-c9f.calls"; then ok "9f loaded -> launchctl kickstart gui/<uid>/<label>, no re-bootstrap"; else bad "9f wrong verb for a loaded agent" "$(cat "$TMP/lc-c9f.calls")"; fi

# 9g: launchctl refuses -> fall back to the direct spawn, still fail-safe
nextport; OUT="$TMP/out9g"; ERR="$TMP/err9g"
(
  # shellcheck source=../bin/lib/hmd-headroom-chain.sh disable=SC1091
  . "$CHAIN"; setup_env c9g "$P"; export HMD_HEADROOM_SUPERVISOR_LABEL="$LABEL9" FAKE_LAUNCHCTL_MODE=fail
  mkdir -p "$HEIMDALL_LAUNCH_AGENTS_DIR"; : > "$HEIMDALL_LAUNCH_AGENTS_DIR/$LABEL9.plist"
  hmd_headroom_chain "$TMP" 2>"$ERR"; rc=$?
  printf 'rc=%s\n' "$rc" > "$OUT"
)
if grep -q '^rc=0$' "$OUT" && [ "$(lines "$TMP/start-c9g.log")" = 1 ]; then ok "9g launchctl failing -> the direct spawn still brings the proxy up (exactly once)"; else bad "9g no fallback when launchd refuses" "$(cat "$OUT" "$ERR" "$TMP/start-c9g.log" 2>/dev/null)"; fi

# ══════════════════════════════════════════════════════════════════════════════════════
echo
echo "10 — a synthetic HOME can never reach the REAL launchd, even with a plist present"
nextport; OUT="$TMP/out10"; ERR="$TMP/err10"
mkdir -p "$TMP/pathshim"
cat > "$TMP/pathshim/launchctl" <<EOSH
#!/usr/bin/env bash
echo "\$*" >> "$TMP/real-launchctl.calls"
exit 0
EOSH
chmod +x "$TMP/pathshim/launchctl"; : > "$TMP/real-launchctl.calls"
(
  # shellcheck source=../bin/lib/hmd-headroom-chain.sh disable=SC1091
  . "$CHAIN"; setup_env c10 "$P"; export HMD_HEADROOM_SUPERVISOR_LABEL="$LABEL9"
  unset LAUNCHCTL                      # the plain `launchctl` on PATH — i.e. the REAL one on a real machine
  export PATH="$TMP/pathshim:$PATH"
  mkdir -p "$HEIMDALL_LAUNCH_AGENTS_DIR"; : > "$HEIMDALL_LAUNCH_AGENTS_DIR/$LABEL9.plist"
  hmd_headroom_kick; krc=$?
  hmd_headroom_chain "$TMP" 2>"$ERR"; rc=$?
  printf 'krc=%s\nrc=%s\n' "$krc" "$rc" > "$OUT"
)
if grep -q '^krc=1$' "$OUT"; then ok "10a hmd_headroom_kick refuses (rc 1) when HOME is not the real passwd home"; else bad "10a kick did not refuse" "$(cat "$OUT")"; fi
if [ ! -s "$TMP/real-launchctl.calls" ]; then ok "10b the real launchctl was never invoked"; else bad "10b the real launchctl was invoked from a synthetic HOME" "$(cat "$TMP/real-launchctl.calls")"; fi
if grep -q '^rc=0$' "$OUT" && [ "$(lines "$TMP/start-c10.log")" = 1 ]; then ok "10c the chain falls back to the direct spawn instead"; else bad "10c no fallback" "$(cat "$OUT" "$ERR" 2>/dev/null)"; fi

# ══════════════════════════════════════════════════════════════════════════════════════
echo
echo "11 — hmd_headroom_drop_if_dead: the shim re-entry arm's cheap, start-nothing check"
nextport; PD=$P; nextport; PL=$P
serve "$PL" --lossless
OUT="$TMP/out11"
(
  # shellcheck source=../bin/lib/hmd-headroom-chain.sh disable=SC1091
  . "$CHAIN"; setup_env c11 "$PD"
  export ANTHROPIC_BASE_URL="http://127.0.0.1:$PD"
  hmd_headroom_drop_if_dead 2>"$TMP/err11a"; printf 'dead_url=%s\n' "${ANTHROPIC_BASE_URL:-unset}" > "$OUT"
  setup_env c11b "$PL"; export ANTHROPIC_BASE_URL="http://127.0.0.1:$PL"
  hmd_headroom_drop_if_dead 2>"$TMP/err11b"; printf 'live_url=%s\n' "${ANTHROPIC_BASE_URL:-unset}" >> "$OUT"
  setup_env c11c "$PD"; export ANTHROPIC_BASE_URL="https://example.invalid"
  hmd_headroom_drop_if_dead 2>"$TMP/err11c"; printf 'own_url=%s\n' "${ANTHROPIC_BASE_URL:-unset}" >> "$OUT"
)
if grep -q '^dead_url=unset$' "$OUT" && [ "$(lines "$TMP/err11a")" = 1 ]; then ok "11a dead proxy URL dropped, one stderr line"; else bad "11a dead URL not dropped" "$(cat "$OUT" "$TMP/err11a")"; fi
if grep -q "^live_url=http://127.0.0.1:$PL\$" "$OUT" && [ ! -s "$TMP/err11b" ]; then ok "11b live proxy URL left alone, silent"; else bad "11b live URL disturbed" "$(cat "$OUT" "$TMP/err11b")"; fi
if grep -q '^own_url=https://example.invalid$' "$OUT" && [ ! -s "$TMP/err11c" ]; then ok "11c operator URL left alone, silent"; else bad "11c operator URL disturbed" "$(cat "$OUT" "$TMP/err11c")"; fi
if [ "$(lines "$TMP/start-c11.log")" = 0 ]; then ok "11d it never starts anything"; else bad "11d the cheap check started a proxy"; fi

# ══════════════════════════════════════════════════════════════════════════════════════
echo
echo "12 — three launch classes, chain level: plain goes direct WITH a warning; judge and fallback FAIL LOUDLY (rc 3)"
for cls in plain judge required; do
  nextport; OUT="$TMP/out12$cls"; ERR="$TMP/err12$cls"
  (
    # shellcheck source=../bin/lib/hmd-headroom-chain.sh disable=SC1091
    . "$CHAIN"; setup_env "c12$cls" "$P"; export FAKE_HEADROOM_MODE=die
    export ANTHROPIC_BASE_URL="http://127.0.0.1:$P"
    case "$cls" in judge) export HMD_JUDGMENT=1 ;; required) export HMD_HEADROOM_REQUIRED=1 ;; esac
    hmd_headroom_chain "$TMP" 2>"$ERR"; rc=$?
    printf 'rc=%s\nurl=%s\n' "$rc" "${ANTHROPIC_BASE_URL:-unset}" > "$OUT"
  )
done
if grep -q '^rc=1$' "$TMP/out12plain" && grep -q '^url=unset$' "$TMP/out12plain" && grep -q "running direct" "$TMP/err12plain"; then
  ok "12a plain session: rc 1, stale URL dropped, 'running direct' warning — the ONLY class allowed to go direct"
else
  bad "12a plain session misbehaved" "$(cat "$TMP/out12plain" "$TMP/err12plain")"
fi
for cls in judge required; do
  if grep -q '^rc=3$' "$TMP/out12$cls" && grep -q "REFUSING to run direct" "$TMP/err12$cls" && ! grep -q "running direct" "$TMP/err12$cls" && [ "$(lines "$TMP/err12$cls")" = 1 ]; then
    ok "12b $cls launch: rc 3 and ONE loud stderr line 'REFUSING to run direct' — never a silent direct connection"
  else
    bad "12b $cls launch did not fail loudly" "$(cat "$TMP/out12$cls" "$TMP/err12$cls")"
  fi
  if grep -q "^url=http://127.0.0.1:" "$TMP/out12$cls"; then ok "12c $cls launch: the environment is left exactly as found (nothing silently rewritten)"; else bad "12c $cls launch rewrote the environment" "$(cat "$TMP/out12$cls")"; fi
done
# The guard only bites when the proxy is WANTED and DOWN. Healthy -> routed; not wanted -> direct is fine.
nextport; serve "$P" --lossless; OUT="$TMP/out12h"
# shellcheck source=../bin/lib/hmd-headroom-chain.sh disable=SC1091
( . "$CHAIN"; setup_env c12h "$P"; export HMD_JUDGMENT=1; hmd_headroom_chain "$TMP" 2>/dev/null; echo "rc=$?" > "$OUT" )
if grep -q '^rc=0$' "$OUT"; then ok "12d a judge launch with a HEALTHY proxy routes normally (the guard is not an over-block)"; else bad "12d judge + healthy proxy misrouted" "$(cat "$OUT")"; fi
nextport; OUT="$TMP/out12o"
# shellcheck source=../bin/lib/hmd-headroom-chain.sh disable=SC1091
( . "$CHAIN"; setup_env c12o "$P"; export HMD_JUDGMENT=1 HMD_HEADROOM_DISABLE=1; hmd_headroom_chain "$TMP" 2>"$TMP/err12o"; echo "rc=$?" > "$OUT" )
if grep -q '^rc=1$' "$OUT" && [ ! -s "$TMP/err12o" ]; then ok "12e judge + operator opted OUT of headroom: rc 1, silent — no proxy was wanted, so nothing 'failed'"; else bad "12e opted-out judge launch was blocked or noisy" "$(cat "$OUT" "$TMP/err12o")"; fi

# ══════════════════════════════════════════════════════════════════════════════════════
echo
echo "13 — launcher level (bin/heimdall-route): the same three classes, plus the OmniRoute fallback gateway"
mkdir -p "$TMP/route-bin"
cat > "$TMP/route-bin/heimdall-fallback" <<'EOSH'
#!/usr/bin/env bash
case "$*" in *base-url*) [ -n "${STUB_FALLBACK_URL:-}" ] && echo "$STUB_FALLBACK_URL" ;; esac
exit 0
EOSH
cat > "$TMP/route-bin/claude" <<'EOSH'
#!/usr/bin/env bash
echo "RAN url=${ANTHROPIC_BASE_URL:-unset}" >> "${ROUTE_TOOL_LOG:?}"
exit 0
EOSH
chmod +x "$TMP/route-bin/heimdall-fallback" "$TMP/route-bin/claude"
cp "$ROOT/bin/heimdall-route" "$TMP/route-bin/heimdall-route"; ln -s "$ROOT/bin/lib" "$TMP/route-bin/lib"   # it asks the heimdall-fallback beside it, no other

run_route() { # run_route <tag> <port> [VAR=val ...]  ->  $RROUTE_RC, $TMP/r-<tag>.{err,log}
  local tag="$1" port="$2"; shift 2
  : > "$TMP/r-$tag.log"
  ( cd "$TMP" && env -u ANTHROPIC_BASE_URL -u HMD_JUDGMENT -u HMD_HEADROOM_REQUIRED -u STUB_FALLBACK_URL \
      HOME="$TMP/home-r$tag" HEIMDALL_HOME="$TMP/home-r$tag/.heimdall" PATH="$TMP/route-bin:$PATH" \
      HMD_HEADROOM_BIN="$FAKE_BIN" HMD_MODULES_STATE="$MODSTATE" HEADROOM_PORT="$port" HMD_HEADROOM_READY_POLLS=4 \
      FAKE_START_LOG="$TMP/start-r$tag.log" ROUTE_TOOL_LOG="$TMP/r-$tag.log" \
      LAUNCHCTL="$LC_SHIM" HEIMDALL_LAUNCH_AGENTS_DIR="$TMP/la-r$tag" \
      LC_CALLS="$TMP/lc-r$tag.calls" LC_SPAWN_LOG="$TMP/lcs-r$tag.log" LC_LOADED="$TMP/lc-r$tag.loaded" \
      "$@" "$TMP/route-bin/heimdall-route" claude --version ) >"$TMP/r-$tag.out" 2>"$TMP/r-$tag.err"
  RROUTE_RC=$?
}

nextport; run_route plain "$P" FAKE_HEADROOM_MODE=die
if [ "$RROUTE_RC" = 0 ] && grep -q '^RAN url=unset$' "$TMP/r-plain.log" && grep -q "headroom not routing" "$TMP/r-plain.err"; then
  ok "13a plain session, proxy down: tool runs DIRECT (ABURL unset) with a warning on stderr"
else
  bad "13a plain-session fallback broke" "rc=$RROUTE_RC log=$(cat "$TMP/r-plain.log") err=$(cat "$TMP/r-plain.err")"
fi

nextport; run_route judge "$P" FAKE_HEADROOM_MODE=die HMD_JUDGMENT=1
if [ "$RROUTE_RC" = 3 ] && [ ! -s "$TMP/r-judge.log" ] && grep -q "REFUSING to run direct" "$TMP/r-judge.err"; then
  ok "13b judge (HMD_JUDGMENT=1), proxy down: exit 3, loud stderr, the tool NEVER ran"
else
  bad "13b judge launch did not fail loudly" "rc=$RROUTE_RC log=$(cat "$TMP/r-judge.log") err=$(cat "$TMP/r-judge.err")"
fi

nextport; run_route req "$P" FAKE_HEADROOM_MODE=die HMD_HEADROOM_REQUIRED=1
if [ "$RROUTE_RC" = 3 ] && [ ! -s "$TMP/r-req.log" ]; then
  ok "13c HMD_HEADROOM_REQUIRED=1, proxy down: exit 3, the tool NEVER ran"
else
  bad "13c required launch did not fail" "rc=$RROUTE_RC log=$(cat "$TMP/r-req.log") err=$(cat "$TMP/r-req.err")"
fi

nextport; DEADGW=$P; nextport
run_route gwdead "$P" STUB_FALLBACK_URL="http://127.0.0.1:$DEADGW"
if [ "$RROUTE_RC" = 3 ] && [ ! -s "$TMP/r-gwdead.log" ] && grep -q "REFUSING to launch" "$TMP/r-gwdead.err" && grep -q "never falls back to a direct connection" "$TMP/r-gwdead.err"; then
  ok "13d OmniRoute fallback gateway DOWN: exit 3, 'REFUSING to launch', the tool NEVER ran (no direct fallback)"
else
  bad "13d dead fallback gateway was launched into or fell back direct" "rc=$RROUTE_RC log=$(cat "$TMP/r-gwdead.log") err=$(cat "$TMP/r-gwdead.err")"
fi

nextport; GW=$P; serve "$GW" --lossless; nextport
run_route gwlive "$P" STUB_FALLBACK_URL="http://127.0.0.1:$GW"
if [ "$RROUTE_RC" = 0 ] && grep -q "^RAN url=http://127.0.0.1:$GW\$" "$TMP/r-gwlive.log"; then
  ok "13e fallback gateway ANSWERING: the launch proceeds routed to it (the guard is not an over-block)"
else
  bad "13e a live fallback gateway was refused" "rc=$RROUTE_RC log=$(cat "$TMP/r-gwlive.log") err=$(cat "$TMP/r-gwlive.err")"
fi

nextport; serve "$P" --lossless; run_route live "$P"
if [ "$RROUTE_RC" = 0 ] && grep -q "^RAN url=http://127.0.0.1:$P\$" "$TMP/r-live.log"; then
  ok "13f plain session, healthy proxy: still routed through it"
else
  bad "13f healthy-proxy routing regressed" "rc=$RROUTE_RC log=$(cat "$TMP/r-live.log") err=$(cat "$TMP/r-live.err")"
fi

echo
echo "headroom-failsafe: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
