#!/usr/bin/env python3
"""The loopback gateway `hmd local` starts for one claude session: the Anthropic Messages API, answered by local models.

It binds 127.0.0.1 only, wants a token made for this session, refuses a browser Origin that is not this machine and a Host header that
is not its own address, and logs nothing (a request line or body could carry prompt text). Python 3.7+, stdlib only.
"""
import hmac
import http.client
import json
import queue
import secrets
import select
import socket
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

from hmd_local_llama import ContextOverflow, LocalError
from hmd_local_stream import Stop

MAX_BODY = 64 * 1024 * 1024
PING_AFTER = 10.0
PING_EVERY = 10.0
LOOPBACK_NAMES = ("127.0.0.1", "localhost", "::1")


def error_body(exc):
    """(HTTP status, Anthropic error object). The over-long case is phrased the way claude recognises, so it compacts."""
    if isinstance(exc, ContextOverflow):
        message = "prompt is too long: %d tokens > %d maximum" % (exc.prompt_tokens, exc.ctx) if exc.prompt_tokens and exc.ctx else exc.message
        status, kind = 400, "invalid_request_error"
    elif isinstance(exc, LocalError):
        status, kind, message = exc.status, exc.kind, exc.message
    else:
        status, kind, message = 500, "api_error", "hmd local gateway failed: %s" % type(exc).__name__
    return status, {"type": "error", "error": {"type": kind, "message": message}}


def event(name, data):
    return ("event: %s\ndata: %s\n\n" % (name, json.dumps(data))).encode("utf-8")


def message_events(message):
    """A complete message as the event stream a streaming client expects. Only text is replayed."""
    usage = message.get("usage") if isinstance(message.get("usage"), dict) else {}
    opening = dict(message, content=[], stop_reason=None, stop_sequence=None, usage=dict(usage, output_tokens=0))
    yield event("message_start", {"type": "message_start", "message": opening})
    blocks = [block for block in message.get("content") or [] if block.get("type") == "text"]
    for index, block in enumerate(blocks):
        yield event("content_block_start", {"type": "content_block_start", "index": index, "content_block": {"type": "text", "text": ""}})
        yield event("content_block_delta", {"type": "content_block_delta", "index": index, "delta": {"type": "text_delta", "text": block.get("text", "")}})
        yield event("content_block_stop", {"type": "content_block_stop", "index": index})
    delta = {"stop_reason": message.get("stop_reason") or "end_turn", "stop_sequence": message.get("stop_sequence")}
    yield event("message_delta", {"type": "message_delta", "delta": delta, "usage": {"output_tokens": usage.get("output_tokens", 0)}})
    yield event("message_stop", {"type": "message_stop"})


def _own_origin(origin):
    try:
        parts = urlsplit(origin)
        return parts.scheme in ("http", "https") and parts.hostname in LOOPBACK_NAMES
    except ValueError:
        return False


