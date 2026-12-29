#!/usr/bin/env python3
"""test/lib/fake_llama.py -- a loopback stand-in for llama-server in router mode, for journeys that run hmd's local backend.

    fake_llama.py --port-file FILE --log FILE [--fast-ctx N] [--strong-ctx N]

Binds 127.0.0.1 on a free port, writes the port to --port-file once it is listening, and serves until killed:
GET /v1/models (qwen, muse, decide: loaded, with the --ctx-size in their args), POST /models/load, POST /v1/messages
(a one-word Anthropic answer, as server-sent events when asked to stream) and POST /v1/systemone (the judge says "not hard").
Every request is one JSON line in --log: {"ts": <ms>, "method", "path", "model", "max_tokens"}. Never a prompt.
"""
import argparse
import json
import os
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ANSWER = "ok"


def main():
    parser = argparse.ArgumentParser(prog="fake_llama.py")
    parser.add_argument("--port-file", required=True)
    parser.add_argument("--log", required=True)
    parser.add_argument("--fast-ctx", type=int, default=131072)
    parser.add_argument("--strong-ctx", type=int, default=32768)
    args = parser.parse_args()
    contexts = {"qwen": args.fast_ctx, "muse": args.strong_ctx, "decide": 8192}
    lock = threading.Lock()

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *values):
            return

        def record(self, body):
            line = json.dumps({"ts": int(time.time() * 1000), "method": self.command, "path": self.path.split("?")[0],
                               "model": body.get("model"), "max_tokens": body.get("max_tokens")})
            with lock, open(args.log, "a", encoding="utf-8") as handle:
                handle.write(line + "\n")

        def answer(self, status, obj):
            data = json.dumps(obj).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            self.record({})
            if self.path.split("?")[0] != "/v1/models":
                self.answer(404, {"error": {"type": "not_found_error", "message": "no such route"}})
                return
            listing = [{"id": name, "status": {"value": "loaded", "args": ["llama-server", "--ctx-size", str(ctx)]}}
                       for name, ctx in contexts.items()]
            self.answer(200, {"data": listing})

        def do_POST(self):
            length = int(self.headers.get("Content-Length") or 0)
            try:
                body = json.loads(self.rfile.read(length).decode("utf-8") or "{}")
            except ValueError:
                body = {}
            self.record(body)
            path = self.path.split("?")[0]
            if path == "/models/load":
                self.answer(200, {"success": True})
            elif path == "/v1/systemone":
                questions = body.get("questions") or {}
                self.answer(200, {"answers": {key: {"noul": 0.0} for key in questions}})
            elif path == "/v1/messages":
                self.message(body)
            else:
                self.answer(404, {"error": {"type": "not_found_error", "message": "no such route"}})

        def message(self, body):
            message = {"id": "msg_local", "type": "message", "role": "assistant", "model": body.get("model"),
                       "content": [{"type": "text", "text": ANSWER}], "stop_reason": "end_turn", "stop_sequence": None,
                       "usage": {"input_tokens": 1, "output_tokens": 1}}
            if not body.get("stream"):
                self.answer(200, message)
                return
            events = [
                ("message_start", {"message": dict(message, content=[], stop_reason=None)}),
                ("content_block_start", {"index": 0, "content_block": {"type": "text", "text": ""}}),
                ("content_block_delta", {"index": 0, "delta": {"type": "text_delta", "text": ANSWER}}),
                ("content_block_stop", {"index": 0}),
                ("message_delta", {"delta": {"stop_reason": "end_turn", "stop_sequence": None}, "usage": {"output_tokens": 1}}),
                ("message_stop", {}),
            ]
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            for name, data in events:
                self.wfile.write(("event: %s\ndata: %s\n\n" % (name, json.dumps(dict(data, type=name)))).encode("utf-8"))
            self.close_connection = True

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    with open(args.port_file + ".tmp", "w", encoding="utf-8") as handle:
        handle.write(str(server.server_address[1]) + "\n")
    os.replace(args.port_file + ".tmp", args.port_file)
    server.serve_forever()


if __name__ == "__main__":
    main()
