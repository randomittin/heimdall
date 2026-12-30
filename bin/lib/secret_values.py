#!/usr/bin/env python3
"""secret_values: the value given for a named cue, and whether it is a credential. bin/lib/secret_shapes.py is the public face.

Two contexts are judged apart:

  prose   "my password is ...", "use token X": a sentence states a value, and a short one counts.
  code    an assignment, a comparison, a flag, a tag, a setter call: only a value written out counts (quoted, or a bare literal that looks
          like a credential). An identifier, call, member access, index, type or keyword names or computes a value; it is not one.

A long random value near a cue word counts too. Stdlib only; every pattern is bounded, so a scan stays linear in the text.
"""
import bisect
import math
import os
import re
import sys
from collections import Counter

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.append(HERE)          # loaded by path, or run with -I: the sibling module is not on sys.path by itself
from secret_code import is_code, placeholder, reference, template  # noqa: E402

# ── the words that name a secret ──
_CUE = r"(?:pass(?:word|wd|phrase|code)|pwd|pw|api[ _\-]?key|secret[ _\-]?key|access[ _\-]?key|private[ _\-]?key|client[ _\-]?secret|secret|token|credential|key)s?"
_PASSWORD_WORD_RX = re.compile(r".*(?:password|passwd|passphrase|passcode|pwd)s?$|(?:pass|pw)$")
_SECRET_WORD_RX = re.compile(r".*(?:secret|token|apikey|credential|bearer)s?$")
_KEY_PAIRS = {("api", "key"), ("access", "key"), ("private", "key"), ("secret", "key"), ("auth", "key"), ("app", "key"), ("master", "key"),
              ("signing", "key"), ("encryption", "key"), ("service", "key"), ("client", "secret")}
_WEAK_WORDS = {"key", "auth", "login"}
# `token_url`, `password_length`: the value is about the secret, not the secret.
_ABOUT_WORDS = set("name id ref url uri path file dir type field column header param len length size ttl expiry expires expiration age count "
                   "limit timeout version hash sha digest checksum endpoint prefix suffix format algorithm alg required enabled policy "
                   "rotation regex pattern manager store provider label env var variable index input budget usage total window cost price "
                   "rate quota uuid mode location source issuer audience scope scopes reset flow page screen form button link".split())
_NOT_A_VALUE_WORDS = {"max", "min", "num", "number", "error", "message", "msg", "placeholder", "hint", "title", "description", "public"}

# ── what is plainly not a secret ──
DEV_DEFAULTS = frozenset("postgres root admin password test changeme guest example secret dev app user mysql redis local toor minioadmin "
                         "password123 pass testpass".split())      # local development defaults: public knowledge, not secrets
_SETTINGS = frozenset("password passwd secret changeme postgres root guest minioadmin admin redis mysql test testing dummy example foo bar baz "
                      "user username none null true false yes no on off string str int bytes bool boolean undefined optional number object value "
                      "values xxx default empty".split())
_STOPWORDS = frozenset("required missing wrong incorrect invalid expired not the and for with from into that this these those here there then "
                       "than same different new old blank hidden encrypted hashed valid optional sensitive secure long short strong weak fine okay "
                       "unknown private public shown below above used needed saved kept changed reset generated rotated revoked leaked exposed "
                       "safe unsafe always never now just only also still already what where why how when which who whose your our their his her "
                       "its are was were been being will would should could can may might must have has had does did done get got set see use via "
                       "per out off too very more less some any all each every about after before between during under over again once".split())
_SAID_NOT = _STOPWORDS | frozenset("plaintext unset known random shared stored visible default correct broken mine yours case one two three "
                                   "whatever something anything nothing everything".split())
_PLAIN_WORDS = frozenset("hashed encrypted plaintext provided hidden string value values input credential credentials variable constant "
                         "secret password username required optional".split())
# What a test or a sample calls a made-up value by name (`FAKE_TOKEN=...`, `sample_key = ...`).
FIXTURE_NAMES = {"fake", "dummy", "mock", "sample", "example"}
_ESCAPE_RX = re.compile(r"\\(?:[nrte0]|x[0-9A-Fa-f]{2}|u[0-9A-Fa-f]{4}|033)")     # a value written inside a string ends at "\n"
_FIELD_RX = re.compile(r"&[A-Za-z_][\w.\-\[\]]{0,40}=")                               # the next field of a form body, when
_FORM_REST_RX = re.compile(r"(?:&[A-Za-z_][\w.\-\[\]]{0,40}=[A-Za-z0-9_.%+\-\[\]]{0,300})+")   # all that follows is encoded fields
# `real_uuid4`, `newValue2`: a variable's name, when it stands unquoted in code.
_VARIABLE_RX = re.compile(r"[a-z]+[0-9]{0,3}(?:_[a-z]+[0-9]{0,3}){1,8}|[a-z]+(?:[A-Z][a-z]+){1,8}[0-9]{0,3}")
# A name, not a value: an algorithm, a versioned protocol word ("push-v1"), words joined by + / &, a key=value pair.
_TECH_RX = re.compile(r"(?i)(?:hmac[\-_])?(?:sha[\-_]?(?:1|224|256|384|512)|md5)|aes[\-_]?(?:128|192|256)(?:[\-_][a-z]{3})?|(?:rs|es|hs|ps)(?:256|384|512)"
                      r"|ed25519|rsa(?:2048|4096)?|oauth2?|base64(?:url)?|utf[\-_]?8|x509|pbkdf2|argon2(?:id|i|d)?|bcrypt|scrypt")
