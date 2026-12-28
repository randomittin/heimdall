#!/usr/bin/env bash
# hmd-local.test.sh — `hmd local` and `hmd via local` against a fake llama-server (the only fake: the model server).
# budget: 40 — three real bin/heimdall launches, a session driven through the gateway, and mutant copies for the safety checks.
#
# Proves: easy / hard-agree / hard-disagree; missing judge, fast or strong; server down; loopback-only base URL; tool routing, stickiness
# and the long-request fallback; streaming; token / Origin / Host refusals; the session environment; how other backends and hmd's
# judgment guards behave. Every safety check is also run against a copy with the check removed, and has to fail there.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
BIN="$REPO/bin"
# shellcheck source=lib/net-default-guard.sh
. "$REPO/test/lib/net-default-guard.sh"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$3] got [$2]"; fi; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "no [$3] in: ${2:0:400}" ;; esac; }
lacks() { case "$2" in *"$3"*) bad "$1" "unexpected [$3] in: ${2:0:400}" ;; *) ok "$1" ;; esac; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hmd-local-test.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
FAKE_PID=""
cleanup() { [ -n "$FAKE_PID" ] && kill "$FAKE_PID" 2>/dev/null && wait "$FAKE_PID" 2>/dev/null; rm -rf "$WORK" 2>/dev/null || true; }
trap cleanup EXIT

export HOME="$WORK/home" HEIMDALL_HOME="$WORK/hmd-home"
export HEIMDALL_NO_TEAM_AUTOSHARE=1 HEIMDALL_NO_INTRO=1 HEIMDALL_NO_UPDATE_CHECK=1 HMD_SUPERVISE=0 HMD_AUTO_RESTART=off HMD_HEADROOM_DISABLE=1
unset ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN ANTHROPIC_API_KEY ANTHROPIC_CUSTOM_HEADERS CLAUDE_CODE_OAUTH_TOKEN 2>/dev/null || true
unset HMD_LOCAL_SESSION_URL HMD_BACKEND HMD_EXEC_BACKEND HMD_JUDGMENT HMD_AGENT_TYPE HMD_CLAUDE_BIN HMD_SKIP_CREDS HMD_LAUNCHER_PID 2>/dev/null || true
unset HMD_RESUME_SESSION_ID HMD_RESTART_COUNT HMD_RESTARTED_FROM HMD_RELAUNCHED HEIMDALL_WRAP_LAUNCHED CLAUDECODE 2>/dev/null || true
mkdir -p "$HOME" "$HEIMDALL_HOME" "$WORK/stubbin" "$WORK/repo"
git -C "$WORK/repo" init -q

# ── the fake llama-server ────────────────────────────────────────────────────
cat > "$WORK/fake.py" <<'PY'
import json, os, re, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
work = sys.argv[1]
CTX = {"qwen": 65536, "muse": 32768, "decide": 8192}


def served():
    try:
        return open(os.path.join(work, "served")).read().split()
    except OSError:
        return list(CTX)


def ctx(model):
    """What /v1/models says; the file qwen-ctx changes it for qwen."""
    path = os.path.join(work, "qwen-ctx")
    return open(path).read().strip() if model == "qwen" and os.path.exists(path) else CTX[model]


def flags(model):
    """Further server flags for qwen, from the file qwen-args."""
    path = os.path.join(work, "qwen-args")
    return open(path).read().split() if model == "qwen" and os.path.exists(path) else []


