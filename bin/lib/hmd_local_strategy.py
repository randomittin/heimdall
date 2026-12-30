#!/usr/bin/env python3
"""Which local model answers, for `hmd local`. Python 3.7+, stdlib only.

A request with tools goes to ONE model (tool calls are never merged), and the choice sticks to the conversation: switching models
makes the new one read the whole prompt again. A request without tools is judged easy or hard: easy goes to the fast model, hard to
both, and when the judge says they disagree the strong model, at high effort, reads both and writes the answer. A request too long for
the strong model stays on the fast one. waterfall instead lets the fast model answer first and asks the strong one, at high effort,
only when that answer is doubtful: see hmd_local_checks, then the judge.

In every strategy a model that fails (error, hang, no first token in time, crash, empty answer, bad tool call) is replaced by the
other one, once per request, while nothing of its answer has reached the client; a pinned conversation returns to its model at the next
request. Nothing is ever sent anywhere but base_url.

The strategy is local.json's, or the one a phone chose for this session: the file HMD_LOCAL_STRATEGY_FILE names (one word, written by the
launcher) is read for every request, and a change also forgets which model each conversation sticks to.
"""
import collections
import hashlib
import json
import os
import re
import threading
import time

from hmd_local_checks import answer_text, doubt
from hmd_local_llama import STRATEGIES, ContextOverflow, LocalError, ServerDown
from hmd_local_stream import Guard, Turns, Unusable, first_token, plain, session, visible_text, whole

HARD_QUESTION = ("Does answering this request correctly need careful multi-step reasoning or calculation, "
                 "rather than simple recall or a one-step answer?")
AGREE_QUESTION = "Do answer A and answer B reach the same conclusion?"
AGREE_CUT = 0.5
CONSISTENT_QUESTION = "Is the answer consistent with the question and with its own working: every condition met, nothing contradicted?"
CONSISTENT_CUT = 0.5
# waterfall's cap on a draft when the strong model can take over. Measured 2026-12-30: the longest right low-effort answer of 67 took
# 9677 tokens; a draft that runs past this is asked of the strong model instead of being waited out.
DRAFT_MAX_TOKENS = 12288
REPEATS = 3  # the same failing command, or the same error, before the strong model is consulted
ADVICE_PROMPT = ("A coding agent is stuck: this has now failed %d times. In at most 120 words, say what is most likely wrong and what to "
                 "try next. Reply with the advice only.\n\nCall:\n%s\n\nError:\n%s")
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
    """A safe estimate (three bytes a token, so CJK text is not counted short), used to skip a model that cannot hold the request."""
    text = json.dumps([body.get("system"), body.get("messages"), body.get("tools")], ensure_ascii=False)
    return len(text.encode("utf-8", "replace")) // 3


def _silent(reply):
    """Whether a reply has ended with no text in it (the model only thought)."""
    kind, made = reply
    if kind == "message":
        return not answer_text(made)
    return made[0].answer.done and not made[0].answer.chars


def _drop(reply):
    if reply[0] == "stream":
        for part in reply[1]:
            part.close()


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


def at_effort(body, model, stream, effort):
    """The request as sent to `model` with the reasoning effort set, whatever the client asked for."""
    sent = prepared(body, model, stream)
    sent.pop("thinking", None)
    sent.pop("output_config", None)
    sent["extra_params"] = {"chat_template_kwargs": {"reasoning_effort": effort}}
    return sent


def failing_again(body):
    """(times, call, error) when the last tool result is a failure whose call or error has now come REPEATS times, else None."""
    calls, seen, latest = {}, collections.Counter(), []
    messages = body.get("messages") or []
    for position, message in enumerate(messages):
        content = message.get("content") if isinstance(message, dict) else None
        for block in content if isinstance(content, list) else []:
            if not isinstance(block, dict):
                continue
            if block.get("type") == "tool_use":
                calls[block.get("id")] = "%s %s" % (block.get("name"), json.dumps(block.get("input"), sort_keys=True))
            elif block.get("type") == "tool_result" and block.get("is_error"):
                call = calls.get(block.get("tool_use_id"), "")
                error = message_text(block) or str(block.get("content") or "")
                keys = ("call " + call, "error " + re.sub(r"\d+", "N", error[:400]))
                seen.update(keys)
                if position == len(messages) - 1:
                    latest.append((keys, call, error))
    for keys, call, error in latest:
        times = max(seen[key] for key in keys)
        if times >= REPEATS:
            return times, keys, call, error
    return None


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
    return at_effort(dict(body, messages=messages), model, stream, "high")


