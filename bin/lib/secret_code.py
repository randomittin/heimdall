#!/usr/bin/env python3
"""secret_code: when a value given for a password or key name is not the secret itself but a piece of code, a reference or a placeholder.

All three are judged on the WHOLE value. A generated password holds `<`, `$`, `{`, `(` and `=` by chance, so a rule that looks for one of
them anywhere lets half of all such passwords through. Stdlib only; every pattern is bounded, so a scan stays linear in the text.
"""
import re

# What may stand beside a placeholder or a reference and leave it one: names, paths, ports, query fields. No other symbol.
_PLAIN_TEXT_RX = re.compile(r"[A-Za-z0-9_.\-/\\:@=?&+, ]*")

# ── placeholders ──
_PLACEHOLDERS = ("your_", "your-", "yourkey", "changeme", "change_me", "change-me", "placeholder", "redacted", "insert_", "replace_with",
                 "replace-with", "_here", "-here", "xxxxxxxx", "process.env", "os.environ", "os.getenv", "getenv(", "import.meta.env",
                 "config.get", "secrets.token", "...")
_ANGLE_RX = re.compile(r"<[A-Za-z][A-Za-z0-9 _.\-/|]{0,60}>")                       # <your-key>, sk-<id>
_SLOT_TEXT_RX = re.compile(r"[A-Za-z0-9_.\-/:@ ]*")                                  # what may stand around such a slot
_MASK_RX = re.compile(r"[\[<({]?(?:filtered|redacted|hidden|masked|removed|scrubbed|censored|sensitive|secret)[\]>)}]?", re.I)

# ── references: "$NAME", "${X}", "$(cmd)", "%VAR%", "%s", "{x}", "{{ x }}", "<%= x %>" ──
_REF_RX = re.compile(r"\$\{\{[^{}]{0,200}\}\}|\$\{[^{}]{0,200}\}|\$\(\([^()]{0,200}\)\)|\$\((?:[^()]|\([^()]{0,100}\)){0,200}\)|\$[A-Za-z_][A-Za-z0-9_]{0,80}|\$[0-9@*#?]"
                     r"|%[A-Za-z_][A-Za-z0-9_]{0,80}%|%\([A-Za-z0-9_]{1,80}\)[sd]|%[sdvr](?![A-Za-z0-9])"
                     r"|\{\{[^{}]{0,200}\}\}|\{[A-Za-z0-9_.\-]{0,60}\}|<%[^<>]{0,200}%>")

# ── a pattern or a template anywhere in the value ──
# A substitution or a variable inside the value, also one cut off by a blank or a quote before it closed.
_TEMPLATE_RX = re.compile(r"\$\([^()]{0,200}\)|\$\{[^{}]{0,200}\}|\$\($|^\$\((?=[A-Za-z_\"'$])|\$\{(?=[A-Za-z_#!0-9])[^{}]{0,200}$"
                          r"|\$\$(?![A-Za-z0-9])|\$[A-Z][A-Z0-9_]{2,60}(?=$|[\-_/.:\"'$])|\{\{[^{}]{0,80}\}\}|<%[^<>]{0,200}%>|\)\.[A-Za-z_]|\[\[:|\\[sSdDwWbB]"
                          r"|\[\^?[^\]\s]{0,40}(?:a-z|A-Z|0-9)[^\]\s]{0,40}\]|\([\w\\]{1,40}(?:\|[\w\\]{1,40}){1,8}\)")

# ── code ──
_TOKEN_RX = re.compile(
    r"(?P<name>[A-Za-z_$][A-Za-z0-9_$]{0,200})"
    r"|(?P<number>(?:0[xX][0-9A-Fa-f]{1,64}|[0-9]{1,40}(?:\.[0-9]{1,40})?(?:[eE][0-9]{1,8})?[kKmMgGsSbB]{0,2})(?![A-Za-z0-9_$]))"
    r"|(?P<member>\?\.|::|->|\.{1,3})"
    r"|(?P<open>[(\[{<])"
    r"|(?P<close>[)\]}>])"
    r"|(?P<joins>\|\||&&|\?\?|=>|\|)"
    r"|(?P<sign>===|!==|==|!=|<=|>=|\*\*|<<|>>|:=|[-+*/&=:!?~^,%@])"
    r"|(?P<other>.)", re.S)