_NAMING_RX = re.compile(r"[a-z]+(?:[\-_][a-z]+){0,6}[\-_]?v[0-9]{1,3}|[a-z]+(?:[+&/][a-z]+){1,6}|[a-z_][a-z0-9_.\-]{0,60}=[A-Za-z0-9_.\-$]+")
_WORD_ENDINGS_RX = re.compile(r"(?:ed|ing|ly|able|ible|tion|sion|ment|ness|ity|ive|ous|ful|less|ant|ent|ary|ory|ical|ance|ence)$")
_VERSION_RX = re.compile(r"v?[0-9]+(?:\.[0-9]+)+(?:[.\-+][A-Za-z0-9.\-+]*)?$")
_DATE_RX = re.compile(r"\d{4}-\d{2}-\d{2}(?:[T ].*)?$")
_ADDRESS_RX = re.compile(r"[\w.+\-]{1,64}@[\w\-]{1,63}\.[\w.\-]{1,120}(?:[:/].*)?|[\w.+\-]{1,64}@[\w.\-]{1,120}:/.*")
_CUE_INSIDE_RX = re.compile(r"pass|pwd|secret|token|key|auth|cred", re.I)
_MESSAGE_WORDS = {"or", "and", "missing", "invalid", "expired", "required", "not", "the", "is", "a", "an", "to", "your", "please", "incorrect", "wrong", "of"}
_TECH_WORDS = {"base64", "sha1", "sha256", "sha512", "md5", "oauth", "oauth2", "ed25519", "rsa2048", "rsa4096", "utf-8", "es256", "hs256", "rs256", "x509"}
# A made-up value in a test or a sample says so. Only looked for in code and near-cue values, never in what a sentence states.
_FIXTURE_RX = re.compile(r"(?<![A-Za-z])(?:(?i:fake|dummy|mock|sample|example|sentinel|not[_\-]?a[_\-]?real|notreal|do[_\-]not[_\-](?:leak|log|commit|clobber|use)"
                         r"|never[_\-]commit)(?![a-z])|(?i:test(?:ing)?)[_\-](?=[a-z0-9_\-]*$))")      # "test-..." only as a slug

# ── code ──
_HUMAN_CALL_RX = re.compile(r"[A-Za-z]{1,40}\([0-9]{1,8}\)[^\w\s()\[\]]{1,8}")          # "Summer(2024)!" is a password, not a call
_KEYWORDS = frozenset("await async new return raise throw yield typeof instanceof void delete not and or in is if else elif for while lambda def "
                      "function class const let var val final static public private protected readonly export import from type interface struct "
                      "enum match case when this self super null nil none true false undefined".split())
_TYPES = frozenset("str string int integer bool boolean bytes float number object any unknown never void option optional result vec list dict "
                   "array map set tuple union date".split())
_LETTER_RX = re.compile(r"[A-Za-z]")
_DIGIT_RX = re.compile(r"[0-9]")
_MARK_RX = re.compile(r"[^A-Za-z0-9_.\-/\\\s]")                # punctuation a password has and a name, word or path does not
_STRONG_MARK_RX = re.compile(r"[!@#$%^&*]")
_SYMBOLS = frozenset("!@#%^&*-+=:?/|~<>{}")

# ── markup and error messages around a value ──
_TAGS_RX = re.compile(r"(?:</?[A-Za-z][\w.\-]{0,40}/?>)+")
_CLOSING_TAG_RX = re.compile(r"</[A-Za-z][\w.\-]{0,40}>")
# `DETAIL: Key (user_id)=(42) is not present in table "users".` names columns and the values of a row, not a key.
_ROW = r"[Kk]ey[ \t]\((?:[^()\n]|\([^()\n]{0,60}\)){1,200}\)=\([^\n]{0,300}?\)"
_DB_ERROR_RX = re.compile(_ROW + r"[ \t](?:already[ \t]exists|is[ \t]not[ \t]present|is[ \t]still[ \t]referenced|is[ \t]duplicated"
                          r"|conflicts[ \t]with(?:[ \t]existing[ \t]" + _ROW + r")?)")

