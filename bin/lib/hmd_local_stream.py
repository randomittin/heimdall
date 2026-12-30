#!/usr/bin/env python3
"""Reading one local model's streamed answer, holding its start back while another model could still replace it. Python 3.7+, stdlib only.

While nothing has been shown, another model can still take over, so every failure of this one is a Failed. After that the rest is
passed on as it arrives, and a stream that breaks is an OSError the gateway reports inside the client's stream. When no other model
could take over, nothing is held, timed or checked: the reply reaches the client as it comes.
"""
import collections
import contextlib
import http.client
import json
import re
import socket
import threading
import time

from hmd_local_checks import unusable
from hmd_local_llama import GENERATE_TIMEOUT, LocalError

# A tool session's answer is held until this much text and tool input has arrived (or the answer ends): a short preamble and the call
# after it are then still replaceable. Thinking is shown at once, and from then on nothing is replaced.
HOLD_TOOL_CHARS = 240
_END_OF_EVENT = re.compile(br"\r?\n\r?\n")


# When a held stream starts to be shown: each takes the Answer so far.
def whole(answer):
    return False


def first_token(answer):
    return answer.spoke


def session(answer):
    return answer.thought or answer.chars + answer.typed >= HOLD_TOOL_CHARS


def plain(answer):
    return answer.thought or answer.chars > 0


def visible_text(answer):
    return answer.chars > 0


class Failed(LocalError):
    """A model gave no usable answer, and nothing of it has reached the client."""


class Unusable(Failed):
    """A complete reply that cannot be used as it is. It is kept: `reply` is what the client gets when no other model does better."""

    def __init__(self, problem):
        Failed.__init__(self, problem)
        self.reply = None


def _shut(sock):
    with contextlib.suppress(OSError):
        sock.shutdown(socket.SHUT_RDWR)


class Stop(object):
    """The sockets a request holds open to the models, shut from another thread: its client went away, or a first token is overdue."""

    def __init__(self, parent=None):
        self.stopped = False
        self._parent = parent
        self._socks = []
        self._after = []
        self._lock = threading.Lock()

    def add(self, sock):
        if self._parent is not None:
            self._parent.add(sock)
        with self._lock:
            self._socks.append(sock)
            late = self.stopped
        if late:
            _shut(sock)

    def after(self, call):
        """Run `call` once this is stopped, at once if it already is."""
        with self._lock:
            if not self.stopped:
                self._after.append(call)
                return
        call()

    def stop(self):
        with self._lock:
            self.stopped = True
            socks, after, self._after = list(self._socks), self._after, []
        for sock in socks:
            _shut(sock)
        for call in after:
            call()


class Turns(object):
    """Our own calls to each model, oldest first. llama-server works through them in turn, so waiting behind one is not slowness:
    only the oldest is timed for its first token, and not while a later one is answering."""

    def __init__(self):
        self._calls = collections.defaultdict(list)
        self._lock = threading.Lock()

    def join(self, model, call):
        with self._lock:
            self._calls[model].append(call)

    def leave(self, model, call):
        with self._lock:
            if call in self._calls[model]:
                self._calls[model].remove(call)

    def due(self, model, call):
        """Whether the server should be working on `call` now."""
        with self._lock:
            calls = self._calls[model]
            return bool(calls) and calls[0] is call and not any(other.answer.spoke for other in calls[1:])


class Answer(object):
    """A message put together from the event stream as it arrives."""

    def __init__(self):
        self.message = {"id": "msg_local", "type": "message", "role": "assistant", "content": [], "stop_reason": None,
                        "stop_sequence": None, "usage": {}}
        self.done = False  # message_stop arrived
        self.error = None  # the stream said it failed
        self.spoke = False  # a first token arrived
        self.thought = False  # some of it was thinking
        self.chars = 0  # of text a person would see
        self.typed = 0  # characters of tool input
        self._pending = b""
        self._blocks = {}  # event index -> content block
        self._inputs = {}  # event index -> the tool input's JSON so far

    def feed(self, data):
        self._pending += data
        while True:
            end = _END_OF_EVENT.search(self._pending)
            if not end:
                return
            event, self._pending = self._pending[:end.start()], self._pending[end.end():]
            payload = b"\n".join(line[5:].strip() for line in event.splitlines() if line.startswith(b"data:"))
            try:
                item = json.loads(payload.decode("utf-8"))
            except ValueError:
                continue  # a comment or an event without data
            if isinstance(item, dict):
                self._take(item)

    def readable(self):
        """The message, with unreadable tool input as {}: the client answers that with a validation error the model can correct."""
        for block in self.message["content"]:
            if block.get("type") == "tool_use" and not isinstance(block.get("input"), dict):
                block["input"] = {}
        return self.message

    def _take(self, item):
        kind, index = item.get("type"), item.get("index")
        if kind == "error" or "error" in item:
            detail = item.get("error")
            self.error = str((detail.get("message") if isinstance(detail, dict) else detail) or "an error in its stream")
        elif kind == "message_start":
            start = item.get("message") or {}
            self.message.update({key: value for key, value in start.items() if key != "content"})
        elif kind == "content_block_start":
            block = dict(item.get("content_block") or {})
            self._blocks[index] = block
            self.message["content"].append(block)
            if block.get("type") == "tool_use":
                block.setdefault("input", {})
                self.spoke = True
        elif kind == "content_block_delta" and index in self._blocks:
            self._delta(index, self._blocks[index], item.get("delta") or {})
        elif kind == "content_block_stop" and self._inputs.get(index, "").strip():  # none at all: a call without arguments
            try:
                self._blocks[index]["input"] = json.loads(self._inputs[index])
            except ValueError:
                self._blocks[index]["input"] = None  # unreadable: the call check says so
        elif kind == "message_delta":
            delta = item.get("delta") or {}
            self.message.update(stop_reason=delta.get("stop_reason"), stop_sequence=delta.get("stop_sequence"))
            self.message["usage"] = dict(self.message.get("usage") or {}, **(item.get("usage") or {}))
        elif kind == "message_stop":
            self.done = True

    def _delta(self, index, block, delta):
        if delta.get("type") == "input_json_delta":
            piece = delta.get("partial_json") or ""
            self._inputs[index] = self._inputs.get(index, "") + piece
            self.typed += len(piece)
        else:
            key = {"text_delta": "text", "thinking_delta": "thinking", "signature_delta": "signature"}.get(delta.get("type"))
            piece = str(delta.get(key) or "") if key else ""
            if key:
                block[key] = str(block.get(key) or "") + piece
            if key == "text":
                self.chars += len(piece.strip())
            self.thought = self.thought or (key == "thinking" and bool(piece))
        self.spoke = self.spoke or bool(piece)


