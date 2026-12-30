#!/usr/bin/env python3
"""A stand-in for the llama.cpp router behind `hmd via local`: it records every request and answers from a script. Python 3.7+, stdlib only.

  fake_model.py --port-file FILE [--record FILE] [--script FILE] [--context N]

It writes the port it got to --port-file. --record appends one JSON line per request (path, model, body). --script is a JSON list of steps;
the step used is the number of assistant turns already in the conversation, so a session replays it from the start:
  {"tool": "Bash", "input": {"command": "..."}}   one tool call
  {"tools": [{"tool": ..., "input": ...}, ...]}   several in one turn
  {"text": "..."}                                 a final answer
Past the end of the script it answers "Done.". A request without tools (a title, a summary) is answered with a word.
Used for two things: to capture exactly what a local session sends, and to run the benchmark harness without a model.
It ends with the process that started it.
"""
import argparse
import json
import os
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOCK = threading.Lock()


def end_with(parent):
    """Stop when the process that started this one is gone, even if it was killed and could not stop it."""
    while os.getppid() == parent:
        time.sleep(1)
    os._exit(0)


def blocks_for(step, turn):
    if "text" in step:
        return [{"type": "text", "text": step["text"]}], "end_turn"
    calls = step.get("tools") or [step]
    return [{"type": "tool_use", "id": "toolu_%d_%d" % (turn, at), "name": call["tool"], "input": call["input"]}
            for at, call in enumerate(calls)], "tool_use"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        """Requests go to --record, not to stderr."""
        return None

    def _json(self, status, payload):
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        context = str(self.server.context)
        self._json(200, {"data": [{"id": name, "status": {"value": "loaded", "args": ["llama-server", "--ctx-size", size]}}
                                  for name, size in (("qwen", context), ("muse", context), ("decide", "8192"))]})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])).decode())
        if self.server.record:
            with LOCK, open(self.server.record, "a") as log:
                log.write(json.dumps({"path": self.path, "model": body.get("model"), "body": body}) + "\n")
        if self.path == "/models/load":
            return self._json(200, {"success": True})
        if self.path == "/v1/systemone":
            return self._json(200, {"answers": {name: {"type": "noul", "noul": 0.02} for name in body["questions"]}})
        size = len(json.dumps(body)) // 4
        if self.path.startswith("/v1/messages/count_tokens"):
            return self._json(200, {"input_tokens": size})
        turn = sum(message.get("role") == "assistant" for message in body.get("messages", []))
        if not body.get("tools"):
            step = {"text": "Task"}
        elif turn < len(self.server.script):
            step = self.server.script[turn]
        else:
            step = {"text": "Done."}
        content, stop = blocks_for(step, turn)
        written = sum(len(json.dumps(block)) for block in content) // 4 + 1
        message = {"id": "msg_%d" % turn, "type": "message", "role": "assistant", "model": body.get("model"), "content": content,
                   "stop_reason": stop, "stop_sequence": None, "usage": {"input_tokens": size, "output_tokens": written}}
        if not body.get("stream"):
            return self._json(200, message)
        self._stream(message, content, stop, written)

    def _stream(self, message, content, stop, written):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True

        def emit(name, **data):
            self.wfile.write(("event: %s\ndata: %s\n\n" % (name, json.dumps(dict(data, type=name)))).encode())

        emit("message_start", message=dict(message, content=[], stop_reason=None))
        for index, block in enumerate(content):
            if block["type"] == "text":
                emit("content_block_start", index=index, content_block={"type": "text", "text": ""})
                emit("content_block_delta", index=index, delta={"type": "text_delta", "text": block["text"]})
            else:
                emit("content_block_start", index=index, content_block=dict(block, input={}))
                emit("content_block_delta", index=index, delta={"type": "input_json_delta", "partial_json": json.dumps(block["input"])})
            emit("content_block_stop", index=index)
        emit("message_delta", delta={"stop_reason": stop, "stop_sequence": None}, usage={"output_tokens": written})
        emit("message_stop")
        self.wfile.flush()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port-file", required=True)
    parser.add_argument("--record")
    parser.add_argument("--script")
    parser.add_argument("--context", type=int, default=131072)
    args = parser.parse_args()
    threading.Thread(target=end_with, args=(os.getppid(),), daemon=True).start()
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    server.record, server.context, server.script = args.record, args.context, []
    if args.script:
        with open(args.script) as handle:
            server.script = json.load(handle)
    with open(args.port_file + ".tmp", "w") as handle:
        handle.write(str(server.server_address[1]))
    os.rename(args.port_file + ".tmp", args.port_file)
    server.serve_forever()


if __name__ == "__main__":
    main()