# ── a value given for a named cue ──
_ASSIGN_RX = re.compile(r"(?<![A-Za-z0-9_.\-])([A-Za-z_][A-Za-z0-9_.\-]{0,79})[\"'`]?(?:[ \t]{0,8}\])?[ \t]{0,100}(:=|=>|===|!==|==|!=|=|:)")
# A string prefix (b"..", r'..', N'..') is not part of the value.
_VALUE_RX = re.compile(r"[ \t]{0,100}(?:[bBrRuUfFnNeE]{1,2}(?=[\"']))?"
                       r"(?:\"(?P<dq>[^\"\n]{1,512})\"|'(?P<sq>[^'\n]{1,512})'|`(?P<bq>[^`\n]{1,512})`|(?P<bare>[^\s\"'`,;]{1,512}))")
_ENV_VALUE_RX = re.compile(r"[^\s]{1,512}")                                  # after `NAME=` everything up to a blank is the value
# `type="..."`, `:rules="..."`: the next attribute of a tag, not the value of the name before it.
_ATTRIBUTE_RX = re.compile(r"[:@#.]?[A-Za-z_][\w.\-:]{0,60}=")
_IDENTIFIER_RX = re.compile(r"[A-Za-z_$][\w.]*")
_REDIRECT_RX = re.compile(r"(?:[0-9&])?>>?(?:&[0-9]?|/[\w.\-/]{0,200})")               # "2>/dev/null", ">&2": shell plumbing
_NEXT_LINE_RX = re.compile(r"[ \t]{0,100}\r?\n[ \t]{0,100}([^\s\"'`]{3,128})[ \t]{0,100}(?=\r?$)", re.M)
_STATED_RX = re.compile(
    r"(?<![A-Za-z0-9_\-])(?P<cue>" + _CUE + r")(?![A-Za-z0-9_\-])"
    r"(?P<about>(?:[ \t]{1,8}(?:for|of|on|to)(?:[ \t]{1,8}[^\s:=\"'.,;]{1,24}){1,5}?)?)"
    r"(?:[ \t]{0,40}(?::=|=>|->|=|:)|[ \t]{1,8}(?P<word>is|was|are|equals|set[ \t]{1,8}to|changed[ \t]{1,8}to|should[ \t]{1,8}be)(?![A-Za-z0-9_])(?:[ \t]{0,8}:)?)"
    r"(?P<gap>[ \t]{0,100}(?:\r?\n[ \t]{0,100})?)"
    r"(?:\"(?P<dq>[^\"\n]{1,200})\"|'(?P<sq>[^'\n]{1,200})'|`(?P<bq>[^`\n]{1,200})`|(?P<bare>[^\s\"'`]{1,200}))", re.I)
# A determiner before the cue on the same line: a sentence ("the password: x"), not a line of code or config.
PROSE_BEFORE_RX = re.compile(r"\b(?:the|my|our|your|a|an|this|that|his|her|their)\b[^\n=;{}()]{0,60}(?<=[ \t])$", re.I)     # "?token=" is a URL
# A lookahead keeps one cue from swallowing the next ("the secret password <value>").
_MENTIONED_RX = re.compile(r"(?<![A-Za-z0-9_\-])(?P<cue>" + _CUE + r")(?=[ \t]{1,8}(?P<val>[^\s\"'`]{4,200}))", re.I)
_REVERSED_RX = re.compile(r"(?<![^\s\"'(])(?P<val>[^\s\"']{4,128})[\"']?[ \t]{1,8}(?:is|as|was)[ \t]{1,8}(?:my|the|our|your)[ \t]{1,8}"
                          r"(?P<cue>password|passphrase|passcode|token|secret|api[ _\-]?key)(?![A-Za-z0-9_\-])", re.I)
_FLAG_RX = re.compile(r"(?<![\w\-])--?(?P<flag>(?:[A-Za-z0-9]{1,20}-){0,4}(?:[A-Za-z]{0,12}?(?:password|passwd|passphrase|secret|token|api[\-_]?key)"
                      r"|(?:store|key|srcstore|deststore|srckey|destkey)?(?:pass|pwd|pw)))"                 # --pass, --db-pwd, -storepass
                      r"(?:[ \t]{1,40}|=)(?:\"(?P<dq>[^\"\n]{1,256})\"|'(?P<sq>[^'\n]{1,256})'|(?P<bare>[^\s\"'`]{1,256}))", re.I)
_TAG_RX = re.compile(r"<(?P<tag>(?:[A-Za-z_][\w.\-]{0,30}?)?(?:password|passwd|passphrase|secret|token|api[\-_]?key))>(?P<val>[^<\n]{1,256})</(?P=tag)>", re.I)
_SETTER_RX = re.compile(r"(?<![A-Za-z0-9_])(?:set|reset|with|update|change|put|use)_?[A-Za-z_]{0,20}?(?P<noun>password|passwd|passphrase|secret|token|api_?key)"
                        r"[A-Za-z_]{0,12}[ \t]{0,4}\([ \t]{0,20}(?:[^()\n\"']{1,80},[ \t]{0,20})?(?:\"(?P<dq>[^\"\n]{1,256})\"|'(?P<sq>[^'\n]{1,256})')", re.I)