def texts(body):
    out = []
    for message in body.get("messages", []):
        content = message.get("content")
        if isinstance(content, str):
            out.append(content)
        else:
            out.extend(block.get("text", "") for block in content if block.get("type") == "text")
    return "\n".join(out)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        """The test reads requests.jsonl instead."""
        return None

    def send(self, status, payload):
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.send(200, {"data": [{"id": m, "status": {"value": "unloaded", "args": ["llama-server", "--ctx-size", str(ctx(m))] + flags(m)}} for m in served()]})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])).decode())
        with open(os.path.join(work, "requests.jsonl"), "a") as log:
            log.write(json.dumps({"path": self.path, "model": body.get("model"), "headers": dict(self.headers), "body": body}) + "\n")
        if self.path == "/v1/systemone":
            key, state = next(iter(body["questions"])), body["state"]
            if ("NOBATCH_H" if key == "hard" else "NOBATCH_A") in state:
                return self.send(500, {"error": {"code": 500, "type": "server_error", "message": "input is too large to process. increase the physical batch size"}})
            if key == "hard":
                value = 0.97 if "HARD" in state else 0.02
            else:
                first, second = state.split("Answer B:")
                value = 0.9 if re.findall(r"answer=\d", first)[-1] == re.findall(r"answer=\d", second)[-1] else 0.05
            return self.send(200, {"answers": {key: {"type": "noul", "noul": value}}})
        if self.path == "/v1/messages/count_tokens":
            return self.send(200, {"input_tokens": 12})
        model, everything = body["model"], texts(body)
        if model not in served():
            return self.send(400, {"error": {"code": 400, "type": "invalid_request_error", "message": "model not found"}})
        if "REJECT_ALL" in everything or (model == "muse" and "REJECT_LONG" in everything):
            return self.send(400, {"error": {"code": 400, "type": "exceed_context_size_error", "message": "too big", "n_prompt_tokens": 40000, "n_ctx": CTX[model]}})
        if "<draft_1>" in everything:
            text = "arbitrated answer=2"
        else:
            text = "%s answer=%d" % (model, (2 if model == "muse" else 1) if "DISAGREE" in everything else 7)
        slow = "SLOW" in everything
        if body.get("stream") and "CUT_STREAM" in everything:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            self.wfile.write(b"5\r\nevent\r\n400\r\ncut")
            self.close_connection = True
            return None
        message = {"id": "msg_1", "type": "message", "role": "assistant", "model": model, "content": [{"type": "text", "text": text}],
                   "stop_reason": "end_turn", "stop_sequence": None, "usage": {"input_tokens": 5, "output_tokens": 3}}
        if not body.get("stream"):
            time.sleep(0.6 if slow else 0)
            return self.send(200, message)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True

        def emit(name, data):
            self.wfile.write(("event: %s\ndata: %s\n\n" % (name, json.dumps(data))).encode())
            self.wfile.flush()

        emit("message_start", {"type": "message_start", "message": dict(message, content=[])})
        emit("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}})
        emit("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text[:4]}})
        time.sleep(0.8 if slow else 0)
        emit("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text[4:]}})
        emit("content_block_stop", {"type": "content_block_stop", "index": 0})
        emit("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 3}})
        emit("message_stop", {"type": "message_stop"})


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
with open(os.path.join(work, "port.tmp"), "w") as handle:
    handle.write(str(server.server_address[1]))
os.rename(os.path.join(work, "port.tmp"), os.path.join(work, "port"))
server.serve_forever()
PY
python3 -I "$WORK/fake.py" "$WORK" & FAKE_PID=$!
for _ in $(seq 1 100); do [ -s "$WORK/port" ] && break; sleep 0.05; done
PORT="$(cat "$WORK/port" 2>/dev/null)"
[ -n "$PORT" ] || { echo "the fake server did not start" >&2; exit 1; }
# A port nothing listens on: bound and released just now.
DEAD="$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"

config() { printf '{"base_url": "%s"%s}\n' "${1:-http://127.0.0.1:$PORT}" "${2:+, $2}" > "$HEIMDALL_HOME/local.json"; }
reset_log() { : > "$WORK/requests.jsonl"; rm -f "$WORK/served"; }
models_called() { jq -r 'select(.path=="/v1/messages") | .model' "$WORK/requests.jsonl" | sort | tr '\n' ' '; }
judged() { jq -r 'select(.path=="/v1/systemone") | .body.questions | keys[0]' "$WORK/requests.jsonl" | tr '\n' ' '; }
ask() { OUT="$(cd "$WORK/repo" && "$BIN/heimdall-local" "$@" 2>"$WORK/err" </dev/null)"; RC=$?; ERR="$(cat "$WORK/err")"; }
config

echo "── ensemble ──"
reset_log; ask "what is two plus two"
expect "easy: answered by the fast model alone" "$OUT" "qwen answer=7"
expect "easy: one model called" "$(models_called)" "qwen "
reset_log; ask "HARD: prove it"
expect "hard, agreeing: the strong answer" "$OUT" "muse answer=7"
expect "hard, agreeing: both models, no third call" "$(models_called)" "muse qwen "
expect "hard, agreeing: judged hard then agreement" "$(judged)" "hard agree "
reset_log; ask "HARD DISAGREE: compute"
expect "hard, disagreeing: the arbitrated answer" "$OUT" "arbitrated answer=2"
ARB="$(jq -c 'select(.path=="/v1/messages" and (.body.messages[-1].content|tostring|contains("<draft_1>")))' "$WORK/requests.jsonl")"
expect "arbitration: on the strong model" "$(jq -r .model <<<"$ARB")" "muse"
expect "arbitration: at high effort" "$(jq -r .body.extra_params.chat_template_kwargs.reasoning_effort <<<"$ARB")" "high"
has "arbitration: sees both drafts" "$ARB" "qwen answer=1"
has "arbitration: sees both drafts (strong's own)" "$ARB" "muse answer=2"
reset_log; OUT="$(cd "$WORK/repo" && printf 'piped words\n' | "$BIN/heimdall-local" "look at this" 2>/dev/null)"
has "stdin: appended to the prompt" "$(jq -r 'select(.path=="/v1/messages") | .body.messages[0].content' "$WORK/requests.jsonl")" "piped words"
reset_log; ask "HARD $(head -c 150000 /dev/zero | tr '\0' x)"
expect "too long for the strong model: the fast one only" "$(models_called)" "qwen "
expect "judge text is trimmed to fit its context" "$(jq -r 'select(.path=="/v1/systemone") | .body.state | length <= 8100' "$WORK/requests.jsonl")" "true"

reset_log; ask "a quick one NOBATCH_H"
expect "difficulty check fails: treated as hard, both asked" "$RC/$OUT/$(models_called)" "0/muse answer=7/muse qwen "
has "difficulty check fails: hint names ubatch-size" "$ERR" "raise ubatch-size"
reset_log; ask "HARD NOBATCH_A"
expect "agreement check fails: treated as disagreeing, arbitrated" "$RC/$OUT" "0/arbitrated answer=2"
has "agreement check fails: hint names ubatch-size" "$ERR" "raise ubatch-size"

echo "── strategy, missing models, errors ──"
config "" '"strategy": "strong"'; reset_log; ask "HARD"
expect "strategy strong: strong only, not judged" "$(models_called)/$(judged)" "muse /"
config "" '"strategy": "route"'; reset_log; ask "HARD one"
expect "strategy route: judged, strong only" "$(models_called)/$(judged)" "muse /hard "
config "" '"strategy": "both"'; ask "x"; expect "an unknown strategy is refused" "$RC" "2"
config "" '"treshold": 0.9'; ask "x"; has "a misspelt key is refused" "$ERR" "unknown key"
config
reset_log; printf 'qwen muse\n' > "$WORK/served"; ask "HARD thing"
expect "no judge: the fast model answers" "$OUT/$(judged)" "qwen answer=7/"
has "no judge: said" "$ERR" "judge model 'decide' is not served"
STATUS="$("$BIN/heimdall-local" status 2>&1)"; SRC=$?
has "status: names the missing judge" "$STATUS" "decide  MISSING"
expect "status: still usable" "$SRC" "0"
reset_log; printf 'qwen decide\n' > "$WORK/served"; ask "HARD thing"
expect "no strong model: the fast one answers" "$OUT" "qwen answer=7"
has "no strong model: said" "$ERR" "strong model 'muse' is not served"
reset_log; printf 'muse decide\n' > "$WORK/served"; ask "easy thing"
expect "no fast model: the strong one answers" "$OUT" "muse answer=7"
has "no fast model: said" "$ERR" "fast model 'qwen' is not served"
reset_log
STATUS="$("$BIN/heimdall-local" status 2>&1)"
has "status: server, models and strategy" "$STATUS" "muse  served, context 32768"
has "status: strategy" "$STATUS" "strategy  ensemble"

config "http://127.0.0.1:$DEAD"; ask "hello"
expect "server down: fails" "$RC" "1"
has "server down: says so and that nothing left" "$ERR" "is not answering"
has "server down: no fallback" "$ERR" "Nothing was sent anywhere else"
STATUS="$("$BIN/heimdall-local" status 2>&1)"; SRC=$?
has "server down: status" "$STATUS" "DOWN"; expect "server down: status exit" "$SRC" "1"
for url in "http://192.0.2.1:8080" "http://0.0.0.0:$PORT" "https://127.0.0.1:$PORT" "http://127.0.0.1@192.0.2.1/"; do
  config "$url"; reset_log; ask "hello"
  expect "refused base_url $url" "$RC/$(wc -l < "$WORK/requests.jsonl" | tr -d ' ')" "2/0"
done
has "refusal says loopback only" "$ERR" "loopback only"
config

echo "── a session through the gateway ──"
cat > "$WORK/session.py" <<'PY'
import http.client, json, os, stat, sys, time
work = sys.argv[1]
base, token = os.environ["ANTHROPIC_BASE_URL"], os.environ["ANTHROPIC_AUTH_TOKEN"]
port = int(base.rsplit(":", 1)[1])


def check(name, good, detail=""):
    print("%s\t%s\t%s" % ("ok" if good else "bad", name, "" if good else str(detail)[:300]))


def upstream():
    with open(os.path.join(work, "requests.jsonl")) as handle:
        return [json.loads(line) for line in handle]


def clear():
    open(os.path.join(work, "requests.jsonl"), "w").close()


def call(body, path="/v1/messages?beta=true", headers=None, auth="bearer"):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
    sent = {"Content-Type": "application/json"}
    if auth == "bearer":
        sent["Authorization"] = "Bearer " + token
    elif auth == "key":
        sent["x-api-key"] = token
    elif auth:
        sent["Authorization"] = "Bearer " + auth
    sent.update(headers or {})
    connection.request("POST", path, json.dumps(body).encode(), sent)
    response = connection.getresponse()
    return response.status, response.read().decode()


def chat(text, tools=True, history=0, **extra):
    messages = [{"role": "user", "content": [{"type": "text", "text": "<system-reminder>injected</system-reminder>"}, {"type": "text", "text": text}]}]
    for turn in range(history):
        messages.append({"role": "assistant", "content": [{"type": "tool_use", "id": "t%d" % turn, "name": "Read", "input": {}}]})
        messages.append({"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t%d" % turn, "content": "done"}]})
    body = {"model": "claude-anything", "max_tokens": 64, "messages": messages}
    if tools:
        body["tools"] = [{"name": "Read", "input_schema": {"type": "object"}}]
    body.update(extra)
    return body


def answered(body):
    clear()
    status, raw = call(body)
    seen = upstream()
    return (status, [r["model"] for r in seen if r["path"] == "/v1/messages"], sum(r["path"] == "/v1/systemone" for r in seen), raw)


check("env: no API key or OAuth token reaches claude", not {"ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN"} & set(os.environ), sorted(os.environ))
SWITCHES = ["CLAUDE_CODE_USE_" + name for name in ("ANTHROPIC_AWS", "ANTHROPIC_GOOGLE_CLOUD", "MANTLE", "GATEWAY", "GATEWAY_AUTH")]
ENDPOINTS = ["ANTHROPIC_UNIX_SOCKET", "CLAUDE_CODE_API_BASE_URL"]
check("env: no other provider switch or endpoint reaches claude", not set(SWITCHES + ENDPOINTS) & set(os.environ), sorted(os.environ))
check("env: base url is a loopback gateway, marked", base.startswith("http://127.0.0.1:") and os.environ.get("HMD_LOCAL_SESSION_URL") == base, base)
check("env: loopback bypasses proxies, headroom off", "127.0.0.1" in os.environ.get("NO_PROXY", "") and os.environ.get("HMD_HEADROOM_DISABLE") == "1")
settings = sys.argv[sys.argv.index("--settings") + 1]
values = json.load(open(settings))["env"]
check("settings: override the routing variables", values["ANTHROPIC_BASE_URL"] == base and values["ANTHROPIC_AUTH_TOKEN"] == token
      and values["ANTHROPIC_API_KEY"] == "" and values["CLAUDE_CODE_USE_BEDROCK"] == "0", values)
check("session: nested launches are handed the same settings file", os.environ.get("HMD_LOCAL_SESSION_SETTINGS") == settings == values.get("HMD_LOCAL_SESSION_SETTINGS"), values)
check("settings: other providers switched off, other endpoints blank", [values.get(n) for n in SWITCHES + ENDPOINTS] == ["0"] * 5 + [""] * 2, values)
check("settings: readable by the owner only", stat.S_IMODE(os.stat(settings).st_mode) == 0o600 and stat.S_IMODE(os.stat(os.path.dirname(settings)).st_mode) == 0o700)
open(os.path.join(work, "settings-path"), "w").write(settings)
open(os.path.join(work, "gateway-port"), "w").write(str(port))

clear()
refused = [call(chat("x"), auth=None)[0], call(chat("x"), auth="not-the-token")[0], call(chat("x"), headers={"Origin": "http://evil.example"})[0],
           call(chat("x"), headers={"Origin": "null"})[0], call(chat("x"), headers={"Host": "evil.example:%d" % port})[0]]
check("refused: no token, bad token, foreign Origin, null Origin, foreign Host", refused == [401, 401, 403, 403, 403], refused)
check("refused requests never reach a model", upstream() == [], upstream())
accepted = [call(chat("x"), headers={"Origin": "http://localhost:%d" % port})[0], call(chat("x"), auth="key")[0]]
check("accepted: own Origin, x-api-key token", accepted == [200, 200], accepted)

status, models, judged, raw = answered(chat("HARD refactor the parser"))
check("tools: a hard task goes to the strong model alone", (status, models, judged) == (200, ["muse"], 1), (status, models, judged, raw))
state = [r for r in upstream() if r["path"] == "/v1/systemone"][0]["body"]["state"]
check("tools: the judge sees the task, not the harness reminders", "refactor the parser" in state and "injected" not in state, state)
status, models, judged, raw = answered(chat("HARD refactor the parser", history=1))
check("tools: the next turn stays on it, unjudged", (models, judged) == (["muse"], 0), (models, judged))
status, models, judged, raw = answered(chat("rename one file"))
check("tools: an easy conversation goes to the fast model", models == ["qwen"], models)
status, models, judged, raw = answered(chat("HARD refactor the parser", history=2))
check("tools: the first conversation is still pinned", (models, judged) == (["muse"], 0), (models, judged))
status, models, judged, raw = answered(chat("HARD refactor the parser", tools=False, history=2))
check("a toolless follow-up of that conversation reuses its model", (models, judged) == (["muse"], 0), (models, judged))

status, models, judged, raw = answered(chat("a quick task NOBATCH_H"))
check("tools: a failed difficulty check means the strong model, not an error", (status, models) == (200, ["muse"]), (status, models, raw))

answered(chat("effort", output_config={"effort": "max"}))
check("effort: a value the templates reject is dropped", "output_config" not in upstream()[-1]["body"], upstream()[-1]["body"])
answered(chat("effort two", output_config={"effort": "low"}))
check("effort: low is kept", upstream()[-1]["body"].get("output_config") == {"effort": "low"}, upstream()[-1]["body"])

status, models, judged, raw = answered(chat("HARD REJECT_LONG migration"))
check("overflow: the strong model refuses, the fast one answers", (status, models) == (200, ["muse", "qwen"]), (status, models, raw))
status, models, judged, raw = answered(chat("HARD REJECT_LONG migration", history=1))
check("overflow: the conversation stays on the fast model", models == ["qwen"], models)
status, models, judged, raw = answered(chat("HARD REJECT_ALL"))
check("overflow everywhere: claude's own wording", status == 400 and "prompt is too long: 40000 tokens > 65536 maximum" in raw, (status, raw))

clear()
connection = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
started = time.time()
connection.request("POST", "/v1/messages", json.dumps(chat("SLOW stream", stream=True)).encode(), {"Authorization": "Bearer " + token})
response = connection.getresponse()
received, first = b"", None
while True:
    chunk = response.read1(65536)
    if not chunk:
        break
    received += chunk
    if first is None and b"text_delta" in received:
        first = time.time() - started
total = time.time() - started
check("streaming: the first words arrive before the model has finished", first is not None and total - first > 0.5, (first, total))
check("streaming: the whole event stream is passed through", b"message_stop" in received and response.getheader("Content-Type") == "text/event-stream", received)

status, raw = call(chat("CUT_STREAM", stream=True))
check("streaming: a model server that dies mid-answer is reported in the stream", status == 200 and "event: error" in raw and "stopped mid-answer" in raw, (status, raw))

status, raw = call({"model": "x", "messages": [{"role": "user", "content": "x"}]}, path="/v1/messages/count_tokens")
check("count_tokens is answered", (status, json.loads(raw).get("input_tokens")) == (200, 12), (status, raw))
sys.exit(7)
PY
reset_log
ANTHROPIC_API_KEY=sk-real-key CLAUDE_CODE_OAUTH_TOKEN=oauth-real CLAUDE_CODE_USE_ANTHROPIC_AWS=1 CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD=1 \
  CLAUDE_CODE_USE_MANTLE=1 CLAUDE_CODE_USE_GATEWAY=1 CLAUDE_CODE_USE_GATEWAY_AUTH=1 ANTHROPIC_UNIX_SOCKET="$WORK/no.sock" \
  CLAUDE_CODE_API_BASE_URL=http://192.0.2.1 "$BIN/heimdall-local" run -- python3 -I "$WORK/session.py" "$WORK" > "$WORK/session.out" 2> "$WORK/session.err"
expect "session: claude's exit status is passed on" "$?" "7"
has "session: the ubatch-size hint is said once claude has exited" "$(cat "$WORK/session.err")" "raise ubatch-size"
while IFS="$(printf '\t')" read -r verdict name detail; do
  case "$verdict" in ok) ok "$name" ;; *) bad "$name" "$detail" ;; esac
