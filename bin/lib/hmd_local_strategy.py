#!/usr/bin/env python3
"""Which local model answers, for `hmd local`. Python 3.7+, stdlib only.

A request with tools goes to ONE model (tool calls are never merged), and the choice sticks to the conversation: switching models
makes the new one read the whole prompt again. A request without tools is judged easy or hard: easy goes to the fast model, hard to
both, and when the judge says they disagree the strong model, at high effort, reads both and writes the answer. A request too long for
the strong model stays on the fast one.

The strategy is local.json's, or the one a phone chose for this session: the file HMD_LOCAL_STRATEGY_FILE names (one word, written by the
launcher) is read for every request, and a change also forgets which model each conversation sticks to.
"""
import collections
import hashlib
import json
import os
import re
import threading

from hmd_local_llama import STRATEGIES, ContextOverflow, LocalError

HARD_QUESTION = ("Does answering this request correctly need careful multi-step reasoning or calculation, "
                 "rather than simple recall or a one-step answer?")
AGREE_QUESTION = "Do answer A and answer B reach the same conclusion?"
AGREE_CUT = 0.5
# What a failed judge call counts as. A judge that cannot answer never fails the request: the prompt is treated as hard, and two
# drafts (being below AGREE_CUT) as disagreeing.
JUDGE_FAILED = -1.0
JUDGE_STATE_CHARS = 8000
DRAFT_CHARS = 6000
OUTPUT_RESERVE = 4096
PIN_LIMIT = 256
EFFORTS = ("low", "high")
_REMINDER = re.compile(r"<system-reminder>.*?</system-reminder>", re.DOTALL)


def clip(text, limit, head_share=2.0 / 3):
    """text cut to about `limit` characters, keeping its start and its end."""
    if len(text) <= limit:
        return text
    head = int(limit * head_share)
    return text[:head] + "\n[...]\n" + text[len(text) - (limit - head):]


def message_text(message):
    content = message.get("content") if isinstance(message, dict) else None
    if isinstance(content, str):
        return content
    if not isinstance(content, list):
        return ""
    return "\n".join(str(block.get("text") or "") for block in content if isinstance(block, dict) and block.get("type") == "text")


def request_text(message):
    """What the person asked: the message's text without the harness's system-reminder blocks, unless that leaves nothing."""
    raw = message_text(message)
    return _REMINDER.sub("", raw).strip() or raw.strip()


def chosen_strategy():
    """The strategy in the file HMD_LOCAL_STRATEGY_FILE names; None when there is none, or when it holds anything but one of STRATEGIES."""
    try:
        with open(os.environ.get("HMD_LOCAL_STRATEGY_FILE") or os.devnull, "rb") as handle:
            word = handle.read(64).decode("ascii", "replace").strip()
    except OSError:
        return None
    return word if word in STRATEGIES else None


def _user_messages(body):
    return [item for item in body.get("messages") or [] if isinstance(item, dict) and item.get("role") == "user"]


def conversation_key(body):
    users = _user_messages(body)
    return hashlib.sha256(request_text(users[0]).encode("utf-8", "replace")).hexdigest() if users else None


def is_tool_request(body):
    if body.get("tools"):
        return True
    for message in body.get("messages") or []:
        content = message.get("content") if isinstance(message, dict) else None
        if isinstance(content, list) and any(isinstance(block, dict) and block.get("type") in ("tool_use", "tool_result") for block in content):
            return True
    return False


def has_history(body):
    return any(isinstance(item, dict) and item.get("role") == "assistant" for item in body.get("messages") or [])


def estimate_tokens(body):
    """A low estimate (four characters a token), used only to skip a model that clearly cannot hold the request."""
    return len(json.dumps([body.get("system"), body.get("messages"), body.get("tools")], ensure_ascii=False)) // 4


def prepared(body, model, stream):
    """The request as sent to `model`: a reasoning effort the chat templates would reject is dropped."""
    sent = dict(body, model=model, stream=stream)
    settings = sent.get("output_config")
    if isinstance(settings, dict) and settings.get("effort") not in (None,) + EFFORTS:
        settings = {key: value for key, value in settings.items() if key != "effort"}
        if settings:
            sent["output_config"] = settings
        else:
            del sent["output_config"]
    return sent


def answer_text(message):
    content = message.get("content") if isinstance(message, dict) else None
    blocks = content if isinstance(content, list) else []
    return "".join(str(block.get("text") or "") for block in blocks if isinstance(block, dict) and block.get("type") == "text").strip()