# ── a random value near a cue ──
_LONG_RX = re.compile(r"[A-Za-z0-9_\-+/=.]{32,}")
_NEAR_RX = re.compile(r"pass(?:word|wd|phrase|code)?|pwd|secret|token|key|credential|auth", re.I)
_SSH_BEFORE_RX = re.compile(r"(?:ssh-(?:rsa|ed25519|dss)|ecdsa-sha2-[a-z0-9]+)[ \t]+$")
_UUID_RX = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
_PUBLIC_ID_RX = re.compile(r"(?:req|msg|chatcmpl|resp|run|step|thread|asst|toolu|call|file|batch|evt|trace|span)[\-_]")     # ids an API returns
_HASH_BEFORE_RX = re.compile(r"(?i)hash|sha|md5|digest|checksum|commit|\brev\b|etag|nonce|salt|fingerprint|hex|\bid\b")
# `trace_id=`, `"requestId": "`: an identifier a system hands out. Not `session_id` or `secret_id`, which can be a credential.
_ID_BEFORE_RX = re.compile(r"(?i)(?:trace|span|parent|request|req|correlation|event|run|job|build|commit|message|msg|transaction|tenant|client|app"
                           r"|project|user|org|object|record|deployment|container|image|instance|resource|node|pod|snapshot|order|invoice"
                           r"|customer|account|subscription|price|product)[_\-]?id[\"']?[ \t]{0,8}[:=]?[ \t]{0,8}[\"']?$")


def shannon_entropy(s):
    """Shannon entropy in bits per character."""
    if not s:
        return 0.0
    n = len(s)
    return -sum((c / n) * math.log2(c / n) for c in Counter(s).values())


def _word_share(s):
    """Share of `s` covered by words: capitalised or lowercase runs of two letters or more."""
    return sum(map(len, re.findall(r"[A-Z]?[a-z]{2,}|[A-Z]{3,}", s))) / max(1, len(s))


def words_of(identifier):
    return [p.lower() for p in re.split(r"[_.\-]+|(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])", identifier) if p]


def kind_of(identifier):
    """"password", "lone" (a bare PASS or pw), "secret" or "weak" when the identifier names a value worth hiding, else None."""
    words = words_of(identifier)
    if words in (["pass"], ["pw"]):
        return "lone"
    last, kind = -1, None
    for i, word in enumerate(words):
        if _PASSWORD_WORD_RX.match(word) and not (word in ("pass", "pw") and i != len(words) - 1):
            last, kind = i, "password"
        elif _SECRET_WORD_RX.match(word) or (i and (words[i - 1], word) in _KEY_PAIRS):
            last, kind = i, "password" if kind == "password" else "secret"
        elif word in _WEAK_WORDS and kind is None:
            last, kind = i, "weak"
    if kind is None or _NOT_A_VALUE_WORDS.intersection(words) or _ABOUT_WORDS.intersection(words[last + 1:]):
        return None
    return kind


def _cue_kind(cue):
    bare = re.sub(r"[ _\-]", "", cue.lower())
    if bare.startswith(("pass", "pw")):
        return "password"
    return "weak" if bare in ("key", "keys") else "secret"


def _names_a_secret(v, camel=True):
    """`clientSecret`, `DB_PASSWORD`, `db_password`: the NAME of a secret, not a secret."""
    if not (re.fullmatch(r"[A-Za-z_][A-Za-z0-9_\-]*", v) and _CUE_INSIDE_RX.search(v)):
        return False
    if v.isupper() and "_" in v:
        return True
    return not _DIGIT_RX.search(v) and bool(re.search(r"[_\-]|[a-z][A-Z]" if camel else r"_", v))


def env_name(cue, kind):
    """The variable to suggest: the identifier the person already used when it reads like one, else one for the kind of cue."""
    if re.fullmatch(r"[A-Z][A-Z0-9_]{2,63}", cue) and re.search(r"KEY|TOKEN|SECRET|PASS|PWD|CRED", cue) and "_" in cue:
        return cue
    bare = re.sub(r"[^a-z]", "", cue.lower())
    if kind in ("password", "lone"):
        return "APP_PASSWORD"
    if "token" in bare:
        return "API_TOKEN"
    return "API_SECRET" if "secret" in bare else "API_KEY"


def _bare(text):
    """An unquoted value as far as it goes: inside a string in source code it ends at an escape, in a form body at the next field."""
    text = _ESCAPE_RX.split(text, 1)[0]
    field = _FIELD_RX.search(text)
    return text[:field.start()] if field and _FORM_REST_RX.fullmatch(text, field.start()) else text


def unwrapped(text):
    """(where the value starts, the value): `X</p>` and `<td>X</td>` glued into one word are the value X, so its tags are cut off
    and what is between them is judged."""
    if not _CLOSING_TAG_RX.search(text):
        return 0, text
    tags = _TAGS_RX.match(text)
    start = tags.end() if tags else 0
    inner = _CLOSING_TAG_RX.split(text[start:], 1)[0]
    return start, "" if re.match(r"<[A-Za-z!/]", inner) else inner      # "</label><input": the next tag, not a value