done < "$WORK/session.out"
[ -s "$WORK/session.out" ] || bad "session: the client ran" "$(cat "$WORK/session.err")"
expect "session: the settings file is removed afterwards" "$([ -e "$(cat "$WORK/settings-path" 2>/dev/null || echo /)" ] && echo kept || echo removed)" "removed"
if curl -s -m 2 "http://127.0.0.1:$(cat "$WORK/gateway-port" 2>/dev/null || echo "$DEAD")/" >/dev/null 2>&1; then bad "session: the gateway stops with claude"; else ok "session: the gateway stops with claude"; fi
# shellcheck disable=SC2016  # expanded by the child
window() { CLAUDE_CODE_AUTO_COMPACT_WINDOW="${1:-}" "$BIN/heimdall-local" run -- sh -c 'echo "$CLAUDE_CODE_AUTO_COMPACT_WINDOW $(jq -r .env.CLAUDE_CODE_AUTO_COMPACT_WINDOW "$2")"' x 2> "$WORK/window.err"; }
expect "compaction: a context too small for a window sets none" "$(window)" " null"
has "compaction: and says so" "$(cat "$WORK/window.err")" "'qwen' holds 65536 tokens; below 131072"
echo 131072 > "$WORK/qwen-ctx"
expect "compaction: claude compacts before the local model is full, whatever the user set" "$(window 900000)" "100000 100000"
lacks "compaction: nothing to warn about then" "$(cat "$WORK/window.err")" "holds"
echo 262144 > "$WORK/qwen-ctx"; echo "--parallel 2" > "$WORK/qwen-args"
expect "compaction: each parallel slot holds its share of the context" "$(window)" "100000 100000"
echo "--parallel=2 --kv-unified" > "$WORK/qwen-args"
expect "compaction: a unified KV buffer is not split" "$(window)" "231072 231072"
echo "-np 4" > "$WORK/qwen-args"
expect "compaction: a slot too small for a window sets none" "$(window)" " null"
has "compaction: and names the slot's share" "$(cat "$WORK/window.err")" "'qwen' holds 65536 tokens"
: > "$WORK/qwen-ctx"; rm -f "$WORK/qwen-args"
expect "compaction: an unknown context sets none" "$(window)" " null"
has "compaction: and says it cannot be set" "$(cat "$WORK/window.err")" "compaction cannot be set"
rm -f "$WORK/qwen-ctx"
"$BIN/heimdall-local" run -- sh -c 'echo ready > "$0"; exec sleep 30' "$WORK/ready" >/dev/null 2>&1 & RUNNER=$!
for _ in $(seq 1 100); do [ -s "$WORK/ready" ] && break; sleep 0.05; done
kill -TERM "$RUNNER" 2>/dev/null; wait "$RUNNER"; expect "session: SIGTERM is passed to claude" "$?" "143"
config "http://127.0.0.1:$DEAD"
"$BIN/heimdall-local" run -- sh -c 'touch "$0"' "$WORK/started" >/dev/null 2>&1
expect "server down: claude is not started" "$?/$([ -e "$WORK/started" ] && echo started || echo not)" "1/not"
config