def arbitration(body, drafts, stream, model):
    """The original request with both drafts appended to its last user message, at high effort. The shared prefix stays cached."""
    note = ("\n\nTwo draft answers to this request follow. They do not reach the same conclusion. Work out which is right, or whether "
            "both are wrong, and reply with only the final answer to the request.\n\n<draft_1>\n%s\n</draft_1>\n\n<draft_2>\n%s\n</draft_2>"
            % tuple(clip(draft, DRAFT_CHARS, 0.5) for draft in drafts))
    messages = [dict(item) for item in body.get("messages") or []]
    for message in reversed(messages):
        if message.get("role") == "user":
            content = message.get("content")
            message["content"] = content + note if isinstance(content, str) else list(content or []) + [{"type": "text", "text": note}]
            break
    sent = prepared(dict(body, messages=messages), model, stream)
    sent.pop("thinking", None)
    sent.pop("output_config", None)
    sent["extra_params"] = {"chat_template_kwargs": {"reasoning_effort": "high"}}
    return sent


class Engine(object):
    """Answers requests with the models one llama-server serves. Safe to call from several threads."""

    def __init__(self, config, client):
        self.config = config
        self.client = client
        self._lock = threading.Lock()
        self._pins = collections.OrderedDict()
        self._chosen = None
        self._learned_ctx = {}
        self.hints = {}  # setup problems met on the way, once each, in order

    # -- models ---------------------------------------------------------------

    def name(self, role):
        return self.config["roles"][role]

    def _model_for(self, role, served, notes):
        """The configured model of the fast or strong role, or the other one when the server does not serve it."""
        wanted, other = self.name(role), self.name("strong" if role == "fast" else "fast")
        if wanted in served:
            return wanted
        if other in served:
            notes.append("the %s model %r is not served; using %r" % (role, wanted, other))
            return other
        raise LocalError("neither %r nor %r is served by %s" % (wanted, other, self.client.base_url))

    def _fits(self, model, served, body):
        ctx = self._learned_ctx.get(model) or served.get(model)
        return not ctx or estimate_tokens(body) + OUTPUT_RESERVE <= ctx

    def _fit(self, model, served, body, notes):
        """A request too long for `model` goes to the fast model, which holds more."""
        fast = self.name("fast")
        if model != fast and fast in served and not self._fits(model, served, body):
            notes.append("too long for %r; using %r" % (model, fast))
            return fast
        return model

    def _judge(self, served, key, question, state, notes):
        """The judge's probability, None when the server does not serve a judge, JUDGE_FAILED when its call fails."""
        judge = self.name("judge")
        if judge not in served:
            notes.append("the judge model %r is not served" % judge)
            return None
        try:
            return self.client.noul(judge, key, question, clip(state, JUDGE_STATE_CHARS))
        except LocalError as exc:
            hint = "the judge %r failed: %s" % (judge, exc.message)
            if "batch size" in exc.message:
                hint = "the judge %r refused its input: raise ubatch-size on llama-server (default 512; 8192, with batch-size 8192, works)" % judge
            notes.append(hint)
            self.hints[hint] = True
            return JUDGE_FAILED

    def _hard_role(self, served, text, notes):
        """'strong' when the judge calls the request hard or cannot answer; 'fast' when it calls it easy, or when there is no judge."""
        probability = self._judge(served, "hard", HARD_QUESTION, "User request: " + text, notes)
        if probability is None:
            return "fast"
        if probability == JUDGE_FAILED:
            return "strong"
        hard = probability >= self.config["threshold"]
        notes.append("judged %s (%.2f)" % ("hard" if hard else "easy", probability))
        return "strong" if hard else "fast"

    # -- stickiness -----------------------------------------------------------

    def _current(self, key):
        """(strategy, pins, the model conversation `key` sticks to) for one request. A new strategy starts a new table of pins, so an answer
        still being written under the old one cannot pin its conversation to the old model again."""
        chosen = chosen_strategy()
        with self._lock:
            if chosen and chosen != (self._chosen or self.config["strategy"]):
                self._pins = collections.OrderedDict()
            self._chosen = chosen or self._chosen
            return self._chosen or self.config["strategy"], self._pins, self._pins.get(key)

    def _pin(self, pins, key, model):
        if key is None:
            return
        with self._lock:
            pins[key] = model
            pins.move_to_end(key)
            while len(pins) > PIN_LIMIT:
                pins.popitem(last=False)

    # -- answering ------------------------------------------------------------

    def _send(self, model, body, stream, served, notes, pins=None):
        """One model answers. A context overflow moves the request to the fast model. With `pins` the conversation sticks to the one that answered."""
        try:
            reply = self._call(model, body, stream)
        except ContextOverflow as exc:
            if exc.ctx:
                self._learned_ctx[model] = exc.ctx
            fast = self.name("fast")
            if model == fast or fast not in served:
                raise
            notes.append("too long for %r; using %r" % (model, fast))
            model = fast
            reply = self._call(model, body, stream)
        if pins is not None:
            self._pin(pins, conversation_key(body), model)
        notes.append("answered by %s" % model)
        return reply

    def _call(self, model, body, stream):
        if stream:
            return "stream", self.client.stream(prepared(body, model, True))
        return "message", self.client.message(prepared(body, model, False))

    def handle(self, body, stream, notes):
        """("message", dict) or ("stream", (response, connection)). `notes` collects what happened, for the person at a terminal."""
        served = self.client.models()
        strategy, pins, pin = self._current(conversation_key(body))
        tools = is_tool_request(body)
        if pin in served and (tools or has_history(body)):
            return self._send(self._fit(pin, served, body, notes), body, stream, served, notes, pins)
        if strategy in ("fast", "strong"):
            model = self._fit(self._model_for(strategy, served, notes), served, body, notes)
            return self._send(model, body, stream, served, notes, pins if tools else None)
        if tools:
            users = _user_messages(body)
            role = self._hard_role(served, request_text(users[0]) if users else "", notes)
            model = self._fit(self._model_for(role, served, notes), served, body, notes)
            return self._send(model, body, stream, served, notes, pins)
        users = _user_messages(body)
        role = self._hard_role(served, request_text(users[-1]) if users else "", notes)
        if role == "fast" or strategy == "route":
            model = self._fit(self._model_for(role, served, notes), served, body, notes)
            return self._send(model, body, stream, served, notes)
        return self._ensemble(body, stream, served, notes)

    def _ensemble(self, body, stream, served, notes):
        fast, strong = self._model_for("fast", served, notes), self._model_for("strong", served, notes)
        if fast == strong or not self._fits(strong, served, body):
            model = self._fit(strong, served, body, notes)
            return self._send(model, body, stream, served, notes)
        drafts, failures = self._candidates(body, (fast, strong), notes)
        if failures:
            survivors = [model for model in (strong, fast) if model in drafts]
            if not survivors:
                raise failures[0]
            notes.append("answered by %s" % survivors[0])
            return "message", drafts[survivors[0]]
        users = _user_messages(body)
        state = "User request: %s\n\nAnswer A: %s\n\nAnswer B: %s" % (
            clip(request_text(users[-1]) if users else "", 2000),
            clip(answer_text(drafts[fast]), 2900, 0.5), clip(answer_text(drafts[strong]), 2900, 0.5))
        same = self._judge(served, "agree", AGREE_QUESTION, state, notes)
        if same is not None and same >= AGREE_CUT:
            notes.append("%s and %s agree (%.2f); answered by %s" % (fast, strong, same, strong))
            return "message", drafts[strong]
        sent = arbitration(body, (answer_text(drafts[fast]), answer_text(drafts[strong])), stream, strong)
        try:
            reply = ("stream", self.client.stream(sent)) if stream else ("message", self.client.message(sent))
        except LocalError as exc:
            notes.append("arbitration on %r failed (%s); answered by its first draft" % (strong, exc.message))
            return "message", drafts[strong]
        notes.append("%s and %s disagree; arbitrated by %s" % (fast, strong, strong))
        return reply

    def _candidates(self, body, models, notes):
        """Each model's complete answer, asked in parallel: ({model: message}, [errors])."""
        drafts, failures = {}, []

        def ask(model):
            try:
                message = self.client.message(prepared(body, model, False))
                if not answer_text(message):
                    raise LocalError("%r gave no answer text (stop reason %r)" % (model, message.get("stop_reason")))
                drafts[model] = message
            except LocalError as exc:
                notes.append("%s failed: %s" % (model, exc.message))
                failures.append(exc)

        workers = [threading.Thread(target=ask, args=(model,), daemon=True) for model in models]
        for worker in workers:
            worker.start()
        for worker in workers:
            worker.join()
        return drafts, failures

    def count_tokens(self, body, notes):
        served = self.client.models()
        pin = self._current(conversation_key(body))[2]
        model = pin if pin in served else self._model_for("fast", served, notes)
        return self.client.message(dict(prepared(body, model, False)), "/v1/messages/count_tokens")
