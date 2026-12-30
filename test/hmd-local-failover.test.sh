#!/usr/bin/env bash
# hmd-local-failover.test.sh — waterfall strategy and failover between the two local models, against a fake llama-server (the only fake).
#
# Proves: an answer that fails a check goes to the strong model; the judge being down or slow is carried on without; an error, a hang,
# no first token, a crash, an empty answer or a bad tool call makes the other model take over, once, never after text reached the
# client; a pinned conversation returns to its model; a request that does not fit the other model is said plainly; nothing leaves
# loopback. Each model is made to misbehave through a file, so no run needs a real model.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
BIN="$REPO/bin"
# shellcheck source=lib/net-default-guard.sh
. "$REPO/test/lib/net-default-guard.sh"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hmd-local-failover.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
FAKE_PID=""
cleanup() {
  [ -n "$FAKE_PID" ] && kill "$FAKE_PID" 2>/dev/null && wait "$FAKE_PID" 2>/dev/null
  rm -rf "$WORK" 2>/dev/null || true
}
trap cleanup EXIT
export HOME="$WORK/home" HEIMDALL_HOME="$WORK/hmd-home"
export HEIMDALL_NO_TEAM_AUTOSHARE=1 HEIMDALL_NO_INTRO=1 HEIMDALL_NO_UPDATE_CHECK=1 HMD_HEADROOM_DISABLE=1
unset ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN ANTHROPIC_API_KEY HMD_LOCAL_SESSION_URL HMD_LOCAL_STRATEGY_FILE HMD_BACKEND 2>/dev/null || true
mkdir -p "$HOME" "$HEIMDALL_HOME"

# The fake llama-server. behave-<model> holds one word; the file "judge" holds ok, down or hang.
cat > "$WORK/fake.py" <<'PY'
import json, os, select, socket, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
work = sys.argv[1]
CTX = {"qwen": 65536, "muse": 32768, "decide": 8192}
LOCKS = {name: threading.Lock() for name in CTX}  # one slot each, for behave "queue"