def trim(text):
    """An unquoted value without the punctuation of what surrounds it. A trailing `.`, `,` or `;` goes; a closer that opens nothing, or a
    block's colon, goes only when what is left is a name or a piece of code, so a generated password keeps its last character."""
    text = text.rstrip(",;.")
    extra = {close: text.count(close) - text.count(opener) for close, opener in ((")", "("), ("]", "["), ("}", "{"))}
    end = len(text)
    while end:
        last = text[end - 1]
        if extra.get(last, 0) > 0:
            extra[last] -= 1
        elif not (last in ",;." or (last == ":" and end > 1)):
            break
        end -= 1
    rest = text[:end]
    return rest if end == len(text) or _IDENTIFIER_RX.fullmatch(rest) or is_code(rest) else text


def _unpunctuated(text):
    """A value read from a sentence: "!" and "?" end the sentence unless the rest already looks like a password."""
    text = trim(text)
    core = text.rstrip("!?:")
    return text if _DIGIT_RX.search(core) or _MARK_RX.search(core) else core


def _opens_attribute(view, end, text):
    return bool(_ATTRIBUTE_RX.fullmatch(text)) and view[end:end + 1] in ('"', "'", "`", "{")


def _never(v):
    """Never the secret itself, in a sentence or in code: a reference, a placeholder, a path, a link, an address, a version, a date, a name."""
    low = v.lower()
    if v.startswith(("</", "([", "&lt;")) or re.search(r"</[A-Za-z][\w.\-]{0,40}>$", v):
        return True                                            # a closing tag, a Markdown link, escaped markup
    if (reference(v) or placeholder(v) or template(v) or v.startswith(("./", "../", "~/", "data:"))
            or set(low) <= set("*x•.-_") or re.fullmatch(r"[#?:][A-Za-z_]*[:,]?", v) or re.match(r"[A-Za-z][A-Za-z0-9+.\-]{0,30}://", v)
            or _REDIRECT_RX.fullmatch(v)):
        return True
    if (_NAMING_RX.fullmatch(v) or _TECH_RX.fullmatch(v) or re.fullmatch(r"/.*[\[\]^$*+?{}|\\].*/[a-z]{0,5}", v)
            or (v[0] == "{" and (v.endswith("}") or '":' in v)) or re.match(r"\{[\w$.\-]{1,40}:|\^?\.\*", v)):   # {key:..  .*regex
        return True
    if v[0] == "/" and (v == low or _word_share(v) >= 0.5 or re.search(r"\.[A-Za-z0-9]{1,8}$", v)):
        return True                                            # a path; base64 may start with a slash too
    path = v.lstrip("([")
    if re.fullmatch(r"[\w.\-~]*(?:/[\w.\-~]*)+\)?", path) and (re.search(r"\.[A-Za-z0-9]{1,8}\)?$", path) or path == path.lower()):
        return True
    return bool(_ADDRESS_RX.fullmatch(v) or _VERSION_RX.match(v) or _DATE_RX.match(v))


def _expression(v):
    """`v`, written without quotes, is code: it names or computes something rather than being it."""
    low = v.lower()
    if low in _KEYWORDS or low.rstrip("?![]") in _TYPES:
        return True
    return not _HUMAN_CALL_RX.fullmatch(v) and is_code(v)


def _weak(v):
    """A value next to a bare `key`, `auth` or `login`: only a long mix that is not a name."""
    return bool(len(v) >= 12 and _DIGIT_RX.search(v) and _LETTER_RX.search(v) and "/" not in v and ":" not in v
                and _word_share(v) < 0.7                       # "userProfileV2Cache" is a name
                and not re.fullmatch(r"[0-9a-fA-F\-]+|[a-z0-9]+(?:[_\-][a-z0-9]+)+|[A-Z0-9]+(?:_[A-Z0-9]+)+", v))


def written_out(value, kind, quoted, bare_words=False, phrase=False, literal=False):
    """True when `value`, in a code or config construct, is a credential written out. `bare_words`: the construct makes an unquoted word
    a value (an .env line, a shell flag) rather than a variable name. `literal`: an env line, where only a plain call or member is code."""
    v = value.strip()
    low = v.lower()
    if len(v) < 4 or low in _SETTINGS or low in _STOPWORDS or low in DEV_DEFAULTS:
        return False
    # Code first: it is what most long unquoted values in a program are, and it costs the least to see.
    if not quoted and " " not in v and ((_expression(v) and not (literal and _SYMBOLS.intersection(v)))
                                         or (not bare_words and _VARIABLE_RX.fullmatch(v))):
        return False
    if _never(v) or _FIXTURE_RX.search(v) or re.search(r"(.)\1{7}", v):
        return False                                           # "AAAAAAAA" is padding
    if " " in v:
        return phrase and not _MESSAGE_WORDS.intersection(low.split())
    if _names_a_secret(v):
        return False
    letters, digits, marks = bool(_LETTER_RX.search(v)), bool(_DIGIT_RX.search(v)), bool(_MARK_RX.search(v))
    if kind == "weak":
        return _weak(v)
    if kind in ("password", "lone"):
        if kind == "lone":
            return letters and digits                          # "PASS": "..." is as likely a test result as a password
        if not letters:
            return len(v) >= 6
        if digits or marks:
            return True
        return (quoted or bare_words) and len(v) >= 6 and not re.search(r"[a-z][A-Z]|_", v)
    if not letters:
        return False                                           # a count, an id, a port
    if digits:
        return len(v) >= 8 or (len(v) >= 6 and bool(_STRONG_MARK_RX.search(v)))
    return (len(v) >= 8 and bool(_STRONG_MARK_RX.search(v))) or (len(v) >= 12 and _word_share(v) < 0.5)


