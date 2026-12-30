#!/usr/bin/env python3
"""Whether a local model's answer can stand. Cheap checks made on the answer alone, no model call. Python 3.7+, stdlib only."""
import collections
import re
from fractions import Fraction

_FENCE = re.compile(r"```.*?```", re.DOTALL)
# "I cannot help", "I'm sorry, but I'm unable to...": only at the start of a short answer, so that a puzzle whose answer is that
# something cannot be determined is not taken for a refusal.
_REFUSAL = re.compile(r"^\W*(?:(?:i'?m |i am )?(?:very )?(?:sorry|afraid)[,.]?\s*(?:but |that )?)?(?:unfortunately[,.]?\s*)?"
                      r"i(?: (?:can(?:'|no)t|can not|won't|will not)\b|(?: am|'m) (?:not able|unable)\b)", re.IGNORECASE)
REFUSAL_CHARS = 600
LINE_REPEATS = 6
_EQUATION = re.compile(r"[0-9()+\-*/^!.=][0-9()+\-*/^!.= ]*")
_TOKEN = re.compile(r"\d+(?:\.\d+)?|[()+\-*/^!]")
_CONTINUED = re.compile(r"\s*\(?\s*(?:mod|rem|remainder)\b", re.IGNORECASE)
MAX_SUM_CHARS = 200  # a longer run of arithmetic characters is a rule or data, not a sum to check


def answer_text(message):
    content = message.get("content") if isinstance(message, dict) else None
    blocks = content if isinstance(content, list) else []
    return "".join(str(block.get("text") or "") for block in blocks if isinstance(block, dict) and block.get("type") == "text").strip()