class Guard(object):
    """One call of one model. open() reads the start of its stream; read1() and close() then stand for the http response's.

    `limit`: the seconds it may take to its first token, and between tokens. None: it is waited for as long as the server takes.
    `give_up`: asked when the first token is overdue whether this call may be given up on (None: it may).
    """

    def __init__(self, turns, model, body, limit, stop=None, give_up=None):
        self.model, self.body, self.limit = model, body, limit
        self._give_up = give_up
        self.line = Stop(stop)
        self.late = False  # the first token did not come in time
        self.answer = Answer()
        self.response = self.connection = None
        self._turns = turns
        self._held = []
        self._settled = threading.Event()  # a first token came, or the call is over
        turns.join(model, self)
        if stop is not None:
            stop.after(self._over)  # a client that is gone may never read this: its turn must not outlive it
        if limit is not None:
            threading.Thread(target=self._time_first_token, daemon=True).start()

    def _time_first_token(self):
        since = None
        while not self._settled.wait(0.05):
            if not self._turns.due(self.model, self):
                since = None
                continue
            since = since or time.monotonic()
            if time.monotonic() - since >= self.limit:
                if self._give_up is not None and not self._give_up():
                    self.limit = None  # it is the one waited for: neither its start nor a pause in it is timed
                    return
                self.late = True
                self.line.stop()
                return

    def _overdue(self):
        return "no first token within %gs" % self.limit

    def _over(self):
        self._settled.set()
        self._turns.leave(self.model, self)

    def send(self, client, payload):
        """Ask the server. Raises what client.stream raises, or Failed when the first token is overdue before any answer."""
        try:
            self.response, self.connection = client.stream(payload, GENERATE_TIMEOUT, self.line)
        except BaseException as exc:
            self._over()
            if self.late and isinstance(exc, LocalError):
                raise Failed(self._overdue())
            raise
        return self

    def _feed(self, chunk):
        spoke = self.answer.spoke
        self.answer.feed(chunk)
        if self.answer.spoke and not spoke:
            self._settled.set()
            sock = getattr(self.connection, "hmd_sock", None)
            if sock is not None and self.limit is not None:
                sock.settimeout(self.limit)  # from here on: between tokens
        if self.answer.done:
            self._over()

    def _chunk(self):
        try:
            chunk, broke = self.response.read1(65536), None
        except socket.timeout:
            raise Failed("it said nothing for %gs" % (self.limit or GENERATE_TIMEOUT))
        except (OSError, http.client.HTTPException) as exc:
            chunk, broke = b"", "it stopped mid-answer (%s)" % type(exc).__name__
        if not chunk:
            raise Failed(self._overdue() if self.late else broke or "it closed the stream before its answer ended")
        return chunk

    def open(self, ready, check=True):
        """Read until ready(answer) says enough has come to be shown, or the answer is complete. A complete answer is checked, unless
        `check` is False, before any of it is shown. Raises Failed, or Unusable for a complete answer that cannot be used."""
        while not self.answer.done:
            chunk = self._chunk()
            self._held.append(chunk)
            self._feed(chunk)
            if self.answer.error:
                raise Failed("its stream reported: %s" % self.answer.error)
            if not self.answer.done and ready(self.answer):
                break
        else:
            problem = unusable(self.answer.message, self.body) if check else None
            if problem:
                raise Unusable(problem)
        return self

    def read1(self, size=65536):
        """The held start, then whatever comes. A stream that ends early raises OSError: the client already has part of the answer."""
        if self._held:
            return self._held.pop(0)
        chunk = self.response.read1(size)
        if chunk:
            self._feed(chunk)
        elif not self.answer.done:
            raise OSError("the local server ended the stream early")
        return chunk

    def close(self):
        self._over()
        if self.response is not None:
            self.response.close()