def _clause_ends(after):
    """A sentence stops there, or goes on with a joining word ("... for the db"), rather than with the rest of a phrase ("case sensitive")."""
    return bool(re.match(r"[\"'`)\]]{0,3}(?:[ \t]{0,40}(?:$|</|[.,;!?\r\n\-(]|(?:and|but|so|then|btw|please|pls|thanks|thx|for|on|to|if|now|because|when)\b))",
                         after, re.I | re.M))


def _said(value, kind, after="", quoted=False):
    """True when `value`, stated in a sentence ("the password is X"), is a credential. `after` is the text that follows it."""
    v = value.strip()
    low = v.lower()
    if len(v) < 3 or low in _SETTINGS or low in _SAID_NOT or _never(v) or _names_a_secret(v, camel=False):
        return False
    if " " in v:
        return quoted and kind == "password" and not _MESSAGE_WORDS.intersection(low.split())
    if not quoted and _expression(v):
        return False
    letters, digits, marks = bool(_LETTER_RX.search(v)), bool(_DIGIT_RX.search(v)), bool(_MARK_RX.search(v))
    if kind == "weak":
        return _weak(v)
    if not letters:
        return len(v) >= 6 and (kind in ("password", "secret"))
    if kind in ("password", "lone"):
        return digits or marks or (len(v) >= 4 and not _WORD_ENDINGS_RX.search(low) and (quoted or _clause_ends(after)))
    if digits or marks:
        return len(v) >= 6
    return (quoted and len(v) >= 6 and not _WORD_ENDINGS_RX.search(low)) or (len(v) >= 12 and _word_share(v) < 0.5)


def _config_line(view, start, end):
    """The assignment is all there is on its line, as in a config file."""
    before = view[max(0, start - 100):start]
    before = before[before.rfind("\n") + 1:]
    after = view[end:end + 100].split("\n", 1)[0]
    return bool(re.fullmatch(r"[ \t]*(?:(?:-|export)[ \t]{1,4})?[\"']?", before)) and not after.strip(" \t\r\"'")


def _env_line(view, m):
    """`NAME=value` in upper case with nothing around the sign: .env and shell syntax, where what follows is the value itself."""
    name = m.group(1)
    return (m.group(2) == "=" and name == name.upper() and view[m.end(1):m.end(1) + 1] == "="
            and view[m.end():m.end() + 1] not in (" ", "\t"))


def _word_is_a_value(view, m, start, text):
    """Where an unquoted word is the value and not a variable's name: `NAME=word` in upper case (.env, shell), a lower-case word that
    is all there is on a config line (`password: word`, `password=word`), a URL query (`?password=word`)."""
    name, connector = m.group(1), m.group(2)
    tight = connector == "=" and view[m.end(1):m.end(1) + 1] == "=" and view[m.end():m.end() + 1] not in (" ", "\t")
    if tight and name == name.upper():
        return True
    if not re.fullmatch(r"[a-z]{6,}", text) or text in _PLAIN_WORDS:
        return False
    if tight and view[max(0, m.start(1) - 1):m.start(1)] in ("?", "&"):
        return True
    return (tight or connector == ":") and _config_line(view, m.start(1), start + len(text))