def _loops(text):
    """A block repeated back to back at the end, or one long line said again and again."""
    tail = text[-2000:]
    for size in range(1, 201):
        times = max(4, -(-120 // size))
        if len(tail) >= size * times and tail[-size * times:] == tail[-size:] * times and any(char.isalnum() for char in tail[-size:]):
            return True
    lines = collections.Counter(line.strip() for line in text.splitlines() if len(line.strip()) >= 40)
    return any(count >= LINE_REPEATS for count in lines.values())


class _Unreadable(ValueError):
    """The text is not an arithmetic expression this reads."""


def _value(source):
    """The exact value of an arithmetic expression (+ - * / ^ ! and parentheses); _Unreadable for anything else."""
    tokens = _TOKEN.findall(source)
    if not tokens or "".join(tokens) != source.replace(" ", ""):
        raise _Unreadable(source)
    at = [0]

    def peek():
        return tokens[at[0]] if at[0] < len(tokens) else None

    def take():
        at[0] += 1
        return tokens[at[0] - 1]

    def total():
        value = term()
        while peek() in ("+", "-"):
            value = value + term() if take() == "+" else value - term()
        return value

    def term():
        value = factor()
        while peek() in ("*", "/"):
            if take() == "*":
                value = value * factor()
            else:
                below = factor()
                if not below:
                    raise _Unreadable(source)
                value = value / below
        return value

    def factor():
        if peek() in ("+", "-"):
            return -factor() if take() == "-" else factor()
        value = atom()
        while peek() == "!":
            take()
            if value.denominator != 1 or not 0 <= value <= 200:
                raise _Unreadable(source)
            product = 1
            for step in range(2, int(value) + 1):
                product *= step
            value = Fraction(product)
        if peek() == "^":
            take()
            power = factor()
            if power.denominator != 1 or abs(power) > 200 or (not value and power < 0) or abs(value) > 10 ** 6:
                raise _Unreadable(source)
            value = value ** int(power)
        return value

    def atom():
        token = peek()
        if token == "(":
            take()
            value = total()
            if peek() != ")":
                raise _Unreadable(source)
            take()
            return value
        if token is None or not token[0].isdigit():
            raise _Unreadable(source)
        return Fraction(take())

    value = total()
    if peek() is not None:
        raise _Unreadable(source)
    return value


def _has_operator(source):
    return any(token in "+-*/^!" for token in _TOKEN.findall(source)[1:])


def _decimals(source):
    found = re.search(r"\.(\d+)$", source)
    return len(found.group(1)) if found else 0


def _wrong_pair(left, right):
    """"a is not b" when both sides read as numbers that differ by more than the rounding of the one written; else None."""
    try:
        first, second = _value(left), _value(right)
    except (_Unreadable, ZeroDivisionError, OverflowError):
        return None
    if first == second:
        return None
    if first.denominator != 1 or second.denominator != 1:
        if abs(first - second) < Fraction(1, 10 ** max(_decimals(left), _decimals(right))):
            return None
    return "%s is not %s" % (left, right)


def _miscalculated(text):
    """The first equation in `text` whose two sides are plain numbers that do not agree, or None. Conservative on purpose: anything
    that might be part of a variable, a time, a remainder or a comparison is not checked."""
    text = _FENCE.sub(" ", text).replace("**", "").replace("$", " ").replace("{,}", "")
    for old, new in (("\\cdot", "*"), ("\\times", "*"), ("\u00d7", "*"), ("\u00b7", "*"), ("\u22c5", "*"), ("\u2212", "-"),
                     ("\u00f7", "/"), ("\\!", ""), ("\\,", " ")):
        text = text.replace(old, new)
    text = re.sub(r"(?<=\d),(?=\d{3}(?!\d))", "", text)
    for line in text.splitlines():
        for found in _EQUATION.finditer(line):
            run, start = found.group(0).rstrip(), found.start()
            end = start + len(run)
            before, after = line[start - 1:start] if start else "", line[end:end + 1]
            if len(run) > MAX_SUM_CHARS or "=" not in run or "!=" in run or before in ("<", ">", ":", "\\") or re.search(r"\d:\s?$", line[:start]):
                continue
            parts = [part.strip().rstrip(".").strip() for part in run.split("=")]
            for index in range(len(parts) - 1):
                left, right = parts[index], parts[index + 1]
                if not left or not right or not (_has_operator(left) or _has_operator(right)):
                    continue
                # The first side may be the tail of something else: a variable, a word, a subscript.
                if index == 0 and (before.isalnum() or before in ("_", "}", "^") or not _has_operator(left) or left[0] in "+-*/^!"):
                    continue
                if index == len(parts) - 2 and (after.isalnum() or after in ("_", "%", "{", ":") or _CONTINUED.match(line[end:])):
                    continue
                wrong = _wrong_pair(left, right)
                if wrong:
                    return wrong
    return None


def doubt(message):
    """Why `message` should not be the answer to its question, or None. Cheap checks only: the judge is asked separately."""
    text = answer_text(message)
    if not text:
        return "it gave no answer"
    if message.get("stop_reason") == "max_tokens":
        return "it was cut off"
    if _loops(text):
        return "it repeats itself"
    if len(text) < REFUSAL_CHARS and _REFUSAL.match(text):
        return "it refused"
    wrong = _miscalculated(text)
    if wrong:
        return "its own arithmetic does not add up: %s" % wrong
    return None


def _bad_call(message, body):
    """Why the tool calls of `message` cannot be used, or None. `body` is the request: the tools it offered."""
    calls = [block for block in message.get("content") or [] if isinstance(block, dict) and block.get("type") == "tool_use"]
    if not calls:
        return "it said it called a tool but sent no call" if message.get("stop_reason") == "tool_use" else None
    offered = {tool["name"]: tool for tool in body.get("tools") or [] if isinstance(tool, dict) and tool.get("name")}
    for call in calls:
        name, value = call.get("name"), call.get("input")
        if not name:
            return "it sent an empty tool call"
        if offered and name not in offered:
            return "it called %r, a tool it was not offered" % name
        if not isinstance(value, dict):
            return "its call of %r has no readable input" % name
        schema = offered.get(name, {}).get("input_schema")
        required = schema.get("required") if isinstance(schema, dict) else None
        missing = [str(key) for key in required or [] if key not in value]
        if missing:
            return "its call of %r is missing %s" % (name, ", ".join(missing))
    return None


def unusable(message, body):
    """Why a complete reply cannot be handed to the client, or None: an empty answer, or a tool call that cannot run."""
    bad = _bad_call(message, body)
    if bad:
        return bad
    calls = any(isinstance(block, dict) and block.get("type") == "tool_use" for block in message.get("content") or [])
    if not calls and not answer_text(message) and message.get("stop_reason") != "max_tokens":
        return "it gave an empty answer"
    return None
