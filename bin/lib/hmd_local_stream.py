#!/usr/bin/env python3
"""Reading one local model's streamed answer, holding its start back until it is worth showing. Python 3.7+, stdlib only.

While nothing has been shown, another model can still take over, so every failure of this one is a Failed. After that the rest is
passed on as it arrives, and a stream that breaks is an OSError the gateway reports inside the client's stream.
"""
import http.client
import json
import re
import socket
import time

from hmd_local_checks import unusable
from hmd_local_llama import LocalError

# A tool session's text is held until this much of it has arrived (or the answer ends): a short preamble and the call after it are
# then still replaceable. Any other request is passed on from its first words.
HOLD_TOOL_CHARS = 240
_END_OF_EVENT = re.compile(br"\r?\n\r?\n")


class Failed(LocalError):
    """A model gave no usable answer, and nothing of it has reached the client."""


class Answer(object):
    """A message put together from the event stream as it arrives."""

    def __init__(self):
        self.message = {"id": "msg_local", "type": "message", "role": "assistant", "content": [], "stop_reason": None,
                        "stop_sequence": None, "usage": {}}
        self.done = False  # message_stop arrived
        self.error = None  # the stream said it failed
        self.spoke = False  # a first token arrived
        self.tool_seen = False
        self.chars = 0  # of text a person would see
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
                self.tool_seen = self.spoke = True
        elif kind == "content_block_delta" and index in self._blocks:
            self._delta(index, self._blocks[index], item.get("delta") or {})
        elif kind == "content_block_stop" and index in self._inputs:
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
        else:
            key = {"text_delta": "text", "thinking_delta": "thinking", "signature_delta": "signature"}.get(delta.get("type"))
            piece = str(delta.get(key) or "") if key else ""
            if key:
                block[key] = str(block.get(key) or "") + piece
            if key == "text":
                self.chars += len(piece.strip())
        self.spoke = self.spoke or bool(piece)


class Guard(object):
    """One model's stream. open() reads its start; read1() and close() then stand for the http response's."""

    def __init__(self, response, connection, body, limit, deadline):
        self.response = response
        self.connection = connection
        self.body = body
        self.limit = limit  # seconds without a token
        self.deadline = deadline  # for the first one
        self.answer = Answer()
        self._held = []

    def _wait(self, seconds):
        sock = getattr(self.connection, "hmd_sock", None)
        if sock is not None:
            sock.settimeout(max(seconds, 0.01))

    def _chunk(self):
        left = self.limit if self.answer.spoke else self.deadline - time.monotonic()
        quiet = "it said nothing for %gs" % self.limit if self.answer.spoke else "no first token within %gs" % self.limit
        if left <= 0:
            raise Failed(quiet)
        self._wait(left)
        try:
            chunk = self.response.read1(65536)
        except socket.timeout:
            raise Failed(quiet)
        except (OSError, http.client.HTTPException) as exc:
            raise Failed("it stopped mid-answer (%s)" % type(exc).__name__)
        if not chunk:
            raise Failed("it closed the stream before its answer ended")
        return chunk

    def open(self, hold):
        """Read until `hold` characters of text are in, or the answer is complete; hold None: always the whole answer. Raises Failed."""
        while not self.answer.done:
            chunk = self._chunk()
            self._held.append(chunk)
            self.answer.feed(chunk)
            if self.answer.error:
                raise Failed("its stream reported: %s" % self.answer.error)
            if hold is not None and not self.answer.tool_seen and self.answer.chars >= hold:
                self._wait(self.limit)
                return self
        problem = unusable(self.answer.message, self.body)
        if problem:
            raise Failed(problem)
        self._wait(self.limit)
        return self

    def read1(self, size=65536):
        """The held start, then whatever comes. A stream that ends early raises OSError: the client already has part of the answer."""
        if self._held:
            return self._held.pop(0)
        chunk = self.response.read1(size)
        if chunk:
            self.answer.feed(chunk)
        elif not self.answer.done:
            raise OSError("the local server ended the stream early")
        return chunk

    def close(self):
        self.response.close()