def _assigned(view):
    for m in _ASSIGN_RX.finditer(view):
        cue, connector = m.group(1), m.group(2)
        kind = kind_of(cue)
        if not kind or FIXTURE_NAMES.intersection(words_of(cue)):
            continue
        at = m.end()
        if connector == ":" and view[max(0, m.start(1) - 2):m.start(1)] == "${":
            if view[at:at + 1] not in ("-", "=", "?", "+"):
                continue
            at += 1                                            # "${TOKEN:-default}": the default is the value
        value = _VALUE_RX.match(view, at)
        default = at > m.end()
        if not value:
            if kind == "password" and connector == ":":
                lone = _NEXT_LINE_RX.match(view, at)
                if lone and _said(lone.group(1), kind):
                    yield lone.start(1), lone.end(1), "generic-assignment", env_name(cue, kind)
            continue
        group = value.lastgroup
        text, begin = value.group(group), value.start(group)
        literal = group == "bare" and _env_line(view, m)
        if literal:
            text = _ESCAPE_RX.split(_ENV_VALUE_RX.match(view, begin).group(0), 1)[0]
            around = view[max(0, m.start(1) - 1):m.start(1)]
            if around in ('"', "'", "`"):
                text = text.split(around, 1)[0]                # "-e 'NAME=value'": the value ends with the quoted word
            elif around in ("(", "[", "{"):
                text = trim(text)
            text = text.rstrip(";,")
        elif group == "bare":
            text = _bare(text)
            if default:
                text = text.split("}", 1)[0]                   # "${TOKEN:-default}" ends with its brace
            if _opens_attribute(view, value.end(), text):
                continue
            if view[max(0, m.start(1) - 1):m.start(1)] in ("?", "&"):
                text = re.split(r"[&#]", text, 1)[0]           # a query parameter ends at the next one
        elif text.endswith(("-", "_", ".", ":", "/")) and re.match(r"[ \t]{0,8}\+", view[value.end():value.end() + 10]):
            continue                                           # "sk-..-" + rest: the first half of a value made at run time
        skip, text = unwrapped(text)
        begin += skip
        if group == "bare" and not literal:
            text = trim(text)
        if not text:
            continue
        bare_words = group == "bare" and _word_is_a_value(view, m, begin, text)
        if written_out(text, kind, group != "bare", bare_words, "phrase" in cue.lower(), literal):
            yield begin, begin + len(text), "generic-assignment", env_name(cue, kind)


def _stated(view):
    """"the password is X", "password for the db: X"."""
    for m in _STATED_RX.finditer(view):
        cue = m.group("cue")
        kind = _cue_kind(cue)
        if kind != "password" and (m.group("about").split()[:1] == ["to"] or "\n" in m.group("gap")):
            continue                                        # "the secret to good tests is ..."
        group = next(g for g in ("dq", "sq", "bq", "bare") if m.group(g) is not None)
        text, begin = m.group(group), m.start(group)
        if group == "bare":
            text = _bare(text)
            if _opens_attribute(view, m.end(group), text):
                continue
            if view[max(0, m.start() - 1):m.start()] in ("?", "&"):
                text = re.split(r"[&#]", text, 1)[0]
        skip, text = unwrapped(text)
        begin += skip
        if group == "bare":
            text = _unpunctuated(text)
        if not text:
            continue
        after = view[begin + len(text):begin + len(text) + 60]
        lead = view[max(0, m.start() - 80):m.start()]
        sentence = m.group("word") or m.group("about") or PROSE_BEFORE_RX.search(lead[lead.rfind("\n") + 1:])
        if sentence:
            hit = _said(text, kind, after, group in ("dq", "sq"))      # `backticks` mark a code word, not a value
        else:
            hit = written_out(text, kind, group != "bare", phrase="phrase" in cue.lower())
        if hit:
            yield begin, begin + len(text), "value-after-cue", env_name(cue, kind)


def _mentioned(view):
    """"use token X", "ssh in with password X": no linking word, so the value has to look typed by a machine or a person, not prose."""
    for m in _MENTIONED_RX.finditer(view):
        cue = m.group("cue")
        kind = _cue_kind(cue)
        skip, value = unwrapped(_bare(m.group("val")))
        value, begin = _unpunctuated(value), m.start("val") + skip
        if _opens_attribute(view, begin + len(value), value):
            continue
        if len(value) < (6 if kind == "password" else 8) or value.lower() in _TECH_WORDS or value[0] in "-$=:":
            continue
        typed = _MARK_RX if kind == "password" else _DIGIT_RX
        if _LETTER_RX.search(value) and (_DIGIT_RX.search(value) or typed.search(value)) and _said(value, kind):
            yield begin, begin + len(value), "value-after-cue", env_name(cue, kind)


def _reversed(view):
    """"X is the password"."""
    for m in _REVERSED_RX.finditer(view):
        skip, value = unwrapped(m.group("val"))
        cue, begin = m.group("cue"), m.start("val") + skip
        kind = _cue_kind(cue)
        if not (_DIGIT_RX.search(value) or _STRONG_MARK_RX.search(value)) and (kind != "password" or len(value) < 6):
            continue
        if _said(value, kind, view[m.end():m.end() + 60]):
            yield begin, begin + len(value), "value-after-cue", env_name(cue, kind)


def _flagged(view):
    """`--password X`, `--api-key=X`."""
    for m in _FLAG_RX.finditer(view):
        flag = m.group("flag")
        kind = "password" if re.search(r"pass|pwd|pw$", flag, re.I) else "secret"
        group = next(g for g in ("dq", "sq", "bare") if m.group(g) is not None)
        text = m.group(group)
        if group == "bare" and re.fullmatch(r"--?[A-Za-z][\w\-]{0,60}", text):
            continue                                           # "--password --verbose": the next flag
        skip, text = unwrapped(text)
        begin = m.start(group) + skip
        if group == "bare":
            text = trim(text)
        if not text:
            continue
        after = view[begin + len(text):begin + len(text) + 40]
        command = re.match(r"[\"']?[ \t]{0,40}(?:$|</|[\-;&|\\)`])", after, re.M) is not None   # the line reads as a command, not a sentence
        if written_out(text, kind, group != "bare", bare_words=command):
            yield begin, begin + len(text), "command-line-password", env_name(flag, kind)