_PAIRS = {")": "(", "]": "[", "}": "{", ">": "<"}
_PREFIXES = frozenset({"!", "-", "+", "*", "&", "~", "^", "@", "|", "?", "**", ".", "..", "...", "::"})
# Left over from a bigger expression (`5000})[`, `==600`) or Markdown emphasis (`**absent**`).
_FRAGMENT_RX = re.compile(r"\w{0,40}[)\]}]{1,8}(?:[(\[{.]\w{0,20}[)\]}]{0,8}){0,4}|=[\w.]{0,40}|[*_~]{1,3}[A-Za-z][A-Za-z\-]{0,30}[*_~]{1,3}[.,:]?")
# Operators of more than one character, and the "=" of a keyword argument: ordinary in code, so they do not count as symbols.
_OPERATOR_RX = re.compile(r"\?\.|::|->|=>|&&|\|\||\?\?|===|!==|==|!=|<=|>=|\*\*|(?<=[A-Za-z_])=(?=[A-Za-z0-9_])")
_SYMBOLS = frozenset("!@#%^&*+=:?|~<>{}")            # not "-" or "/": paths and names are made of them


def placeholder(value):
    """A stand-in for a value: "<your-key>", "[FILTERED]", "xxxxxxxx", "your_password_here"."""
    low = value.lower()
    if any(mark in low for mark in _PLACEHOLDERS) or _MASK_RX.fullmatch(value):
        return True
    rest, found = _ANGLE_RX.subn("", value)
    return bool(found and _SLOT_TEXT_RX.fullmatch(rest))


def reference(value):
    """The value is elsewhere: a variable, a command or a template slot, with only plain text around it."""
    head = value[1:] if value.startswith("\\") else value
    return bool(_REF_RX.match(head) and _PLAIN_TEXT_RX.fullmatch(_REF_RX.sub("", head)))


def template(value):
    return bool(_TEMPLATE_RX.search(value))


def _structured(value):
    """`value` reads as the start of a line of code: names, members, brackets that pair up, operators only inside brackets."""
    stack, operand, prefixes, structure = [], True, 0, False
    for m in _TOKEN_RX.finditer(value):
        kind, token = m.lastgroup, m.group()
        if kind == "other":
            return False
        if kind == "close" and not (stack and stack[-1] == _PAIRS[token]):
            return False
        if kind == "open":
            stack.append(token)
            operand, prefixes, structure = True, 0, True
        elif kind == "close":
            stack.pop()
            operand, structure = False, True
        elif operand:
            if kind in ("name", "number"):
                operand, prefixes = False, 0
            elif (token in _PREFIXES or (token == ":" and stack[-1:] == ["["])) and prefixes < 2:
                prefixes, structure = prefixes + 1, True
            else:
                return False
        elif kind in ("member", "joins"):
            operand, structure = True, True
        elif kind in ("name", "number"):
            if value[m.start() - 1] not in ")]>}":
                return False
        elif token in ("!", "?"):
            structure = True                                      # a postfix mark
        elif stack:
            operand, structure = True, True                       # arithmetic, keyword arguments, slices
        else:
            return False
    return structure


def generated(value):
    """More kinds of symbol than a line of code packs into one word: what a password generator makes."""
    symbols = _SYMBOLS.intersection(_OPERATOR_RX.sub("", value))
    return len(symbols) >= 2 or bool(symbols and len(value) >= 12 and re.search(r"[0-9]", value) and re.search(r"[a-z]", value)
                                     and re.search(r"[A-Z]", value))


def is_code(value):
    """An unquoted value that names or computes something: a call, a member, an index, a type, an expression."""
    body = value.rstrip("\\").rstrip("!?.:,;")             # "hunter2!" is a password with a mark, not an expression
    head = body[:128]                                         # what a long expression starts as says what it is
    if not body:
        return False
    if _FRAGMENT_RX.fullmatch(value):
        return True
    return _structured(head) and ("=>" in head or not generated(head))