echo "── the launcher ──"
cat > "$WORK/stub_call.py" <<'PY'
import json, os, urllib.request
request = urllib.request.Request(os.environ["ANTHROPIC_BASE_URL"] + "/v1/messages", data=json.dumps({"model": "m", "max_tokens": 8,
    "tools": [{"name": "Read", "input_schema": {"type": "object"}}], "messages": [{"role": "user", "content": "from the stub"}]}).encode(),
    headers={"Authorization": "Bearer " + os.environ["ANTHROPIC_AUTH_TOKEN"], "Content-Type": "application/json"})
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
print("answer: " + json.load(opener.open(request, timeout=20))["content"][0]["text"])
PY
cat > "$WORK/stubbin/claude" <<STUB
#!/usr/bin/env bash
case "\${1:-}" in plugins|plugin|mcp) exit 0 ;; --version|-v) echo "2.1.0 (stub)"; exit 0 ;; esac
{ printf 'argv:'; printf ' %s' "\$@"; printf '\n'; echo "base=\${ANTHROPIC_BASE_URL:-}"; echo "exec=\${HMD_EXEC_BACKEND:-}"; } >> "$WORK/stub.log"
python3 -I "$WORK/stub_call.py" >> "$WORK/stub.log" 2>&1
printf '{"type":"result","result":"stub-ok","usage":{"input_tokens":1,"output_tokens":1}}\n'
STUB
chmod +x "$WORK/stubbin/claude"
launch() { : > "$WORK/stub.log"; LOUT="$(cd "$WORK/repo" && PATH="$WORK/stubbin:$PATH" "$BIN/heimdall" "$@" 2>&1 </dev/null)"; LRC=$?; LOG="$(cat "$WORK/stub.log")"; }