class Engine(object):
    """Answers requests with the models one llama-server serves. Safe to call from several threads."""

    def __init__(self, config, client):
        self.config = config
        self.client = client
        self._lock = threading.Lock()
        self._pins = collections.OrderedDict()
        self._chosen = None
        self._learned_ctx = {}
        self._consulted = collections.OrderedDict()
        self.hints = {}  # setup problems and takeovers met on the way, once each, in order
        client.judge_timeout = config["judge_seconds"]
        self._turns = Turns()  # our calls in flight, per model
        self._request = threading.local()  # .stop: shut when the request's client is gone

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
        ctx = self._ctx(model, served)
        return not ctx or estimate_tokens(body) + OUTPUT_RESERVE <= ctx

    def _ctx(self, model, served):
        return self._learned_ctx.get(model) or served.get(model)

    def _say(self, notes, text):
        """A note that is also said after a session, where notes go nowhere."""
        notes.append(text)
        self.hints[text] = True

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

    def _send(self, model, body, stream, served, notes, pins=None, payload=None):
        """One model answers; one that fails is replaced by the other. A context overflow moves the request to the fast model. With
        `pins` the conversation belongs to the model it was given: a takeover does not move it, an overflow does."""
        home, refused = model, None
        try:
            try:
                reply = self._first(model, body, stream, served, payload)
            except ContextOverflow as exc:
                if exc.ctx:
                    self._learned_ctx[model] = exc.ctx
                fast = self.name("fast")
                if model == fast or fast not in served:
                    raise
                notes.append("too long for %r; using %r" % (model, fast))
                refused, model, home = model, fast, fast
                reply = self._first(model, body, stream, served, refused=refused)
        except (ContextOverflow, ServerDown):
            raise  # claude compacts, or there is no server for either model
        except LocalError as exc:
            model, reply = self._take_over(model, exc, body, stream, served, notes, refused=refused)
        if pins is not None:
            self._pin(pins, conversation_key(body), home)
        notes.append("answered by %s" % model)
        return reply

    def _other(self, model, served):
        """The other of the fast and strong models, or None when there is none."""
        other = self.name("strong" if model == self.name("fast") else "fast")
        return other if other != model and other in served else None

    def _backup(self, model, served, body, refused=None):
        """The model that could take this request over from `model`, or None. `refused`: one that already said it is too long."""
        other = self._other(model, served)
        return other if other is not None and other != refused and self._fits(other, served, body) else None

    def _first(self, model, body, stream, served, payload=None, refused=None):
        """The chosen model's reply: held back, timed and checked only while another model could take over."""
        ready = (session if is_tool_request(body) else plain) if self._backup(model, served, body, refused) else None
        return self._call(model, body, stream, payload or prepared(body, model, True), ready)

    def _take_over(self, model, failure, body, stream, served, notes, effort=None, refused=None):
        """(model, reply) of the other model for the request `model` could not answer. Once: nothing takes over from the other one.
        A complete reply of `model` that cannot be used is still better than an error: it is passed on when the other does no better."""
        other = self._other(model, served)
        if other is None:
            raise failure
        if not self._backup(model, served, body, refused):
            raise LocalError("%s failed (%s) and the request does not fit %s (about %d tokens, it holds %d)"
                             % (model, failure.message, other, estimate_tokens(body), self._ctx(other, served)), failure.status, failure.kind)
        self._say(notes, "%s failed: %s; %s takes over" % (model, failure.message, other))
        first = failure.reply if isinstance(failure, Unusable) else None
        ready = first_token if first is None else session if is_tool_request(body) else plain
        payload = at_effort(body, other, True, effort) if effort else prepared(body, other, True)
        try:  # the last model asked is not timed: a server busy with other requests makes it slow, not failed
            return other, self._call(other, body, stream, payload, ready, timed=False)
        except LocalError as exc:
            if first is not None:
                self._say(notes, "%s did no better (%s); %s's reply is passed on as it came" % (other, exc.message, model))
                return model, first
            if isinstance(exc, Unusable):
                self._say(notes, "%s's reply cannot be used either (%s); passed on as it came" % (other, exc.message))
                return other, exc.reply
            if isinstance(exc, ServerDown):
                raise
            raise LocalError("%s failed (%s) and so did %s (%s)" % (model, failure.message, other, exc.message), failure.status, failure.kind)

    def _call(self, model, body, stream, payload, ready, timed=True, give_up=None):
        """("stream", (response, connection)) or ("message", dict): one model's answer to `payload`. `ready` says when a stream may be
        shown; None: no other model could take over, so nothing is held, timed or checked."""
        stop = getattr(self._request, "stop", None)
        if stop is not None and stop.stopped:
            raise LocalError("the client went away")
        limit = self.config["first_token_seconds"] if timed and ready is not None else None
        guard = Guard(self._turns, model, body, limit, stop, give_up).send(self.client, payload)
        try:
            if stream:
                if ready is not None:
                    guard.open(ready)
                return "stream", (guard, guard.connection)
            guard.open(whole, check=ready is not None)
        except BaseException as exc:
            guard.close()
            guard.connection.close()
            if isinstance(exc, Unusable):  # complete, so it can still be handed over as it is
                exc.reply = ("stream", (guard, guard.connection)) if stream else ("message", guard.answer.readable())
            raise
        guard.close()
        guard.connection.close()
        return "message", guard.answer.readable()

    def _complete(self, model, body, payload=None, give_up=None):
        """The model's whole answer, read as a stream so that a hang or a crash is seen while it can still be replaced."""
        return self._call(model, body, False, payload or prepared(body, model, True), whole, give_up=give_up)[1]

    def handle(self, body, stream, notes, stop=None):
        """("message", dict) or ("stream", (response, connection)). `notes` collects what happened, for the person at a terminal.
        `stop` (a Stop) is shut when the client is gone, which ends the models' work on this request."""
        self._request.stop = stop
        served = self.client.models()
        strategy, pins, pin = self._current(conversation_key(body))
        tools = is_tool_request(body)
        if tools and self.config["consult_on_repeat"]:
            body = self._consult(body, served, pin, notes)
        if pin in served and (tools or has_history(body)):
            return self._send(self._fit(pin, served, body, notes), body, stream, served, notes, pins)
        if strategy in ("fast", "strong"):
            model = self._fit(self._model_for(strategy, served, notes), served, body, notes)
            return self._send(model, body, stream, served, notes, pins if tools else None)
        if strategy == "waterfall":
            if not tools:
                return self._waterfall(body, stream, served, notes)
            model = self._fit(self._model_for("fast", served, notes), served, body, notes)
            return self._send(model, body, stream, served, notes, pins)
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
        drafts, failures = self._candidates(body, (fast, strong))
        if failures:
            if not drafts:
                first = failures[fast]
                raise LocalError("%s failed (%s) and so did %s (%s)" % (fast, first.message, strong, failures[strong].message),
                                 first.status, first.kind)
            lost, kept = next(iter(failures)), next(iter(drafts))
            self._say(notes, "%s failed: %s; %s takes over" % (lost, failures[lost].message, kept))
            notes.append("answered by %s" % kept)
            return "message", drafts[kept]
        users = _user_messages(body)
        state = "User request: %s\n\nAnswer A: %s\n\nAnswer B: %s" % (
            clip(request_text(users[-1]) if users else "", 2000),
            clip(answer_text(drafts[fast]), 2900, 0.5), clip(answer_text(drafts[strong]), 2900, 0.5))
        same = self._judge(served, "agree", AGREE_QUESTION, state, notes)
        if same is not None and same >= AGREE_CUT:
            notes.append("%s and %s agree (%.2f); answered by %s" % (fast, strong, same, strong))
            return "message", drafts[strong]
        sent = arbitration(body, (answer_text(drafts[fast]), answer_text(drafts[strong])), True, strong)
        try:
            reply = self._call(strong, body, stream, sent, visible_text)
        except LocalError as exc:
            notes.append("arbitration on %r failed (%s); answered by its first draft" % (strong, exc.message))
            return "message", drafts[strong]
        if _silent(reply):
            _drop(reply)
            notes.append("arbitration on %r gave no answer; answered by its first draft" % strong)
            return "message", drafts[strong]
        notes.append("%s and %s disagree; arbitrated by %s" % (fast, strong, strong))
        return reply

    def _candidates(self, body, models):
        """Each model's complete answer, asked in parallel: ({model: message}, {model: error})."""
        drafts, failures = {}, {}
        stop = getattr(self._request, "stop", None)
        spare = threading.Lock()  # taken by the first draft to fail or be overdue: only that one may be given up on

        def ask(model):
            self._request.stop = stop
            try:
                message = self._complete(model, body, give_up=lambda: spare.acquire(False))
                if not answer_text(message):
                    raise LocalError("%r gave no answer text (stop reason %r)" % (model, message.get("stop_reason")))
                drafts[model] = message
            except LocalError as exc:
                spare.acquire(False)  # the other draft is all there is now
                failures[model] = exc

        workers = [threading.Thread(target=ask, args=(model,), daemon=True) for model in models]
        for worker in workers:
            worker.start()
        for worker in workers:
            worker.join()
        return drafts, failures

    def _inconsistent(self, served, body, draft, notes):
        """Why the judge doubts `draft`, or None. A judge that is missing, down or slow is carried on without."""
        users = _user_messages(body)
        state = "User request: %s\n\nAnswer: %s" % (clip(request_text(users[-1]) if users else "", 3000),
                                                    clip(answer_text(draft), 4800, 0.3))
        probability = self._judge(served, "consistent", CONSISTENT_QUESTION, state, notes)
        if probability is None or probability == JUDGE_FAILED or probability >= CONSISTENT_CUT:
            return None
        return "the judge finds it inconsistent (%.2f)" % probability

    def _waterfall(self, body, stream, served, notes):
        """The fast model answers; only a doubtful answer goes to the strong one, at high effort."""
        fast, strong = self._model_for("fast", served, notes), self._model_for("strong", served, notes)
        if fast == strong:
            return self._send(fast, body, stream, served, notes)
        asked = isinstance(body.get("output_config"), dict) and body["output_config"].get("effort") in EFFORTS
        payload = prepared(body, fast, True) if asked else at_effort(body, fast, True, "low")
        if not self._fits(strong, served, body):  # nothing to ask or to take over: the answer is passed on as it is made
            self._say(notes, "the request does not fit %s, so %s's answer is not checked" % (strong, fast))
            return self._send(fast, body, stream, served, notes, payload=payload)
        payload["max_tokens"] = min(payload.get("max_tokens") or DRAFT_MAX_TOKENS, DRAFT_MAX_TOKENS)
        try:
            draft = self._complete(fast, body, payload)
        except (ContextOverflow, ServerDown):
            raise
        except LocalError as exc:
            model, reply = self._take_over(fast, exc, body, stream, served, notes, "high")
            notes.append("answered by %s" % model)
            return reply
        cheap = doubt(draft)
        reason = cheap or self._inconsistent(served, body, draft, notes)
        if reason:
            notes.append("%s's answer is doubtful (%s); asking %s at high effort" % (fast, reason, strong))
            try:
                reply = self._call(strong, body, stream, at_effort(body, strong, True, "high"), visible_text)
            except ServerDown:
                raise
            except LocalError as exc:
                self._say(notes, "%s failed: %s; keeping %s's answer" % (strong, exc.message, fast))
            else:
                if _silent(reply):
                    _drop(reply)
                    self._say(notes, "%s gave no answer; keeping %s's" % (strong, fast))
                elif stream or not doubt(reply[1]) or (cheap and answer_text(reply[1])):
                    notes.append("answered by %s" % strong)
                    return reply
                else:
                    notes.append("%s's answer is worse (%s)" % (strong, doubt(reply[1])))
        notes.append("answered by %s" % fast)
        return "message", draft

    def _consult(self, body, served, pin, notes):
        """`body`, with the strong model's advice added when a tool result shows the same failure for the third time. Once per
        conversation and failure; a consult that cannot be made changes nothing."""
        found = failing_again(body)
        fast, strong = self.name("fast"), self.name("strong")
        if not found or strong not in served or strong == fast or pin == strong:
            return body
        times, keys, call, error = found
        conversation = conversation_key(body)
        with self._lock:
            if any((conversation, key) in self._consulted for key in keys):
                return body
            for key in keys:
                self._consulted[(conversation, key)] = True
            while len(self._consulted) > PIN_LIMIT:
                self._consulted.popitem(last=False)
        asked = {"max_tokens": 1024, "messages": [{"role": "user", "content": ADVICE_PROMPT % (times, clip(call, 800), clip(error, 2500))}]}
        try:
            advice = answer_text(self._complete(strong, asked, at_effort(asked, strong, True, "low")))
        except LocalError as exc:
            self._say(notes, "%s could not be consulted: %s" % (strong, exc.message))
            return body
        if not advice:
            return body
        self._say(notes, "consulted %s after %d failures of one call" % (strong, times))
        note = {"type": "text", "text": "Advice from a second model, after this failed %d times. Weigh it before following it:\n%s"
                % (times, clip(advice, 2000))}
        messages = list(body["messages"])
        messages[-1] = dict(messages[-1], content=list(messages[-1]["content"]) + [note])
        return dict(body, messages=messages)

    def count_tokens(self, body, notes):
        served = self.client.models()
        pin = self._current(conversation_key(body))[2]
        model = pin if pin in served else self._model_for("fast", served, notes)
        try:
            return self.client.message(dict(prepared(body, model, False)), "/v1/messages/count_tokens")
        except ServerDown:
            raise
        except LocalError:
            other = self._other(model, served)
            if other is None:
                raise
            return self.client.message(dict(prepared(body, other, False)), "/v1/messages/count_tokens")
