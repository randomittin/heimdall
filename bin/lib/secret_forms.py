#!/usr/bin/env python3
"""secret_forms: a password given in a form that has no `name = value` shape of its own.

  a name field and then a value field   Kubernetes env, task definitions, XML <add key= value=>, CloudFormation, Terraform
  SQL                                   IDENTIFIED BY 'x', PASSWORD 'x', PASSWORD('x')
  a cue and then a quoted string        password "x", ENV DB_PASSWORD "x", client.password("x")
  an ENV-style name and then its value  define('DB_PASSWORD', 'x'), setdefault("API_KEY", "x"), Dockerfile ENV DB_PASSWORD x
  quotes escaped inside a string        {\\"password\\":\\"x\\"}

`form_findings(view)` and `escaped_findings(view)` yield (start, end, shape, env name). Stdlib only; every pattern is bounded.
"""
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.append(HERE)          # loaded by path, or run with -I: the sibling modules are not on sys.path by themselves
from secret_code import placeholder, reference  # noqa: E402
from secret_values import FIXTURE_NAMES, PROSE_BEFORE_RX, cue_findings, env_name, kind_of, trim, unwrapped, words_of, written_out  # noqa: E402

_VALUE = (r"(?:[bBrRuUfFnNeE]{1,2}(?=[\"']))?"
          r"(?:\"(?P<dq>[^\"\n]{1,256})\"|'(?P<sq>[^'\n]{1,256})'|(?P<bare>[^\s\"'`,;]{1,256}))")
# A name that could be a secret's: kind_of decides; this only keeps the scan from trying every name there is.
_NAME = r"[\w.\-/]{0,60}?(?:pass|pwd|secret|token|api|key|cred|auth)[\w.\-/]{0,40}"
_BETWEEN = (r"(?:[ \t]{1,8}[A-Za-z_\-]{1,30}=\"[^\"\n]{0,60}\"){0,4}[ \t]{0,40}[,}]?[ \t]{0,40}"      # other attributes, a comma,
            r"(?P<break>\r?\n[ \t]{0,60}(?:-[ \t]{1,4})?)?")                                            # or the next line
_PAIRS = [
    re.compile(r"(?<![A-Za-z0-9])(?:parameterkey|name|key)[\"']?[ \t]{0,8}[:=][ \t]{0,8}[\"']?(?P<name>" + _NAME + r")[\"']?" + _BETWEEN +
               r"[\"']?(?:parametervalue|stringvalue|value|default)[\"']?[ \t]{0,8}[:=][ \t]{0,8}" + _VALUE, re.I),
    re.compile(r"(?<![\w\-])variable[ \t]{1,8}\"(?P<name>" + _NAME + r")\"[ \t]{0,8}\{[^{}]{0,300}?(?<![\w])default[ \t]{0,8}=[ \t]{0,8}"
               + _VALUE, re.I),
    re.compile(r"\"(?P<name>" + _NAME + r")\"[ \t]{0,8}:[ \t]{0,8}\{(?:[^{}\"]|\"[^\"\n]{0,60}\"){0,120}?\"value\"[ \t]{0,8}:[ \t]{0,8}"
               + _VALUE, re.I),
]
_THEN_QUOTED_RX = re.compile(r"(?<![A-Za-z0-9_.\-\"'`])(?P<name>[A-Za-z_][\w\-]{0,60})[ \t]{1,8}(?:[bBeEnN](?=[\"']))?"
                             r"(?:\"(?P<dq>[^\"\s]{3,256})\"|'(?P<sq>[^'\s]{3,256})')")
_SQL_BEFORE_RX = re.compile(r"(?i)\b(?:with|user|role|login|set|for|encrypted)\b[^\n;]{0,80}$")
_IDENTIFIED_RX = re.compile(r"(?<![A-Za-z0-9_])(?P<verb>identified)(?:[ \t]{1,8}with[ \t]{1,8}[\w'`\"]{1,40})?[ \t]{1,8}by[ \t]{1,8}"
                            r"(?:password[ \t]{1,8})?"
                            r"(?:\"(?P<dq>[^\"\n]{3,256})\"|'(?P<sq>[^'\n]{3,256})'|(?P<bare>[^\s;'\"]{4,256}))", re.I)
_ACCOUNT_RX = re.compile(r"(?i)\b(?:create|alter|grant)\b")
_CALLED_RX = re.compile(r"(?<![A-Za-z0-9_])(?P<noun>password|passwd|passphrase|secret|token|api_?key|secret_?key|access_?key|client_?secret)"
                        r"\([ \t]{0,8}(?:[bBeEnN](?=[\"']))?(?:\"(?P<dq>[^\"\n]{4,256})\"|'(?P<sq>[^'\n]{4,256})')", re.I)