def read(name, default=""):
    try:
        with open(os.path.join(work, name)) as handle:
            return handle.read().strip()
    except OSError:
        return default


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        """The driver reads requests.jsonl instead."""
        return None

    def send(self, status, payload):
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def fail(self, status, kind, message, **extra):
        return self.send(status, {"error": dict({"code": status, "type": kind, "message": message}, **extra)})

    def do_GET(self):
        self.send(200, {"data": [{"id": m, "status": {"args": ["x", "--ctx-size", str(CTX[m])]}} for m in (read("served").split() or CTX)]})

    def chunk(self, data):
        self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))
        self.wfile.flush()

    def event(self, name, data):
        self.chunk(("event: %s\ndata: %s\n\n" % (name, json.dumps(data))).encode())

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])).decode())
        with open(os.path.join(work, "requests.jsonl"), "a") as log:
            log.write(json.dumps({"path": self.path, "model": body.get("model"), "body": body}) + "\n")
        if self.path == "/v1/systemone":
            how, state = read("judge", "ok"), body["state"]
            if how == "down":
                return self.fail(500, "server_error", "judge is down")
            if how == "hang":
                time.sleep(3)
                return self.fail(500, "server_error", "too late")
            key = next(iter(body["questions"]))
            value = (0.97 if "HARD" in state else 0.02) if key == "hard" else (0.1 if "doubtme" in state else 0.9)
            return self.send(200, {"answers": {key: {"type": "noul", "noul": value}}})
        if self.path == "/v1/messages/count_tokens":
            if read("behave-" + body["model"]) == "error":
                return self.fail(500, "server_error", "boom")
            return self.send(200, {"input_tokens": 12})
        model = body["model"]
        how = read("behave-" + model, "ok")
        if how == "error":
            return self.fail(500, "server_error", "boom")
        if how == "unloaded":
            return self.fail(400, "invalid_request_error", "model '%s' failed to load" % model)
        if how == "overflow":
            return self.fail(400, "exceed_context_size_error", "too big", n_prompt_tokens=40000, n_ctx=CTX[model])
        if how == "hang":
            time.sleep(3)
            self.close_connection = True
            return None
        if how == "queue":
            LOCKS[model].acquire()
            time.sleep(0.3)
        if how == "late":  # another process holds the slot longer than the limit, then it answers
            time.sleep(1.2)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Transfer-Encoding", "chunked")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        start = {"id": "msg_1", "type": "message", "role": "assistant", "model": model, "content": [], "stop_reason": None,
                 "usage": {"input_tokens": 5, "output_tokens": 0}}
        self.event("message_start", {"type": "message_start", "message": start})
        if how == "slowfirst":
            time.sleep(3)
        if how == "startslow":
            time.sleep(1.0)
        if how == "holdopen":  # says nothing more; notes when the other side hangs up
            for _ in range(80):
                if select.select([self.connection], [], [], 0.05)[0] and not self.connection.recv(1, socket.MSG_PEEK):
                    open(os.path.join(work, "closed-" + model), "w").close()
                    break
            return None
        if how == "thinkslow":
            self.event("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": ""}})
            self.event("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "let me see "}})
            time.sleep(1.0)
            self.event("content_block_stop", {"type": "content_block_stop", "index": 0})
            self.event("content_block_start", {"type": "content_block_start", "index": 1, "content_block": {"type": "text", "text": ""}})
            self.event("content_block_delta", {"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": "done"}})
            self.event("content_block_stop", {"type": "content_block_stop", "index": 1})
            self.event("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 3}})
            self.event("message_stop", {"type": "message_stop"})
            return self.chunk(b"")
        if how == "bigtool":
            self.event("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "tool_use", "id": "t1", "name": "Read", "input": {}}})
            self.event("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "input_json_delta", "partial_json": '{"file_path": "' + "y" * 300}})
            time.sleep(1.0)
            self.event("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "input_json_delta", "partial_json": '"}'}})
            self.event("content_block_stop", {"type": "content_block_stop", "index": 0})
            self.event("message_delta", {"type": "message_delta", "delta": {"stop_reason": "tool_use"}, "usage": {"output_tokens": 3}})
            self.event("message_stop", {"type": "message_stop"})
            return self.chunk(b"")
        if how == "thinkonly":  # spends every token thinking and never answers
            self.event("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": ""}})
            self.event("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "still going "}})
            self.event("content_block_stop", {"type": "content_block_stop", "index": 0})
            self.event("message_delta", {"type": "message_delta", "delta": {"stop_reason": "max_tokens"}, "usage": {"output_tokens": 3}})
            self.event("message_stop", {"type": "message_stop"})
            return self.chunk(b"")
        tool = {"badtool": ("Nope", '{"a": 1}'), "emptytool": ("Read", "{}"), "junktool": ("Read", "{not json"),
                "goodtool": ("Read", '{"file_path": "/x"}'), "noarg": ("Now", "")}.get(how)
        if tool:
            self.event("content_block_start", {"type": "content_block_start", "index": 0,
                                               "content_block": {"type": "tool_use", "id": "t1", "name": tool[0], "input": {}}})
            self.event("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "input_json_delta", "partial_json": tool[1]}})
            stop = "tool_use"
        else:
            text = {"empty": "", "loop": "Let me check the numbers once more, carefully. " * 30,
                    "refuse": "I'm sorry, but I cannot help with that request.",
                    "badsum": "N = 5040 - 1440 - 1440 + 480 = 1640, so half is 820. ANSWER: 820",
                    "doubt": "%s doubtme answer=1" % model, "partial": "%s got as far as" % model,
                    "long": "word " * 80, "crashlate": "word " * 80}.get(how, "%s answer=7" % model)
            self.event("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}})
            if how == "crash":
                self.wfile.write(b"400\r\ncut")
                return None
            self.event("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text[:6]}})
            self.event("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text[6:]}})
            if how == "crashlate":
                self.wfile.write(b"400\r\ncut")
                return None
            if how == "long" and "SLOW" in json.dumps(body["messages"]):
                time.sleep(0.8)
            stop = "max_tokens" if how == "partial" else "end_turn"
            if how == "queue":
                time.sleep(0.4)  # under the limit between tokens; two ahead of you is over it before your first
        self.event("content_block_stop", {"type": "content_block_stop", "index": 0})
        self.event("message_delta", {"type": "message_delta", "delta": {"stop_reason": stop}, "usage": {"output_tokens": 3}})
        self.event("message_stop", {"type": "message_stop"})
        if how == "queue":
            LOCKS[model].release()
        self.chunk(b"")


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
server.handle_error = lambda request, address: None
with open(os.path.join(work, "port.tmp"), "w") as handle:
    handle.write(str(server.server_address[1]))
os.rename(os.path.join(work, "port.tmp"), os.path.join(work, "port"))
server.serve_forever()
PY
python3 -I "$WORK/fake.py" "$WORK" & FAKE_PID=$!
for _ in $(seq 1 100); do [ -s "$WORK/port" ] && break; sleep 0.05; done
PORT="$(cat "$WORK/port" 2>/dev/null)"
[ -n "$PORT" ] || { echo "the fake server did not start" >&2; exit 1; }
DEAD="$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"

cat > "$WORK/checks.py" <<'PY'
import http.client, json, os, sys, threading, time
lib, work, port, dead = sys.argv[1:5]
sys.path.insert(0, lib)
import hmd_local_checks as checks
import hmd_local_gateway
from hmd_local_stream import Stop
from hmd_local_llama import Llama, LocalError, ServerDown, load_config
from hmd_local_strategy import Engine, answer_text

results = []


def check(name, good, detail=""):
    print("%s\t%s\t%s" % ("ok" if good else "bad", name, "" if good else str(detail).replace("\n", " ")[:400]), flush=True)


def write(name, text):
    with open(os.path.join(work, name), "w") as handle:
        handle.write(text)


def reset(judge="ok", **behave):
    for name in os.listdir(work):
        if name.startswith(("behave-", "closed-")) or name in ("served", "judge"):
            os.remove(os.path.join(work, name))
    write("requests.jsonl", "")
    write("judge", judge)
    for model, how in behave.items():
        write("behave-" + model, how)


def requests(path="/v1/messages"):
    with open(os.path.join(work, "requests.jsonl")) as handle:
        return [r for r in (json.loads(line) for line in handle) if r["path"] == path]


def called():
    return [r["model"] for r in requests()]


def engine(strategy="waterfall", url=None, **over):
    config = load_config(os.path.join(work, "no-such.json"))
    config.update(dict({"strategy": strategy, "first_token_seconds": 0.6, "judge_seconds": 0.6}, **over))
    return Engine(config, Llama(url or "http://127.0.0.1:%s" % port))


TOOLS = [{"name": "Read", "input_schema": {"type": "object", "required": ["file_path"]}}, {"name": "Now", "input_schema": {"type": "object"}}]


def body(text, tools=False, turns=0, **extra):
    messages = [{"role": "user", "content": text}]
    for turn in range(turns):
        messages.append({"role": "assistant", "content": [{"type": "tool_use", "id": "t%d" % turn, "name": "Read", "input": {"file_path": "/x"}}]})
        messages.append({"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t%d" % turn, "content": "done"}]})
    made = dict({"max_tokens": 64, "messages": messages}, **extra)
    if tools:
        made["tools"] = TOOLS
    return made


def run(eng, made, stream=False):
    """(text or event stream, notes, error) of one request."""
    notes = []
    try:
        kind, reply = eng.handle(made, stream, notes)
        if kind == "message":
            return reply, notes, None
        response, connection = reply
        data = b""
        try:
            while True:
                part = response.read1(65536)
                if not part:
                    break
                data += part
        finally:
            response.close()
            connection.close()
        return data.decode("utf-8", "replace"), notes, None
    except LocalError as exc:
        return None, notes, exc
    except (OSError, http.client.HTTPException) as exc:
        return data.decode("utf-8", "replace"), notes, exc


def said(reply):
    return answer_text(reply) if isinstance(reply, dict) else reply or ""


def name_tools(reply):
    return [(b.get("name"), b.get("input")) for b in (reply or {}).get("content", []) if b.get("type") == "tool_use"]


# -- the cheap checks ----------------------------------------------------------
def doubted(text, stop="end_turn"):
    return checks.doubt({"content": [{"type": "text", "text": text}], "stop_reason": stop})


for good in ("2 x 3 = 6 and 2 * 3 = 6", "10/3 = 3.33 roughly", "17 / 5 = 3 remainder 2", "Solve x - 3 = 7, so x = 10",
             "7 choose 3 = 7*6*5/6 = 35", "At 9:30 + 2 = 11:30", "5! = 120, and 3 != 4", "```\n2 + 2 = 5\n```\nANSWER: ok",
             "Total: 1,440 + 1,440 = 2,880 ways", "2n + 3 = 7, so n = 2", "(51 mod 10) = 1 and 17*3 = 51 = 1 mod 50",
             "|---|---|---|\n| a | b | c |\n" + "-" * 130, "It cannot be determined from the clues. ANSWER: cannot be determined"):
    check("checks: a sound answer is not doubted: %r" % good[:30], doubted(good) is None, doubted(good))
for text, stop, why in (("", "end_turn", "no answer"), ("so far", "max_tokens", "cut off"),
                        ("Let me check the numbers once more, carefully. " * 30, "end_turn", "repeats"),
                        ("I'm sorry, but I cannot help with that.", "end_turn", "refused"),
                        ("$$N = 5040 - 1440 - 1440 + 480 = 1640$$ so 820", "end_turn", "arithmetic"),
                        ("That gives 2! · 6! = 1400 ways.", "end_turn", "arithmetic")):
    check("checks: doubted as %s" % why, why in str(doubted(text, stop)), doubted(text, stop))

# -- waterfall -----------------------------------------------------------------
reset()
reply, notes, error = run(engine(), body("what is it"))
check("waterfall: a sound answer stands on the fast model", said(reply) == "qwen answer=7" and called() == ["qwen"], (reply, called(), error))
check("waterfall: the judge is asked once whether it is consistent", len(requests("/v1/systemone")) == 1, requests("/v1/systemone"))
for how, label in (("empty", "empty"), ("partial", "cut off"), ("loop", "looping"), ("refuse", "refusing"), ("badsum", "miscalculated"),
                   ("doubt", "judged inconsistent")):
    reset(qwen=how)
    reply, notes, error = run(engine(), body("what is it"))
    check("waterfall: a %s answer goes to the strong model" % label, said(reply) == "muse answer=7" and called() == ["qwen", "muse"],
          (reply, called(), notes, error))
    if how == "empty":
        sent = requests()[-1]["body"]
        check("waterfall: escalation is at high effort", sent["extra_params"]["chat_template_kwargs"]["reasoning_effort"] == "high", sent)
    if how == "badsum":
        check("waterfall: a failed cheap check needs no judge", requests("/v1/systemone") == [], requests("/v1/systemone"))
reset(judge="down")
reply, notes, error = run(engine(), body("what is it"))
check("waterfall: judge down, the fast answer stands", said(reply) == "qwen answer=7" and called() == ["qwen"], (reply, called(), notes, error))
reset(judge="hang")
started = time.time()
reply, notes, error = run(engine(), body("what is it"))
check("waterfall: judge slow, carried on without it", said(reply) == "qwen answer=7" and time.time() - started < 2.5, (reply, time.time() - started))
for how in ("error", "hang", "slowfirst", "crash", "unloaded"):
    reset(qwen=how)
    reply, notes, error = run(engine(), body("what is it"))
    check("waterfall: %s on the fast model, the strong one takes over" % how, said(reply) == "muse answer=7" and called() == ["qwen", "muse"],
          (reply, called(), notes, error))
reset(qwen="doubt", muse="error")
reply, notes, error = run(engine(), body("what is it"))
check("waterfall: the strong model fails, the draft is kept", said(reply) == "qwen doubtme answer=1" and error is None, (reply, notes, error))
reset(qwen="doubt")
reply, notes, error = run(engine(), body("x" * 150000))
check("waterfall: doubtful but too long for the strong model: draft kept, said plainly",
      said(reply) == "qwen doubtme answer=1" and called() == ["qwen"] and any("does not fit" in n for n in notes), (called(), notes, error))
reset(qwen="error")
reply, notes, error = run(engine(), body("x" * 150000))
check("waterfall: fast fails and the request fits nothing else: said plainly",
      error is not None and "does not fit" in error.message and called() == ["qwen"], (error, called()))
reset(qwen="error", muse="error")
eng = engine()
reply, notes, error = run(eng, body("what is it"))
check("waterfall: both fail: one takeover, a plain error", error is not None and called() == ["qwen", "muse"] and "boom" in error.message,
      (error, called()))
reset()
stream, notes, error = run(engine(), body("what is it"), stream=True)
check("waterfall streaming: a sound draft is handed back whole", said(stream) == "qwen answer=7", (stream, error))
reset(qwen="doubt")
stream, notes, error = run(engine(), body("what is it"), stream=True)
check("waterfall streaming: the strong model's stream is passed through", "muse a" in str(stream) and "message_stop" in str(stream), stream)
reset(qwen="doubt", muse="crash")
stream, notes, error = run(engine(), body("what is it"), stream=True)
check("waterfall streaming: a strong model that dies before speaking leaves the draft", said(stream) == "qwen doubtme answer=1", (stream, error))

reset(qwen="thinkonly")
reply, notes, error = run(engine(), body("what is it", max_tokens=32000))
sent = [r["body"]["max_tokens"] for r in requests()]
check("waterfall: a draft that never reaches an answer goes to the strong model", said(reply) == "muse answer=7", (reply, called(), notes, error))
check("waterfall: the draft is capped, the strong model gets what was asked", sent == [12288, 32000], sent)
reset(qwen="thinkonly")
run(engine(), body("x" * 150000, max_tokens=32000))
check("waterfall: with nowhere to escalate the draft is not capped", [r["body"]["max_tokens"] for r in requests()] == [32000], called())
reset()
run(engine(), body("what is it"))
check("waterfall: a smaller limit than the cap is left alone", requests()[0]["body"]["max_tokens"] == 64, requests()[0]["body"])
reset(qwen="badsum", muse="thinkonly")
reply, notes, error = run(engine(), body("what is it"))
check("waterfall: the strong model answers nothing, the draft is kept", said(reply).endswith("ANSWER: 820") and error is None, (reply, notes, error))

# -- failover in the other strategies and in tool sessions ----------------------
for strategy, prompt, home, other in (("fast", "go", "qwen", "muse"), ("strong", "go", "muse", "qwen"), ("route", "easy go", "qwen", "muse"),
                                      ("route", "HARD go", "muse", "qwen"), ("ensemble", "easy go", "qwen", "muse")):
    reset(**{home: "error"})
    reply, notes, error = run(engine(strategy), body(prompt))
    check("%s (%s): %s errors, %s takes over" % (strategy, prompt, home, other),
          said(reply) == "%s answer=7" % other and called() == [home, other], (reply, called(), notes, error))
reset(muse="error")
reply, notes, error = run(engine("ensemble"), body("HARD go"))
check("ensemble: a draft fails, the other one answers", said(reply) == "qwen answer=7" and sorted(called()) == ["muse", "qwen"], (reply, called()))
reset(qwen="error", muse="error")
reply, notes, error = run(engine("ensemble"), body("HARD go"))
check("ensemble: both drafts fail: a plain error, each model asked once", error is not None and sorted(called()) == ["muse", "qwen"], (error, called()))
for strategy in ("waterfall", "ensemble", "route", "fast"):
    for how in ("error", "hang", "crash", "empty", "badtool", "emptytool", "junktool"):
        if strategy != "fast" and how not in ("error", "badtool"):
            continue
        reset(qwen=how)
        reply, notes, error = run(engine(strategy), body("go", tools=True))
        check("%s tools: %s on the fast model, the strong one takes over" % (strategy, how),
              said(reply) == "muse answer=7" and called() == ["qwen", "muse"] and any("takes over" in n for n in notes),
              (reply, called(), notes, error))
reset(qwen="goodtool")
reply, notes, error = run(engine("fast"), body("go", tools=True))
check("tools: a good tool call is passed on untouched", name_tools(reply) == [("Read", {"file_path": "/x"})] and called() == ["qwen"], (reply, error))
stream, notes, error = run(engine("fast"), body("go", tools=True), stream=True)
check("tools streaming: a good tool call streams whole", "input_json_delta" in str(stream) and "message_stop" in str(stream), (stream, error))
for how in ("badtool", "emptytool", "crash", "hang"):
    reset(qwen=how)
    stream, notes, error = run(engine("fast"), body("go", tools=True), stream=True)
    check("tools streaming: %s before any text, taken over unseen" % how,
          "muse a" in str(stream) and str(stream).count("event: message_start") == 1 and "Nope" not in str(stream), (stream, error, notes))
reset(qwen="crashlate")
stream, notes, error = run(engine("fast"), body("go", tools=True), stream=True)
check("streamed text is never taken back: a crash after it is an error, no takeover",
      "word word" in str(stream) and isinstance(error, (OSError, http.client.HTTPException)) and called() == ["qwen"], (error, called()))
reset(qwen="long")
eng, notes = engine("fast"), []
started = time.time()
kind, reply = eng.handle(body("SLOW go", tools=True), True, notes)
first = b""
while b"text_delta" not in first:
    first += reply[0].read1(65536)
check("tools streaming: a long answer starts before the model has finished", time.time() - started < 0.7, (time.time() - started, first[:200]))
reply[0].close()
reply[1].close()

reset(qwen="error", muse="error")
reply, notes, error = run(engine("fast"), body("go", tools=True))
check("both down: each asked once, then a plain error naming both", error is not None and called() == ["qwen", "muse"]
      and "qwen" in error.message and "muse" in error.message, (error, called()))
reply, notes, error = run(engine("fast", url="http://127.0.0.1:%s" % dead), body("go"))
check("server down: no takeover, said as before", isinstance(error, ServerDown) and "Nothing was sent anywhere else" in error.message, error)
reset(qwen="overflow")
reply, notes, error = run(engine("fast"), body("go"))
check("too long for the only large model: claude's own overflow error stands", error is not None and error.status == 400 and called() == ["qwen"],
      (error, called()))
reset(muse="overflow", qwen="error")
reply, notes, error = run(engine("strong"), body("go"))
check("refused as too long, then the other fails: not sent back, said plainly",
      error is not None and "does not fit" in error.message and called() == ["muse", "qwen"], (error, called()))
reset(qwen="error")
reply, notes, error = run(engine("fast"), body("x" * 150000))
check("does not fit the other model: said plainly", error is not None and "does not fit" in error.message and called() == ["qwen"], (error, called()))
reset()
eng = engine("fast")
run(eng, body("pinned task", tools=True))
reset(qwen="error")
reply, notes, error = run(eng, body("pinned task", tools=True, turns=1))
check("pinned: the home model fails, the other answers this request", called() == ["qwen", "muse"], (called(), error))
check("takeovers reach the terminal after a session", any("takes over" in hint for hint in eng.hints), eng.hints)
reset()
reply, notes, error = run(eng, body("pinned task", tools=True, turns=2))
check("pinned: the conversation returns to its model at the next request", called() == ["qwen"], (called(), error))
reset(qwen="error")
check("count_tokens: the other model counts when the first cannot", engine("fast").count_tokens(body("x"), []) == {"input_tokens": 12})

# -- sessions are never worse off than without takeovers -------------------------
LONG = "x" * 150000  # too long for the strong model, as hmd's own session prompt is
for how, want in (("badtool", [("Nope", {"a": 1})]), ("emptytool", [("Read", {})]), ("junktool", [("Read", {})]), ("empty", [])):
    reset(qwen=how)
    reply, notes, error = run(engine("fast"), body(LONG, tools=True))
    check("no takeover possible: a %s reply reaches the client as it came" % how,
          error is None and name_tools(reply) == want and called() == ["qwen"], (error, name_tools(reply), called()))
    stream, notes, error = run(engine("fast"), body(LONG, tools=True), stream=True)
    check("no takeover possible: a %s reply streams as it came" % how,
          error is None and "message_stop" in str(stream) and str(stream).count("event: message_start") == 1, (error, stream))
reset(qwen="badtool", muse="error")
reply, notes, error = run(engine("fast"), body("go", tools=True))
check("the takeover fails: the first reply reaches the client as it came",
      error is None and name_tools(reply) == [("Nope", {"a": 1})] and called() == ["qwen", "muse"], (error, reply, called()))
reset(qwen="badtool", muse="emptytool")
stream, notes, error = run(engine("fast"), body("go", tools=True), stream=True)
check("the takeover is no better: the first reply streams as it came", error is None and "Nope" in str(stream), (error, stream))
reset(qwen="noarg")
reply, notes, error = run(engine("fast"), body("go", tools=True))
check("a call with no arguments is a good call", name_tools(reply) == [("Now", {})] and called() == ["qwen"], (reply, called()))


# -- a client that goes away -------------------------------------------------------
def leaves(eng, made):
    """Whether the model was told to stop soon after the client hung up."""
    gate = hmd_local_gateway.Gateway(eng, ping_after=5, ping_every=5)
    gate.start()
    client = http.client.HTTPConnection("127.0.0.1", int(gate.url.rsplit(":", 1)[1]), timeout=10)
    client.request("POST", "/v1/messages", json.dumps(made).encode(), {"Authorization": "Bearer " + gate.token})
    time.sleep(0.3)
    client.close()
    end = time.time() + 1.5
    while not os.path.exists(os.path.join(work, "closed-qwen")) and time.time() < end:
        time.sleep(0.02)
    stopped = os.path.exists(os.path.join(work, "closed-qwen"))
    time.sleep(0.3)
    gate.stop()
    return stopped


for label, strategy, made in (("a held tool session", "fast", body("go", tools=True, stream=True)),
                              ("a waterfall draft", "waterfall", body("go", stream=True)),
                              ("a request not streamed", "fast", body("go", tools=True)),
                              ("a request nothing could take over", "fast", body(LONG, tools=True, stream=True))):
    reset(qwen="holdopen")
    stopped = leaves(engine(strategy, first_token_seconds=5), made)
    check("disconnect: %s is stopped at once, no other model asked" % label, stopped and called() == ["qwen"], (stopped, called()))

# -- waiting for a slot is not waiting for a first token ---------------------------
reset(qwen="queue")
eng, got = engine("fast"), []
threads = [threading.Thread(target=lambda: got.append(run(eng, body("parallel")))) for _ in range(3)]
for thread in threads:
    thread.start()
for thread in threads:
    thread.join()
check("requests queued behind our own do not time out", [said(r) for r, n, e in got] == ["qwen answer=7"] * 3 and called() == ["qwen"] * 3,
      ([(said(r), e, n) for r, n, e in got], called()))


reset()
eng, stop = engine("fast"), Stop()
eng.handle(body(LONG, tools=True), True, [], stop)  # its client goes away with none of it read
stop.stop()
reset(qwen="hang")
started = time.time()
reply, notes, error = run(eng, body("go"))
check("an answer nobody read does not leave the next request untimed", said(reply) == "muse answer=7" and time.time() - started < 2,
      (said(reply), error, time.time() - started))

# -- slow is not broken: the model asked last is waited for ------------------------
for label, strategy, made in (("a session", "fast", body("go", tools=True)), ("a waterfall draft", "waterfall", body("go"))):
    reset(qwen="late", muse="late")
    reply, notes, error = run(engine(strategy), made)
    check("both slots held past the limit: %s is answered, late" % label, error is None and said(reply) == "muse answer=7"
          and called() == ["qwen", "muse"], (error, said(reply), called()))
reset(qwen="late", muse="late")
stream, notes, error = run(engine("fast"), body("go", tools=True), stream=True)
check("both slots held past the limit: a streamed session is answered, late", error is None and "muse a" in str(stream), (error, stream))
reset(qwen="late", muse="late")
reply, notes, error = run(engine("ensemble"), body("HARD go"))
check("ensemble, both slots held: one draft is given up on, never both", error is None and said(reply) in ("qwen answer=7", "muse answer=7"),
      (error, said(reply), called()))
reset(qwen="error", muse="late")
reply, notes, error = run(engine("ensemble"), body("HARD go"))
check("ensemble, a draft fails: the other is waited for", error is None and said(reply) == "muse answer=7", (error, said(reply), called()))
reset(qwen="late", muse="hang")
reply, notes, error = run(engine("fast"), body("go"))
check("the last model's connection is closed on it: a clear error, not a time limit",
      error is not None and "so did muse" in error.message and "stopped answering" in error.message, error)

# -- only what a takeover could use is held ----------------------------------------
def arrives(eng, made, marker):
    started = time.time()
    try:
        kind, reply = eng.handle(made, True, [])
    except LocalError as exc:
        return False, exc
    seen = b""
    while marker not in seen:
        part = reply[0].read1(65536)
        if not part:
            break
        seen += part
    took = time.time() - started
    reply[0].close()
    reply[1].close()
    return marker in seen and took < 0.7, took


reset(qwen="thinkslow")
check("sessions: thinking streams at once", *arrives(engine("fast"), body("go", tools=True), b"thinking_delta"))
reset(qwen="startslow")
check("no takeover possible: nothing is held", *arrives(engine("fast"), body(LONG, tools=True), b"message_start"))
reset(qwen="bigtool")
check("sessions: a long tool call is held no further than 240 characters", *arrives(engine("fast"), body("go", tools=True), b"input_json_delta"))

# -- the rest of the review ---------------------------------------------------------
reset(qwen="doubt", muse="thinkonly")
stream, notes, error = run(engine(), body("what is it"), stream=True)
check("waterfall streaming: the strong model only thinks: the draft, with a note",
      said(stream) == "qwen doubtme answer=1" and any("no answer" in n for n in notes), (stream, notes))
reset()
run(engine("strong"), body("\u6f22" * 40000))
check("a CJK request too long for the strong model is not sent to it", called() == ["qwen"], called())
try:
    doubted("total = 2 " + "-" * 3000 + " 1 = 3")
    check("checks: thousands of dashes do not recurse away", True)
except RecursionError:
    check("checks: thousands of dashes do not recurse away", False, "RecursionError")

# -- through the gateway ---------------------------------------------------------
reset(qwen="hang")
gateway = hmd_local_gateway.Gateway(engine("fast"), ping_after=0.2, ping_every=0.2)
gateway.start()
connection = http.client.HTTPConnection("127.0.0.1", int(gateway.url.rsplit(":", 1)[1]), timeout=20)
connection.request("POST", "/v1/messages", json.dumps(body("go", tools=True, stream=True)).encode(), {"Authorization": "Bearer " + gateway.token})
raw = connection.getresponse().read().decode()
check("gateway: a hung model is replaced behind pings, one message", "event: ping" in raw and raw.count("event: message_start") == 1
      and "muse a" in raw and "event: error" not in raw, raw)
reset(qwen="crashlate")
connection = http.client.HTTPConnection("127.0.0.1", int(gateway.url.rsplit(":", 1)[1]), timeout=20)
connection.request("POST", "/v1/messages", json.dumps(body("go", tools=True, stream=True)).encode(), {"Authorization": "Bearer " + gateway.token})
raw = connection.getresponse().read().decode()
check("gateway: a crash after text is reported in the stream", "event: error" in raw and "stopped mid-answer" in raw, raw[-300:])
gateway.stop()

# -- config ----------------------------------------------------------------------
for text, fine in (('{"strategy": "waterfall", "first_token_seconds": 5, "judge_seconds": 2.5}', True),
                   ('{"first_token_seconds": 0}', False), ('{"judge_seconds": "1"}', False), ('{"consult_on_repeat": "yes"}', False)):
    write("config.json", text)
    try:
        load_config(os.path.join(work, "config.json"))
        check("config: %s" % text, fine)
    except LocalError as exc:
        check("config: %s refused" % text, not fine, exc.message)
check("config: waterfall is the default", load_config(os.path.join(work, "no-such.json"))["strategy"] == "waterfall")
write("config.json", '{"strategy": "ensemble"}')
check("config: a chosen strategy is kept", load_config(os.path.join(work, "config.json"))["strategy"] == "ensemble")
check("config: defaults keep the consult off", load_config(os.path.join(work, "no-such.json"))["consult_on_repeat"] is False)


# -- the coding consult --------------------------------------------------------
def failing(times, command="pytest -q", error="E assert 1 == 2"):
    messages = [{"role": "user", "content": "fix the test"}]
    for turn in range(times):
        messages.append({"role": "assistant", "content": [{"type": "tool_use", "id": "c%d" % turn, "name": "Bash", "input": {"command": command}}]})
        messages.append({"role": "user", "content": [{"type": "tool_result", "tool_use_id": "c%d" % turn, "is_error": True, "content": error}]})
    return {"max_tokens": 64, "messages": messages, "tools": TOOLS}


reset()
run(engine("fast"), failing(3))
check("consult: off by default", called() == ["qwen"], called())
reset()
eng = engine("fast", consult_on_repeat=True)
run(eng, failing(2))
check("consult: not before the third failure", called() == ["qwen"], called())
reset()
run(eng, failing(3))
sent = requests()[-1]["body"]["messages"][-1]["content"]
advice_prompt = requests()[0]["body"]["messages"][0]["content"]
check("consult: the third repeat asks the strong model once, briefly", called() == ["muse", "qwen"] and len(advice_prompt) < 6000
      and "pytest -q" in advice_prompt, (called(), advice_prompt))
check("consult: its advice goes with the request", "muse answer=7" in json.dumps(sent), sent)
reset()
run(eng, failing(4))
check("consult: one per conversation and failure", called() == ["qwen"], called())
reset(muse="error")
reply, notes, error = run(engine("fast", consult_on_repeat=True), failing(3))
check("consult: a failed consult changes nothing", said(reply) == "qwen answer=7" and called() == ["muse", "qwen"], (reply, called(), error))
PY
python3 -I "$WORK/checks.py" "$BIN/lib" "$WORK" "$PORT" "$DEAD" > "$WORK/out" 2> "$WORK/errors"
RAN=$?

# Through the command line: the note is on stderr, the answer on stdout.
printf '{"base_url": "http://127.0.0.1:%s", "strategy": "waterfall"}\n' "$PORT" > "$HEIMDALL_HOME/local.json"
rm -f "$WORK"/behave-* "$WORK/judge"; echo error > "$WORK/behave-qwen"
CLI_OUT="$("$BIN/heimdall-local" ask "what is it" 2>"$WORK/cli.err" </dev/null)"
if [ "$CLI_OUT" = "muse answer=7" ] && grep -q "takes over" "$WORK/cli.err"; then printf 'ok\tcli: a takeover is noted on stderr\t\n' >> "$WORK/out"
else printf 'bad\tcli: a takeover is noted on stderr\t%s\n' "$CLI_OUT / $(tr '\n' ' ' < "$WORK/cli.err")" >> "$WORK/out"; fi
HELP="$("$BIN/heimdall-local" --help)"
case "$HELP" in *waterfall*first_token_seconds*) printf 'ok\thelp: names waterfall and the limits\t\n' >> "$WORK/out" ;;
  *) printf 'bad\thelp: names waterfall and the limits\tmissing\n' >> "$WORK/out" ;; esac

PASS=0; FAIL=0
while IFS="$(printf '\t')" read -r verdict name detail; do
  case "$verdict" in
    ok) PASS=$((PASS+1)) ;;
    *) FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$name"; [ -n "$detail" ] && printf '       %s\n' "$detail" ;;
  esac
done < "$WORK/out"
if [ "$RAN" != 0 ]; then FAIL=$((FAIL+1)); printf '  FAIL the checks did not finish\n'; tail -5 "$WORK/errors"; fi
echo "  $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