launch via local --no-goal "do the task"
has "via local: claude runs against the gateway" "$LOG" "base=http://127.0.0.1:"
has "via local: its model calls are answered locally" "$LOG" "answer: qwen answer=7"
has "via local: with the settings override" "$LOG" "--settings"
has "via local: headless work stays claude" "$LOG" "exec=claude-code"
launch via local "do the task"
has "via local: goal mode is off and says why" "$LOUT" "Goal mode is off"
lacks "via local: no /goal prompt" "$LOG" "/goal"
launch -b local
has "interactive: claude behind the gateway" "$LOG" "base=http://127.0.0.1:"
has "interactive: heimdall agent, no print flag" "$LOG" "--agent heimdall"
lacks "interactive: not a one-shot" "$LOG" " -p "
launch local status; has "hmd local status goes through the launcher" "$LOUT" "strategy  ensemble"
launch local "what is it"; has "hmd local answers through the launcher" "$LOUT" "qwen answer=7"
launch backend select local; has "local can be saved as the backend" "$LOUT" "AI backend set: local"
launch backend show; has "and reads back" "$LOUT" "saved=local"
launch backend select claude-code; has "claude-code can be selected again" "$LOUT" "AI backend set: claude-code"
has "local is offered by the selector" "$(cd "$WORK/repo" && PATH="$WORK/stubbin:$PATH" "$BIN/heimdall-ai-select" list)" "[local]"

mkdir -p "$WORK/partial"; cp -R "$BIN" "$WORK/partial/bin"; rm "$WORK/partial/bin/lib/hmd-local-launch.sh"
partial() { : > "$WORK/stub.log"; (cd "$WORK/repo" && PATH="$WORK/stubbin:$PATH" "$WORK/partial/bin/heimdall" "$@" >/dev/null 2>&1 </dev/null); PRC=$?; }
partial via claude-code --no-goal "do the task"
has "a tree without the local library still launches claude-code" "$(cat "$WORK/stub.log")" "argv:"
partial via local --no-goal "do the task"
expect "and launches nothing at all for local" "$([ "$PRC" -ne 0 ] && echo failed)/$(wc -c < "$WORK/stub.log" | tr -d ' ')" "failed/0"

echo "── other backends and hmd's guards ──"
predicates="$(cd "$WORK/repo" && HEIMDALL_LIB_ONLY=1 bash -c 'source "$0" >/dev/null 2>&1
  for b in claude-code agy cursor-cli codex grok local; do HMD_BACKEND=$b; printf "%s:%s%s " "$b" "$(_hmd_is_external_backend && echo E || echo n)" "$(_hmd_is_local_backend && echo L || echo n)"; done' "$BIN/heimdall")"