def _tagged(view):
    """`<password>X</password>`."""
    for m in _TAG_RX.finditer(view):
        tag, text = m.group("tag"), m.group("val").strip()
        kind = kind_of(tag)
        if kind and text and written_out(text, kind, True):
            at = m.start("val") + m.group("val").find(text)
            yield at, at + len(text), "generic-assignment", env_name(tag, kind)


def _set_by_call(view):
    """`user.setPassword("X")`, `set_token(client, 'X')`."""
    for m in _SETTER_RX.finditer(view):
        noun = m.group("noun")
        kind = "password" if "pass" in noun.lower() else "secret"
        group = "dq" if m.group("dq") is not None else "sq"
        if written_out(m.group(group), kind, True):
            yield m.start(group), m.end(group), "generic-assignment", env_name(noun, kind)


def cue_findings(view):
    """(start, end, shape, env name) for every value given for a cue in `view`."""
    rows = [m.span() for m in _DB_ERROR_RX.finditer(view)]
    starts = [begin for begin, _ in rows]
    for source in (_assigned, _stated, _mentioned, _reversed, _flagged, _tagged, _set_by_call):
        for found in source(view):
            i = bisect.bisect_right(starts, found[0]) - 1
            if i < 0 or found[0] >= rows[i][1]:                # not inside a database's "Key (...)=(...)"
                yield found


def _random_looking(run):
    """A long run that reads as random rather than as a name: it has digits, a long mixed part, and is not mostly words."""
    if len(_LETTER_RX.findall(run)) < 4 or len(_DIGIT_RX.findall(run)) < 2 or shannon_entropy(run) < 3.5:
        return False
    if not any(len(part) >= 12 and _DIGIT_RX.search(part) and _LETTER_RX.search(part) for part in re.split(r"[\-_./+=]+", run)):
        return False                                       # pod names, dated slugs, versioned file names have only short mixed parts
    return _word_share(run) < 0.65 or len(re.findall(r"[0-9]+", run)) >= 4


def _in_public_key(view, at):
    begin = view.rfind("-----BEGIN", max(0, at - 4000), at)
    return begin >= 0 and "PUBLIC KEY" in view[begin:begin + 60] and view.find("-----END", begin, at) < 0


def _plainly_public(view, start, run):
    """A long run that is a hash, an id, an address, a path, a link, a name ending in a hex id, or a public key."""
    before = view[max(0, start - 40):start]
    return bool(
        _UUID_RX.fullmatch(run)
        or re.fullmatch(r"[0-9a-fA-F]{40}|[0-9a-fA-F]{64,}|0x[0-9a-fA-F]{40}|[0-9a-f]+(?:-[0-9a-f]+)+", run)     # past 64 hex: data
        or (re.fullmatch(r"[0-9a-fA-F]+", run) and _HASH_BEFORE_RX.search(before))
        or re.search(r"(?i)(?:sha-?(?:1|256|384|512)|md5|h1)[:=][ \t]?$", before) or before.endswith("#")     # "#...": a spot on a page
        or _PUBLIC_ID_RX.match(run) or re.fullmatch(r"(?:[a-z]+[\-_./])+[0-9a-f]{7,64}", run)     # a branch, a container, a build
        or re.match(r"(?:[a-z0-9\-]+\.)+[a-z]{2,}/", run)                                          # a link without its scheme
        or run.startswith(("/", "./", "../", "sha1-", "sha256-", "sha384-", "sha512-"))
        or ("/" in run and (re.search(r"\.[A-Za-z0-9]{1,8}$", run) or run == run.lower()))
        or "base64," in before or _ID_BEFORE_RX.search(before) or _SSH_BEFORE_RX.search(before) or _in_public_key(view, start))


def near_a_cue(view):
    """(start, end, shape, env name) for every long random value within 80 characters of a cue word."""
    cues = [(m.start(), m.group(0)) for m in _NEAR_RX.finditer(view)]
    starts = [at for at, _ in cues]
    if not starts:
        return
    for m in _LONG_RX.finditer(view):
        head = re.match(r"(?:[\w.\-]{1,60}=(?=[^=]{8}))?", m.group(0)).end()
        start = m.start() + head
        run = view[start:m.end()].rstrip(".")
        if not 32 <= len(run) <= 512 or _NEAR_RX.search(run) or _FIXTURE_RX.search(run):
            continue                                        # longer than any key: data (an image, a certificate)
        i = bisect.bisect_left(starts, start - 80)
        if i < len(starts) and starts[i] <= start + len(run) + 80 and not _plainly_public(view, start, run) and _random_looking(run):
            yield start, start + len(run), "random-value-near-cue", env_name(cues[i][1], _cue_kind(cues[i][1]))