class _Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "hmd-local"
    sys_version = ""

    def log_message(self, format, *args):
        """Nothing is logged: a request line or body could carry prompt text."""
        return None

    def _send_json(self, status, payload):
        data = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)
        self.close_connection = True

    def _refuse(self, status, kind, message):
        self._send_json(status, {"type": "error", "error": {"type": kind, "message": message}})

    def _allowed(self):
        origin = self.headers.get("Origin")
        if origin is not None and not _own_origin(origin):
            self._refuse(403, "permission_error", "foreign Origin refused")
            return False
        if self.headers.get("Host", "") not in self.server.own_hosts:
            self._refuse(403, "permission_error", "unexpected Host header")
            return False
        token = self.server.token.encode("utf-8")
        bearer = self.headers.get("Authorization", "").encode("utf-8", "replace")
        key = self.headers.get("x-api-key", "").encode("utf-8", "replace")
        if not (hmac.compare_digest(bearer, b"Bearer " + token) or hmac.compare_digest(key, token)):
            self._refuse(401, "authentication_error", "this gateway needs the token of its own session")
            return False
        return True

    def do_GET(self):
        if self._allowed():
            self._refuse(404, "not_found_error", "no such route")

    def do_POST(self):
        if not self._allowed():
            return
        path = urlsplit(self.path).path
        if path not in ("/v1/messages", "/v1/messages/count_tokens"):
            self._refuse(404, "not_found_error", "no such route")
            return
        length = self.headers.get("Content-Length", "")
        if not length.isdigit() or not 0 < int(length) <= MAX_BODY:
            self._refuse(411, "invalid_request_error", "a Content-Length up to %d bytes is required" % MAX_BODY)
            return
        try:
            body = json.loads(self.rfile.read(int(length)).decode("utf-8"))
        except ValueError:
            body = None
        if not isinstance(body, dict) or not isinstance(body.get("messages"), list):
            self._refuse(400, "invalid_request_error", "the body must be a JSON object with a messages list")
            return
        try:
            if path.endswith("count_tokens"):
                self._count(body)
            else:
                self._messages(body)
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True

    def _count(self, body):
        try:
            self._send_json(200, self.server.engine.count_tokens(body, []))
        except LocalError as exc:
            self._send_json(*error_body(exc))

    def _start_stream(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True

    def _write(self, data):
        self.wfile.write(data)
        self.wfile.flush()

    def _watch(self, stop, done):
        """Stop the models' work on this request as soon as the client hangs up: a busy slot holds up every request behind it."""
        while not done.wait(0.1):
            try:
                if select.select([self.connection], [], [], 0)[0] and not self.connection.recv(1, socket.MSG_PEEK):
                    break
            except (OSError, ValueError):
                break
        else:
            return
        stop.stop()

    def _messages(self, body):
        stop, done = Stop(), threading.Event()
        threading.Thread(target=self._watch, args=(stop, done), daemon=True).start()
        try:
            self._answer(body, stop)
        except BaseException:
            stop.stop()  # a write to the client failed: the models need not go on
            raise
        finally:
            done.set()

    def _answer(self, body, stop):
        """Answer a /v1/messages request. While the models work, a streaming client gets pings so that it does not give up."""
        stream = bool(body.get("stream"))
        outcome = queue.Queue()

        def work():
            try:
                outcome.put((None, self.server.engine.handle(body, stream, [], stop)))
            except Exception as exc:  # every failure has to reach the client as an error, never as a hung request
                outcome.put((exc, None))

        threading.Thread(target=work, daemon=True).start()
        started = False
        while True:
            try:
                error, result = outcome.get(timeout=self.server.ping_every if started else self.server.ping_after)
                break
            except queue.Empty:
                if stream:
                    if not started:
                        self._start_stream()
                        started = True
                    self._write(event("ping", {"type": "ping"}))
        if error is not None:
            status, payload = error_body(error)
            if started:
                self._write(event("error", payload))
            else:
                self._send_json(status, payload)
            return
        kind, reply = result
        if kind == "stream":
            self._pipe(reply, started)
        elif not stream:
            self._send_json(200, reply)
        else:
            if not started:
                self._start_stream()
            for chunk in message_events(reply):
                self._write(chunk)

    def _pipe(self, reply, started):
        """Copy the model's event stream to the client as it arrives, closing the model's side if the client goes away."""
        response, connection = reply
        try:
            if not started:
                self._start_stream()
            while True:
                try:
                    chunk = response.read1(65536)
                except (OSError, http.client.HTTPException):
                    self._write(event("error", error_body(LocalError("the local server stopped mid-answer"))[1]))
                    break
                if not chunk:
                    break
                self._write(chunk)
        finally:
            response.close()
            connection.close()


class _Server(ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        """A traceback on the terminal would garble claude's screen; the client already sees its connection end."""
        return None


class Gateway(object):
    def __init__(self, engine, ping_after=PING_AFTER, ping_every=PING_EVERY):
        self.token = secrets.token_urlsafe(32)
        self.server = _Server(("127.0.0.1", 0), _Handler)
        port = self.server.server_address[1]
        self.server.engine = engine
        self.server.token = self.token
        self.server.ping_after = ping_after
        self.server.ping_every = ping_every
        self.server.own_hosts = frozenset("%s:%d" % (host, port) for host in ("127.0.0.1", "localhost", "[::1]"))
        self.url = "http://127.0.0.1:%d" % port
        self._thread = threading.Thread(target=self.server.serve_forever, daemon=True)

    def start(self):
        self._thread.start()

    def stop(self):
        self.server.shutdown()
        self.server.server_close()