expect "only the CLI backends are external; only local is local" "$predicates" "claude-code:nn agy:En cursor-cli:En codex:En grok:En local:nL "
creds() { ANTHROPIC_BASE_URL=http://x ANTHROPIC_AUTH_TOKEN=t HMD_LOCAL_SESSION_URL="${3:-}" bash -c '. "$1"; hmd_skip_creds_env "$2" "$3"; printf %s "${ANTHROPIC_BASE_URL:-gone}"' _ "${LIBGUARD:-$BIN/lib/hmd-harness-guards.sh}" "$1" "$2"; }
expect "skip-creds: another backend still drops the Anthropic route" "$(creds agy 0)" "gone"
expect "skip-creds: claude-code still keeps it" "$(creds claude-code 0)" "http://x"
expect "skip-creds: claude-code --skip-creds still drops it" "$(creds claude-code 1)" "gone"
expect "local keeps its gateway" "$(creds local 0)" "http://x"
expect "inside a local session every backend keeps it" "$(creds claude-code 1 http://127.0.0.1:1)" "http://x"

cat > "$WORK/stubbin/route-probe" <<'STUB'
#!/usr/bin/env bash
printf 'base=%s\n' "${ANTHROPIC_BASE_URL:-}"
STUB
chmod +x "$WORK/stubbin/route-probe"
MARK=http://127.0.0.1:4
expect "hmd route: a local session keeps its gateway" "$(cd "$WORK/repo" && PATH="$WORK/stubbin:$PATH" HMD_LOCAL_SESSION_URL=$MARK "$BIN/heimdall-route" route-probe 2>/dev/null)" "base=$MARK"
expect "hmd route --url agrees" "$(HMD_LOCAL_SESSION_URL=$MARK "$BIN/heimdall-route" --url)" "$MARK"
OUT="$(cd "$WORK/repo" && PATH="$WORK/stubbin:$PATH" HMD_LOCAL_SESSION_URL=http://192.0.2.1 "$BIN/heimdall-route" route-probe 2>&1)"
expect "hmd route: a non-loopback marker launches nothing" "$?/$(grep -c '^base=' <<<"$OUT")" "3/0"

# A claude that only records its arguments: no gateway to call, nothing to send.
mkdir -p "$WORK/argbin"; printf '#!/usr/bin/env bash\necho "argv: $*" >> "%s"\n' "$WORK/stub.log" > "$WORK/argbin/claude"; chmod +x "$WORK/argbin/claude"
SETTINGS="$WORK/session-settings.json"; echo '{}' > "$SETTINGS"
route_claude() { : > "$WORK/stub.log"; (cd "$WORK/repo" && PATH="$WORK/argbin:$PATH" "${ROUTE_BIN:-$BIN/heimdall-route}" claude "$@" >/dev/null 2>"$WORK/err"); RRC=$?; RLOG="$(cat "$WORK/stub.log")"; }
HMD_LOCAL_SESSION_URL=$MARK HMD_LOCAL_SESSION_SETTINGS="$SETTINGS" route_claude -p x -- tail
expect "hmd route: claude in a local session gets the session's settings, before --" "$RLOG" "argv: -p x --settings $SETTINGS -- tail"
HMD_LOCAL_SESSION_URL=$MARK HMD_LOCAL_SESSION_SETTINGS="$SETTINGS" route_claude -p x
expect "hmd route: and last without --" "$RLOG" "argv: -p x --settings $SETTINGS"
HMD_LOCAL_SESSION_URL=$MARK HMD_LOCAL_SESSION_SETTINGS="$WORK/gone.json" route_claude -p x
expect "hmd route: a missing settings file launches nothing" "$RRC/$RLOG" "3/"
HMD_BACKEND=local route_claude -p x
expect "hmd route: on the local backend claude starts only inside a session" "$RRC/$RLOG" "3/"

judge() { : > "$WORK/stub.log"; HMD_JUDGMENT=1 PATH="$WORK/stubbin:$PATH" "${ROUTE_SHIM:-$BIN/lib/hmd-route-claude}" -p "review" >/dev/null 2>"$WORK/err"; JRC=$?; }
HMD_LOCAL_SESSION_URL=$MARK judge
expect "judgment in a local session: refused, claude not run" "$JRC/$(wc -c < "$WORK/stub.log" | tr -d ' ')" "3/0"
has "and says why" "$(cat "$WORK/err")" "never to local models"
HMD_BACKEND=local judge
expect "judgment on the local backend: refused outside a session too" "$JRC/$(wc -c < "$WORK/stub.log" | tr -d ' ')" "3/0"
mkdir -p "$WORK/nobin/lib"; cp "$BIN/lib/hmd-route-claude" "$BIN/lib/hmd-adjudication-set.sh" "$BIN/lib/hmd-gate-endpoint.sh" "$WORK/nobin/lib/"
: > "$WORK/stub.log"; HMD_LOCAL_SESSION_URL=$MARK PATH="$WORK/argbin:/usr/bin:/bin" "$WORK/nobin/lib/hmd-route-claude" -p x >/dev/null 2>&1
expect "no routing binary in a local session: claude is not launched unrouted" "$?/$(wc -c < "$WORK/stub.log" | tr -d ' ')" "3/0"
printf '#!/usr/bin/env bash\necho "base=${ANTHROPIC_BASE_URL:-}" >> "%s"\n' "$WORK/stub.log" > "$WORK/pin-claude"; mkdir -p "$WORK/pinbin"; mv "$WORK/pin-claude" "$WORK/pinbin/claude"; chmod +x "$WORK/pinbin/claude"
: > "$WORK/stub.log"; HMD_JUDGMENT=1 PATH="$WORK/pinbin:$PATH" "$BIN/lib/hmd-route-claude" -p x >/dev/null 2>&1
expect "judgment elsewhere is pinned to Anthropic as before" "$(cat "$WORK/stub.log")" "base=https://api.anthropic.com"
spawn() { OUT="$(cd "$WORK/repo" && printf '{"tool_name":"Agent","tool_input":{"subagent_type":"hmd:reviewer","prompt":"review the diff"}}' | "$BIN/heimdall-precheck-agent" 2>&1)"; SRC=$?; }
ANTHROPIC_BASE_URL=$MARK spawn
expect "a reviewer subagent in a local session is refused by the existing guard" "$SRC/$(grep -c 'adjudication deny' <<<"$OUT" | head -1 | awk '{print ($1>0)}')" "2/1"
spawn; lacks "and not refused when nothing is rerouted" "$OUT" "adjudication deny"
FIX="$(HEIMDALL_FIX_WITH_CLAUDE=1 HMD_LOCAL_SESSION_URL=$MARK python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import issue_loop; print(issue_loop._run_claude_fix({}, {}, None)["reason"])' "$BIN/lib" 2>&1)"
expect "the issue loop starts no cloud fix child from a local session" "$FIX" "local-session"

echo "── commands that would start a model of their own ──"
# A copy of bin whose targets only record that they were reached: nothing real can start, with or without the guard.
mkdir -p "$WORK/gtree"; cp -R "$BIN" "$WORK/gtree/bin"; GBIN="$WORK/gtree/bin"
for tool in heimdall-drain heimdall-queue rr heimdall-connect heimdall-caveman-eval heimdall-route heimdall-wrap heimdall-agy-sidecar heimdall-app heimdall-dash heimdall-ui; do
  printf '#!/usr/bin/env bash\necho "ran %s $*" >> "%s"\n' "$tool" "$WORK/ran.log" > "$GBIN/$tool"; chmod +x "$GBIN/$tool"
done
guarded() { : > "$WORK/ran.log"; GOUT="$(cd "$WORK/repo" && PATH="$WORK/stubbin:$PATH" "${GHMD:-$GBIN/heimdall}" "$@" 2>&1 </dev/null)"; GRC=$?; RAN="$(cat "$WORK/ran.log")"; }
for args in "queue drain" "rr fix-it" "rr connect" "connect" "caveman-eval refresh" "route claude" "wrap codex" "agy-sidecar daemon" "app connect" "dash run" "ui"; do
  # shellcheck disable=SC2086  # split on purpose
  guarded via local $args
  expect "local backend refuses: hmd $args" "$GRC/${RAN:-nothing}" "3/nothing"
  has "and names it, with the way to run it: hmd $args" "$GOUT" "hmd via claude-code ${args%% *}"
done
for args in "queue list" "queue drain --help" "rr status" "connect --status" "caveman-eval report" "route --url" "wrap claude" "app status" "dash ls"; do
  # shellcheck disable=SC2086  # split on purpose
  guarded via local $args
  has "local backend still runs: hmd $args" "$RAN" "ran "
done
guarded backend select local; guarded queue drain
expect "a saved local backend refuses the same way" "$GRC/${RAN:-nothing}" "3/nothing"
guarded backend select claude-code
HMD_LOCAL_SESSION_URL=$MARK guarded via claude-code queue drain
expect "inside a local session another backend does not open the door" "$GRC/${RAN:-nothing}" "3/nothing"
has "and it says to run it outside the session" "$GOUT" "outside this local session"
HMD_LOCAL_SESSION_URL=$MARK guarded route claude
has "inside a local session hmd route claude still runs (it gets the session settings)" "$RAN" "ran heimdall-route claude"
HMD_LOCAL_SESSION_URL=$MARK launch via claude-code --no-goal "do the task"
has "inside a local session a claude-code launch still goes behind a gateway" "$LOG" "--settings"
has "and is answered locally" "$LOG" "answer: qwen answer=7"

(cd "$WORK/repo" && "$BIN/heimdall-queue" add "a queued task" >/dev/null 2>&1)
drain() { rm -f "$WORK/drained"; (cd "$WORK/repo" && HEIMDALL_WATCH_FORK="touch $WORK/drained #" HEIMDALL_WATCH_VERDICT_CMD='echo PROVEN' "${DRAIN:-$BIN/heimdall-drain}" >/dev/null 2>&1); DRC="$?/$([ -e "$WORK/drained" ] && echo ran || echo not)"; }
HMD_BACKEND=local drain; expect "the drainer itself refuses on the local backend and runs no task" "$DRC" "3/not"
HMD_LOCAL_SESSION_URL=$MARK drain; expect "and inside a local session" "$DRC" "3/not"

echo "── safety checks fail when the check is removed ──"
sed 's/^\( *\)hmd_local_guard "\$@"$/\1true/' "$BIN/heimdall" > "$GBIN/heimdall-open"; chmod +x "$GBIN/heimdall-open"
GHMD="$GBIN/heimdall-open" guarded via local queue drain
has "central guard: goes red without the call" "$RAN" "ran heimdall-drain"
cat > "$WORK/checks.py" <<'PY'
import http.client, json, os, subprocess, sys
lib, work, port, dead, name = sys.argv[1:6]
sys.path.insert(0, lib)


def run_cli(url, *words):
    home = os.path.join(work, "mut-home")
    os.makedirs(home, exist_ok=True)
    with open(os.path.join(home, "local.json"), "w") as handle:
        json.dump({"base_url": url}, handle)
    env = dict(os.environ, HEIMDALL_HOME=home)
    return subprocess.run([sys.executable, "-I", "-S", os.path.join(lib, "hmd_local.py")] + list(words), env=env,
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)


def post(headers, gateway):
    connection = http.client.HTTPConnection("127.0.0.1", int(gateway.url.rsplit(":", 1)[1]), timeout=20)
    connection.request("POST", "/v1/messages", json.dumps({"messages": [{"role": "user", "content": "x"}]}).encode(), headers)
    return connection.getresponse().status


def gateway_status(headers_for):
    import hmd_local_gateway, hmd_local_llama, hmd_local_strategy
    config = hmd_local_llama.load_config(os.path.join(work, "no-such.json"))
    client = hmd_local_llama.Llama("http://127.0.0.1:%s" % port)
    gateway = hmd_local_gateway.Gateway(hmd_local_strategy.Engine(config, client))
    gateway.start()
    try:
        return post(headers_for(gateway), gateway)
    finally:
        gateway.stop()


def good(gateway):
    return {"Authorization": "Bearer " + gateway.token}


if name == "loopback":
    holds = run_cli("http://0.0.0.0:" + port, "hello").returncode == 2
elif name == "preflight":
    marker = os.path.join(work, "mut-started")
    if os.path.exists(marker):
        os.remove(marker)
    run_cli("http://127.0.0.1:" + dead, "run", "--", "sh", "-c", 'touch "$0"', marker)
    holds = not os.path.exists(marker)
elif name == "token":
    holds = gateway_status(lambda g: {"Authorization": "Bearer wrong"}) == 401
elif name == "origin":
    holds = gateway_status(lambda g: dict(good(g), Origin="http://evil.example")) == 403
elif name == "host":
    holds = gateway_status(lambda g: dict(good(g), Host="evil.example")) == 403
elif name == "env":
    import hmd_local_session
    holds = "ANTHROPIC_API_KEY" not in hmd_local_session.child_env("http://127.0.0.1:1", "t", {"ANTHROPIC_API_KEY": "real"})
elif name == "switches":
    import hmd_local_session
    names = ["CLAUDE_CODE_USE_" + n for n in ("ANTHROPIC_AWS", "ANTHROPIC_GOOGLE_CLOUD", "MANTLE", "GATEWAY", "GATEWAY_AUTH")]
    names += ["ANTHROPIC_UNIX_SOCKET", "CLAUDE_CODE_API_BASE_URL"]
    holds = not set(names) & set(hmd_local_session.child_env("http://127.0.0.1:1", "t", dict.fromkeys(names, "1")))
elif name == "slots":
    import hmd_local_llama
    args = ["llama-server", "--ctx-size", "262144"]
    holds = [hmd_local_llama._context_size(args + extra) for extra in ([], ["--parallel", "2"], ["-np", "4"], ["-np", "2", "-kvu"])] == [262144, 131072, 65536, 262144]
elif name == "pings":
    import hmd_local_gateway, hmd_local_llama, hmd_local_strategy
    config = hmd_local_llama.load_config(os.path.join(work, "no-such.json"))
    engine = hmd_local_strategy.Engine(config, hmd_local_llama.Llama("http://127.0.0.1:%s" % port))
    gateway = hmd_local_gateway.Gateway(engine, ping_after=0.2, ping_every=0.2)
    gateway.start()
    seen = {}
    for text in ("HARD SLOW agree", "HARD DISAGREE"):
        connection = http.client.HTTPConnection("127.0.0.1", int(gateway.url.rsplit(":", 1)[1]), timeout=30)
        connection.request("POST", "/v1/messages", json.dumps({"stream": True, "messages": [{"role": "user", "content": text}]}).encode(), good(gateway))
        seen[text] = connection.getresponse().read().decode()
    gateway.stop()
    agree, differ = seen["HARD SLOW agree"], seen["HARD DISAGREE"]
    holds = (agree.index("event: ping") < agree.index("event: message_start") and "muse answer=7" in agree and agree.rstrip().endswith('{"type": "message_stop"}')
             and differ.count("event: message_start") == 1 and '"arbi"' in differ and "event: message_stop" in differ)
    if not holds:
        print(seen)
sys.exit(0 if holds else 1)
PY
check() { python3 -I "$WORK/checks.py" "$1" "$WORK" "$PORT" "$DEAD" "$2" > "$WORK/check.out" 2>&1; }
check "$BIN/lib" pings; expect "ensemble streaming: pings while it works, then one event stream (agreeing and arbitrated)" "$?" "0"
[ "$FAIL" = 0 ] || tail -5 "$WORK/check.out"
# mutant NAME CHECK FILE OLD NEW — the check holds on the real code and fails on a copy with OLD replaced by NEW.
mutant() {
  local dir="$WORK/mutants/$1"
  mkdir -p "$dir"; cp "$BIN"/lib/hmd_local*.py "$dir/"
  python3 -I -c 'import sys; p, old, new = sys.argv[1:4]; t = open(p).read(); assert t.count(old) == 1, old; open(p, "w").write(t.replace(old, new))' "$dir/$3" "$4" "$5" || { bad "mutant $1 applies"; return; }
  check "$BIN/lib" "$2"; local real=$?
  check "$dir" "$2"; local broken=$?
  expect "$1: holds, and goes red without the check" "$real/$broken" "0/1"
}
mutant loopback loopback hmd_local_llama.py 'if not addresses or not all(_is_loopback(address) for address in addresses):' 'if not addresses:'
mutant token token hmd_local_gateway.py 'if not (hmac.compare_digest(bearer, b"Bearer " + token) or hmac.compare_digest(key, token)):' 'if False:'
mutant origin origin hmd_local_gateway.py 'if origin is not None and not _own_origin(origin):' 'if False:'
mutant host host hmd_local_gateway.py 'if self.headers.get("Host", "") not in self.server.own_hosts:' 'if False:'
mutant env-scrub env hmd_local_session.py 'env = {name: value for name, value in base.items() if name not in REMOVED}' 'env = dict(base)'
mutant provider-switches switches hmd_local_session.py '"CLAUDE_CODE_USE_MANTLE": "0",' ''
mutant parallel-slots slots hmd_local_llama.py 'return total // (_number(args, ("--parallel", "-np")) or 1)' 'return total'
mutant preflight preflight hmd_local.py '    failed, context = _preflight(config, engine.client)' '    failed, context = 0, None'

cp -R "$BIN" "$WORK/mutbin"
mkdir -p "$WORK/shim"; cp "$BIN/lib/hmd-adjudication-set.sh" "$BIN/lib/hmd-gate-endpoint.sh" "$WORK/shim/"
sed 's/^\( *\)_hrc_refuse_local_judgment$/\1true/' "$BIN/lib/hmd-route-claude" > "$WORK/shim/hmd-route-claude"; chmod +x "$WORK/shim/hmd-route-claude"
ROUTE_SHIM="$WORK/shim/hmd-route-claude" HMD_LOCAL_SESSION_URL=$MARK judge
expect "judgment refusal: goes red without the check" "$JRC/$([ -s "$WORK/stub.log" ] && echo ran || echo not)" "0/ran"
sed 's/^\( *\)exit 3$/\1:/' "$BIN/heimdall-drain" > "$WORK/mutbin/heimdall-drain"
(cd "$WORK/repo" && "$BIN/heimdall-queue" add "another queued task" >/dev/null 2>&1)
DRAIN="$WORK/mutbin/heimdall-drain" HMD_BACKEND=local drain
expect "drain refusal: goes red without the check" "${DRC#*/}" "ran"
gate_url() { bash -c '. "$1"; hmd_gate_exec sh -c "printf %s \"\$ANTHROPIC_BASE_URL\""' _ "$1"; }
expect "gate exec in a local session: a model call has nowhere to go" "$(HMD_LOCAL_SESSION_URL=$MARK gate_url "$BIN/lib/hmd-gate-endpoint.sh")" "http://127.0.0.1:9"
expect "gate exec in a local session: a gate without a model still runs" "$(HMD_LOCAL_SESSION_URL=$MARK bash -c '. "$1"; hmd_gate_exec sh -c "echo ran; exit 7"; echo $?' _ "$BIN/lib/hmd-gate-endpoint.sh" | tr '\n' ' ')" "ran 7 "
expect "gate exec elsewhere is pinned to Anthropic as before" "$(gate_url "$BIN/lib/hmd-gate-endpoint.sh")" "https://api.anthropic.com"
sed 's/endpoint="$HMD_NO_ENDPOINT"/:/' "$BIN/lib/hmd-gate-endpoint.sh" > "$WORK/shim/gate-endpoint.sh"
expect "gate exec: goes red without the check" "$(HMD_LOCAL_SESSION_URL=$MARK gate_url "$WORK/shim/gate-endpoint.sh")" "https://api.anthropic.com"
sed 's/_args+=(--settings "$HMD_LOCAL_SESSION_SETTINGS")/true/g' "$BIN/heimdall-route" > "$WORK/mutbin/heimdall-route"
ROUTE_BIN="$WORK/mutbin/heimdall-route" HMD_LOCAL_SESSION_URL=$MARK HMD_LOCAL_SESSION_SETTINGS="$SETTINGS" route_claude -p x
expect "route settings: goes red without the fix" "$RLOG" "argv: -p x"
sed 's/ || \[ -n "${HMD_LOCAL_SESSION_URL:-}" \]; then keep_route=1; fi/; then keep_route=1; fi/' "$BIN/lib/hmd-harness-guards.sh" > "$WORK/shim/guards.sh"
expect "skip-creds in a session: goes red without the check" "$(LIBGUARD="$WORK/shim/guards.sh" creds claude-code 1 http://127.0.0.1:1)" "gone"

echo ""
echo "  $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