_ENV_STYLE = [
    re.compile(r"[\"'](?P<name>[A-Z][A-Z0-9_]{0,60})[\"'][ \t]{0,8},[ \t]{0,8}(?:[bBeEnN](?=[\"']))?"
               r"(?:\"(?P<dq>[^\"\s]{4,256})\"|'(?P<sq>[^'\s]{4,256})')"),
    re.compile(r"(?m)^[ \t]{0,8}(?:ENV|ARG)[ \t]{1,8}(?P<name>[A-Z][A-Z0-9_]{0,60})[ \t]{1,8}(?P<bare>[^\s\"'`]{4,256})[ \t]{0,8}$"),
]
_TYPED_RX = re.compile(r"[0-9]|[!@#$%^&*]")
_ESCAPED_QUOTE_RX = re.compile(r"\\{1,16}(?=[\"'])")


def _taken(m):
    """(group name, value, where it starts) of the value a _VALUE-shaped pattern matched, without the markup around it."""
    group = next(g for g in ("dq", "sq", "bare") if m.groupdict().get(g) is not None)
    skip, text = unwrapped(m.group(group))
    return group, trim(text) if group == "bare" else text, m.start(group) + skip


def _stand_in(value):
    return reference(value) or placeholder(value) or not set(value) - set("*xX.•")


def _named(view):
    for rx in _PAIRS:
        for m in rx.finditer(view):
            name = m.group("name")
            kind = kind_of(name.rsplit("/", 1)[-1])
            if not kind or FIXTURE_NAMES.intersection(words_of(name)):
                continue
            group, text, begin = _taken(m)
            # On a line of its own the value is YAML: an unquoted word is the value, not a variable.
            if text and written_out(text, kind, group != "bare", bare_words=bool(m.groupdict().get("break"))):
                yield begin, begin + len(text), "generic-assignment", env_name(name.rsplit("/", 1)[-1], kind)


def _then_quoted(view):
    for m in _THEN_QUOTED_RX.finditer(view):
        name = m.group("name")
        kind = kind_of(name)
        if kind not in ("password", "secret", "lone"):
            continue
        group, text, begin = _taken(m)
        if re.match(r"[\"'][ \t]{1,4}(?:not found|already exists|is forbidden)\b", view[m.end(group):m.end(group) + 24]):
            continue                                            # Kubernetes: secret "web-tls-2025" not found
        line = view[max(0, m.start() - 100):m.start()]
        line = line[line.rfind("\n") + 1:]
        if PROSE_BEFORE_RX.search(line):
            hit = bool(_TYPED_RX.search(text)) and written_out(text, kind, True)     # 'the password "field"' is a sentence
        elif name.isupper() and _SQL_BEFORE_RX.search(line):
            hit = not _stand_in(text)                                                # SQL: what follows PASSWORD is the password
        else:
            hit = written_out(text, kind, True)
        if hit:
            yield begin, begin + len(text), "value-after-cue", env_name(name, kind)


def _identified(view):
    for m in _IDENTIFIED_RX.finditer(view):
        group, text, begin = _taken(m)
        if not text or _stand_in(text):
            continue
        if not _TYPED_RX.search(text):
            line = view[max(0, m.start() - 120):m.start()]
            if group == "bare" or not (m.group("verb").isupper() or _ACCOUNT_RX.search(line[line.rfind("\n") + 1:])):
                continue                                        # "identified by the user id", "identified by 'email'"
        yield begin, begin + len(text), "value-after-cue", "DB_PASSWORD"


def _called(view):
    for m in _CALLED_RX.finditer(view):
        noun = m.group("noun")
        kind = "password" if "pass" in noun.lower() else "secret"
        group, text, begin = _taken(m)
        if re.fullmatch(r"[A-Za-z ]{1,40}[:?] ?", text):
            continue                                            # a prompt: password("Password:")
        if written_out(text, kind, True):
            yield begin, begin + len(text), "generic-assignment", env_name(noun, kind)


def _env_style(view):
    for rx in _ENV_STYLE:
        for m in rx.finditer(view):
            name = m.group("name")
            kind = kind_of(name)
            if not kind or FIXTURE_NAMES.intersection(words_of(name)):
                continue
            group, text, begin = _taken(m)
            # A digit or a mark is asked for: ("API_KEY", "DB_PASSWORD") lists names, get("DB_PASSWORD", "postgres") gives a default word.
            if _TYPED_RX.search(text) and written_out(text, kind, True):
                yield begin, begin + len(text), "generic-assignment", env_name(name, kind)


def form_findings(view):
    for source in (_named, _then_quoted, _identified, _called, _env_style):
        yield from source(view)


def escaped_findings(view):
    """The same judgments on `view` with the backslashes before quotes removed, so JSON inside a string reads as JSON again."""
    if '\\"' not in view and "\\'" not in view:
        return
    pieces, index, at = [], [], 0
    for m in _ESCAPED_QUOTE_RX.finditer(view):
        pieces.append(view[at:m.start()])
        index.extend(range(at, m.start()))
        at = m.end()
    pieces.append(view[at:])
    index.extend(range(at, len(view)))
    plain = "".join(pieces)
    for source in (cue_findings, form_findings):
        for start, end, shape, name in source(plain):
            if end > start:
                yield index[start], index[end - 1] + 1, shape, name
