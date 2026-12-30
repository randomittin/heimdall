#!/usr/bin/env python3
"""secret_shapes: what counts as a key, a password or a token in a piece of text.

`findings(text)` returns [(shape, value, name)]: `value` is an exact slice of `text` (callers redact by replacing it) and `name` the .env
variable to suggest. `detect(text)` is the same without the names. Stdlib only, so bin/lib/paste_secret_filter.py and the phone-side
modules can load it by path.

Looked for here: vendor shapes (also glued to words, written in pieces over lines, with spaces or as joined strings, with invisible
characters inside, base64 or URL encoded), passwords inside connection URLs, private-key blocks (whole or cut off), Authorization and
command-line credentials. A value given for a named cue ("DB_PASSWORD=...", "the password is ...", "use token ...") and a long random
value near a cue word are bin/lib/secret_values.py. Ordinary text must pass: env lookups, $NAMES, placeholders, hashes, UUIDs, paths,
code that handles a secret, and prose about passwords.

Every pattern is bounded or anchored: this runs on every prompt that passes the shell pre-filter.
"""
import base64
import binascii
import bisect
import os
import re
import sys
import unicodedata
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.append(HERE)          # loaded by path, or run with -I: the sibling module is not on sys.path by itself
from secret_code import placeholder, reference  # noqa: E402
from secret_commands import command_findings  # noqa: E402
from secret_forms import escaped_findings, form_findings  # noqa: E402
from secret_values import DEV_DEFAULTS, cue_findings, near_a_cue, shannon_entropy  # noqa: E402,F401

# ── vendor shapes: (shape, env name, pattern). Recognised on shape alone, with no left boundary, so a key glued to words is found. ──
VENDORS = [
    ("anthropic-api-key", "ANTHROPIC_API_KEY", r"sk-ant-(?:api|admin|oat|ort)[0-9]{2}-[A-Za-z0-9_\-]{20,}"),
    ("anthropic-api-key", "ANTHROPIC_API_KEY", r"sk-ant-[A-Za-z0-9_\-]{28,}"),
    ("openrouter-api-key", "OPENROUTER_API_KEY", r"sk-or-v1-[A-Za-z0-9]{32,}"),
    ("openai-api-key", "OPENAI_API_KEY", r"sk-(?:proj|svcacct|admin)-[A-Za-z0-9_\-]{20,}"),
    ("openai-api-key", "OPENAI_API_KEY", r"sk-(?![a-f0-9]{32,}(?![A-Za-z0-9]))[A-Za-z0-9]{32,}"),
    ("sk-api-key", "API_KEY", r"(?<![A-Za-z])sk-[a-f0-9]{32,}"),                      # hex bodies; "task-<hex>" is not one
    ("stripe-secret-key", "STRIPE_SECRET_KEY", r"(?:sk|rk)_(?:live|test)_[A-Za-z0-9]{16,}"),
    ("stripe-webhook-secret", "STRIPE_WEBHOOK_SECRET", r"whsec_[A-Za-z0-9]{24,}"),
    ("razorpay-key", "RAZORPAY_KEY_SECRET", r"rzp_(?:live|test)_[A-Za-z0-9]{12,}"),
    ("huggingface-token", "HF_TOKEN", r"(?:hf_|api_org_)[A-Za-z0-9]{30,}"),
    ("npm-token", "NPM_TOKEN", r"npm_[A-Za-z0-9]{30,}"),
    ("gitlab-token", "GITLAB_TOKEN", r"gl(?:pat|ptt|dt|rt|soat|cbt|imt|ft|oas|agent)-[A-Za-z0-9_\-]{20,}"),
    ("sendgrid-api-key", "SENDGRID_API_KEY", r"SG\.[A-Za-z0-9_\-]{16,}\.[A-Za-z0-9_\-]{30,}"),
    ("twilio-key", "TWILIO_AUTH_TOKEN", r"(?<![A-Z0-9])(?:SK|AC)[0-9a-f]{32}"),
    ("slack-token", "SLACK_BOT_TOKEN", r"xox[abdeoprs]-[0-9A-Za-z\-]{10,}"),
    ("slack-token", "SLACK_APP_TOKEN", r"xapp-[0-9]-[A-Za-z0-9\-]{20,}"),
    ("slack-webhook", "SLACK_WEBHOOK_URL", r"hooks\.slack\.com/(?:services|workflows|triggers)/[A-Za-z0-9_\-/]{20,}"),
    ("discord-webhook", "DISCORD_WEBHOOK_URL", r"discord(?:app)?\.com/api/webhooks/[0-9]{16,}/[A-Za-z0-9_\-]{40,}"),
    ("discord-bot-token", "DISCORD_BOT_TOKEN", r"(?<![A-Za-z0-9])[MNO][A-Za-z0-9_\-]{23,27}\.[A-Za-z0-9_\-]{6}\.[A-Za-z0-9_\-]{27,40}"),
    ("telegram-bot-token", "TELEGRAM_BOT_TOKEN", r"(?<![0-9])[0-9]{8,10}:[A-Za-z0-9_\-]{35}"),
    ("digitalocean-token", "DIGITALOCEAN_TOKEN", r"do[opr]_v1_[a-f0-9]{40,}"),
    ("vercel-token", "VERCEL_TOKEN", r"vc[piakr]_[A-Za-z0-9]{24,}"),
    ("vercel-token", "BLOB_READ_WRITE_TOKEN", r"vercel_blob_rw_[A-Za-z0-9_]{20,}"),
    ("github-token", "GITHUB_TOKEN", r"gh[pousr]_[A-Za-z0-9]{30,}"),
    ("github-pat", "GITHUB_TOKEN", r"github_pat_[A-Za-z0-9_]{50,}"),
    ("aws-access-key-id", "AWS_ACCESS_KEY_ID", r"(?:AKIA|ASIA)[0-9A-Z]{16}"),
    ("google-api-key", "GOOGLE_API_KEY", r"AIza[0-9A-Za-z_\-]{35}"),
    ("google-oauth-secret", "GOOGLE_CLIENT_SECRET", r"(?:GOCSPX-[A-Za-z0-9_\-]{20,}|ya29\.[A-Za-z0-9_\-]{30,})"),
    ("groq-api-key", "GROQ_API_KEY", r"gsk_[A-Za-z0-9]{40,}"),
    ("xai-api-key", "XAI_API_KEY", r"xai-[A-Za-z0-9]{40,}"),
    ("replicate-token", "REPLICATE_API_TOKEN", r"r8_[A-Za-z0-9]{30,}"),
    ("perplexity-api-key", "PERPLEXITY_API_KEY", r"pplx-[A-Za-z0-9]{40,}"),
    ("shopify-token", "SHOPIFY_ACCESS_TOKEN", r"shp(?:at|ss|ca|pa)_[a-fA-F0-9]{32,}"),
    ("square-token", "SQUARE_ACCESS_TOKEN", r"sq0(?:atp|csp)-[A-Za-z0-9_\-]{20,}"),
    ("atlassian-token", "ATLASSIAN_API_TOKEN", r"ATATT3[A-Za-z0-9_\-=]{20,}"),
    ("linear-api-key", "LINEAR_API_KEY", r"lin_api_[A-Za-z0-9]{30,}"),
    ("notion-token", "NOTION_TOKEN", r"(?:ntn_|secret_)[A-Za-z0-9]{40,}"),
    ("supabase-key", "SUPABASE_SERVICE_ROLE_KEY", r"(?:sbp_|sb_secret_)[A-Za-z0-9_\-]{20,}"),
    ("postman-api-key", "POSTMAN_API_KEY", r"PMAK-[a-f0-9]{24}-[a-f0-9]{34}"),
    ("pypi-token", "PYPI_API_TOKEN", r"pypi-AgEIcHlwaS5vcmc[A-Za-z0-9_\-]{30,}"),
    ("mailgun-api-key", "MAILGUN_API_KEY", r"(?<![A-Za-z0-9])key-[a-f0-9]{32}"),
    ("mailchimp-api-key", "MAILCHIMP_API_KEY", r"(?<![A-Za-z0-9])[a-f0-9]{32}-us[0-9]{1,2}(?![0-9])"),
    ("doppler-token", "DOPPLER_TOKEN", r"dp\.(?:pt|st|sa|ct|scim|audit)\.[A-Za-z0-9]{40,}"),
    ("databricks-token", "DATABRICKS_TOKEN", r"dapi[a-f0-9]{32}"),
    ("netlify-token", "NETLIFY_AUTH_TOKEN", r"nfp_[A-Za-z0-9]{30,}"),
    ("figma-token", "FIGMA_TOKEN", r"figd_[A-Za-z0-9_\-]{30,}"),
    ("resend-api-key", "RESEND_API_KEY", r"re_[A-Za-z0-9]{8}_[A-Za-z0-9]{24,}"),
    ("sentry-token", "SENTRY_AUTH_TOKEN", r"sntrys_[A-Za-z0-9_\-+/=]{40,}"),
    ("tavily-api-key", "TAVILY_API_KEY", r"tvly-[A-Za-z0-9\-]{24,}"),
    ("azure-storage-key", "AZURE_STORAGE_KEY", r"AccountKey=[A-Za-z0-9+/]{60,}={0,2}"),
    ("jwt", "AUTH_TOKEN", r"eyJ(?:(?!eyJ)[A-Za-z0-9_\-]){8,}\.eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"),   # the header stops at another "eyJ": linear
]
_VENDOR_RX = [(shape, name, re.compile(rx)) for shape, name, rx in VENDORS]
_ARN_RX = re.compile(r"\barn:[a-z\-]*:[^\s\"']+")

SHAPE_NAMES = {"private-key-pem": "PRIVATE_KEY", "connection-url-password": "DATABASE_URL", "bearer-token": "API_TOKEN",
               "basic-auth-password": "API_PASSWORD", "command-line-password": "DB_PASSWORD"}

_INVISIBLE = {0x034F, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180E} | set(range(0xFE00, 0xFE10))
_JOIN_RX = re.compile(r"[\"'`][ \t]{0,8}\+[ \t]{0,8}[\"'`]")
_PIECE_RX = re.compile(r"[^\s\\]+")
_B64_RX = re.compile(r"(?<![A-Za-z0-9+/_\-])[A-Za-z0-9+/_\-]{16,}={0,2}")
_PCT_RX = re.compile(r"[^\s\"'<>&?=,;]{8,600}")
_URL_RX = re.compile(r"[A-Za-z][A-Za-z0-9+.\-]{1,30}://[^\s/@:'\"`]{0,128}:([^\s/@'\"`]{1,256})@")
_HOST_RX = re.compile(r"\[[0-9A-Fa-f:]{2,45}\]|[^\s/:?#\"'`,\[\]]{1,255}")
_PLACEHOLDER_URL_PASSWORDS = {"password", "pass", "passwd", "pwd", "secret", "changeme", "user", "token"}
_PEM_HEAD_RX = re.compile(r"-----BEGIN[A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----")
_PEM_END_RX = re.compile(r"-----END[A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----")
_PEM_CUT_RX = re.compile(r"(?:\s|\\[rn])*[A-Za-z0-9+/=]{16,}(?:(?:\s|\\[rn])+[A-Za-z0-9+/=]{4,})*")
_BEARER_RX = re.compile(r"\b[Bb]earer[ \t]{1,8}([A-Za-z0-9._~+/\-]{12,}={0,2})")
_BASIC_RX = re.compile(r"\b[Bb]asic[ \t]{1,8}([A-Za-z0-9+/]{8,}={0,2})")
_CURL_RX = re.compile(r"\bcurl\b[^\n]{0,300}?[ \t](?:-u|--user)(?:[ \t]{1,8}|=)[\"']?[^\s:\"']{1,128}:([^\s\"']{3,256})")
_CREDS_RX = re.compile(r"\b(?:[Cc]reds?|[Cc]redentials?|[Ll]og[ \-]?in)(?![\w\-.])(?:[ \t]{0,8}(?:are|is|:|=)[ \t]{0,8}|[ \t]{1,8})[\"']?"
                       r"[^\s/:\"',]{1,64}(?:[ \t]{1,8}/[ \t]{1,8}|:)(?=[^\s\"',]{0,200}?[0-9!@#$%^&*])([^\s\"',]{3,256})")
_URL_HOSTS_RX = re.compile(r"[A-Za-z][A-Za-z0-9+.\-]{0,30}://(?:[^\s/@\"'`]{0,128}@)?(\[[0-9A-Fa-f:]{2,45}\]|[^\s/:?#\"'`,\[\]]{1,255})")
_DB_HOST_RX = re.compile(r"(?<![\w\-])(?:-h[ \t]{0,4}|--host(?:=|[ \t]{1,4}))[\"']?([^\s\"'`;|&]{1,255})")


def _vendor_hits(view):
    for shape, name, rx in _VENDOR_RX:
        for m in rx.finditer(view):
            if not placeholder(m.group(0)):
                yield m.start(), m.end(), shape, name


def _key_piece(piece, previous):
    """Could `piece` be the next part of a key written in parts, rather than the next word of a sentence?"""
    return bool(re.search(r"[0-9]|.[A-Z]", piece)) or (len(piece) <= 2 and len(previous) <= 2)


def _in_pieces(view):
    """Vendor shapes written over lines, with spaces, as joined strings or letter by letter."""
    joined = _JOIN_RX.sub(lambda m: " " * len(m.group(0)), view)
    pieces, offsets, total = [], [], 0
    for m in _PIECE_RX.finditer(joined):
        offsets.append(total)
        pieces.append((m.start(), m.group(0)))
        total += len(m.group(0))
    compact = "".join(piece for _, piece in pieces)

    def place(k):
        i = bisect.bisect_right(offsets, k) - 1
        return pieces[i][0] + (k - offsets[i])

    retries = 0
    for shape, name, rx in _VENDOR_RX:
        at = 0
        while True:
            m = rx.search(compact, at)
            if not m:
                break
            at = m.end()
            first = bisect.bisect_right(offsets, m.start()) - 1
            last = bisect.bisect_right(offsets, m.end() - 1) - 1
            if first == last:
                continue
            end = offsets[first] + len(pieces[first][1])
            for i in range(first + 1, last + 1):
                if end - m.start() >= 12 and not _key_piece(pieces[i][1][:m.end() - offsets[i]], pieces[i - 1][1]):
                    break
                end = min(offsets[i] + len(pieces[i][1]), m.end())
            again = rx.match(compact, m.start(), end)
            if again and re.search(r"[0-9]", again.group(0)) and not placeholder(again.group(0)):
                yield place(m.start()), place(again.end() - 1) + 1, shape, name
            elif retries < 100:          # a word ending in the prefix swallowed the match: a key may start in a later piece (bounded in all)
                retries += 1
                at = offsets[first] + len(pieces[first][1])


def _decoded(token):
    """The text a base64 token stands for, or "" when it is not base64 of printable ASCII."""
    body = token.rstrip("=").replace("-", "+").replace("_", "/")
    if len(body) % 4 == 1:
        return ""
    try:
        raw = base64.b64decode(body + "=" * (-len(body) % 4), validate=True)
    except (binascii.Error, ValueError):
        return ""
    if any(byte > 126 or (byte < 32 and byte not in (9, 10, 13)) for byte in raw):
        return ""
    return raw.decode("ascii")


def _encoded(view):
    for m in _B64_RX.finditer(view):
        plain = _decoded(m.group(0))
        if plain:
            hit = next(_vendor_hits(plain), None)
            if hit:
                yield m.start(), m.end(), "base64-" + hit[2], hit[3]


def _percent_encoded(view):
    """A key whose punctuation was escaped for a URL ("123:AB..." as "123%3AAB...")."""
    if "%" not in view:
        return
    for m in _PCT_RX.finditer(view):
        token = m.group(0)
        if "%" not in token:
            continue
        plain = urllib.parse.unquote(token)
        if plain != token:
            hit = next(_vendor_hits(plain), None)
            if hit:
                yield m.start(), m.end(), "url-encoded-" + hit[2], hit[3]


def _local(host):
    """This machine, or a container next to it (a compose service name has no dot)."""
    h = host.strip("[]").lower().rstrip(".")
    return h in ("localhost", "127.0.0.1", "0.0.0.0", "::1", "host.docker.internal") or (bool(h) and "." not in h and ":" not in h)


def _line_around(view, start, end):
    """The line holding view[start:end], cut to 400 characters either side."""
    before = view[max(0, start - 400):start]
    after = view[end:end + 400]
    return before[before.rfind("\n") + 1:] + view[start:end] + after.split("\n", 1)[0]


def _url_passwords(view):
    for m in _URL_RX.finditer(view):
        password = m.group(1)
        if (len(password) < 3 or password.lower() in _PLACEHOLDER_URL_PASSWORDS or reference(password) or set(password) <= set("*xX.{}")
                or placeholder(password) or re.search(r"%(?:\(\w{1,40}\))?[sdv]|\{\w{0,40}\}", password)):
            continue
        host = _HOST_RX.match(view, m.end())
        if password.lower() in DEV_DEFAULTS and host and _local(host.group(0)):
            continue                                           # postgres://postgres:postgres@localhost: a published default
        yield m.start(1), m.end(1), "connection-url-password", None


def _private_keys(view):
    ends = [(m.start(), m.end()) for m in _PEM_END_RX.finditer(view)]
    starts = [at for at, _ in ends]
    for head in _PEM_HEAD_RX.finditer(view):
        i = bisect.bisect_left(starts, head.end())
        if i < len(ends) and ends[i][1] <= head.end() + 20000:
            if re.search(r"[A-Za-z0-9+/=]{16,}", view[head.end():ends[i][0]]):
                yield head.start(), ends[i][1], "private-key-pem", None
            continue
        body = _PEM_CUT_RX.match(view, head.end())
        if body:
            yield head.start(), body.end(), "private-key-pem", None


def _default_at_home(view, start, end, value, client):
    """A published development default given to a client that is pointed at this machine."""
    if value.lower() not in DEV_DEFAULTS:
        return False
    line = _line_around(view, start, end)
    if client == "curl":
        hosts = _URL_HOSTS_RX.findall(line) or re.findall(r"(?<![\w.\-])(localhost|127\.0\.0\.1)(?![\w\-])", line)
        return bool(hosts) and all(_local(h) for h in hosts)
    return all(_local(h) for h in _DB_HOST_RX.findall(line))   # a database client with no -h talks to this machine


def _headers_and_commands(view):
    for m in _BEARER_RX.finditer(view):
        value = m.group(1)
        mixed_case = re.search(r"[a-z]", value) and re.search(r"[A-Z]", value)
        if (mixed_case or re.search(r"[0-9]", value)) and not placeholder(value):
            yield m.start(1), m.end(1), "bearer-token", None
    for m in _BASIC_RX.finditer(view):
        _user, colon, password = _decoded(m.group(1)).partition(":")
        if colon and len(password) >= 3 and not placeholder(password):
            yield m.start(1), m.end(1), "basic-auth-password", None
    for rx, client in ((_CURL_RX, "curl"), (_CREDS_RX, None)):
        for m in rx.finditer(view):
            value = m.group(1)
            if reference(value) or not set(value) - set("*xX.") or placeholder(value):
                continue
            if rx is _CREDS_RX and (value.startswith("//") or value.split("@")[0].lower() in _PLACEHOLDER_URL_PASSWORDS
                                    or re.search(r"\\[sSdDwWbB]|\][*+{?]", value)):
                continue                                       # the form of a URL, or a pattern: "(user:pass@host)", "\\s*\\S{16,}"
            if client and _default_at_home(view, m.start(), m.end(), value, client):
                continue
            yield m.start(1), m.end(1), "command-line-password", None
    for start, end, client, value in command_findings(view):
        if len(value) < 3 or reference(value) or not set(value) - set("*xX.") or placeholder(value):
            continue
        if client and _default_at_home(view, start, end, value, client):
            continue
        yield start, end, "command-line-password", None


def _normalize(text):
    """(view, index): `text` without invisible characters and with full-width ASCII folded; index[i] is where view[i] came from (None
    when nothing changed)."""
    if text.isascii():
        return text, None
    out, index = [], []
    for at, ch in enumerate(text):
        code = ord(ch)
        if 0xFF01 <= code <= 0xFF5E:
            ch = chr(code - 0xFEE0)
        elif code > 127 and (code in _INVISIBLE or unicodedata.category(ch) == "Cf"):
            continue
        out.append(ch)
        index.append(at)
    return "".join(out), index


def _inside(spans, starts, start, end):
    i = bisect.bisect_right(starts, start) - 1
    return i >= 0 and end <= spans[i][1]


def findings(text):
    """[(shape, value, env name)] for every secret in `text`, in reading order; each value once, and no two overlapping."""
    if not text:
        return []
    view, index = _normalize(text)
    arns = [(m.start(), m.end()) for m in _ARN_RX.finditer(view)]
    arn_starts = [at for at, _ in arns]
    ranked = []
    # A lower rank wins an overlap; within a rank the longer match wins (a whole key block over a key-shaped run inside it).
    for rank, source in enumerate(((_vendor_hits, _in_pieces, _private_keys, _percent_encoded), (_url_passwords,), (_encoded,),
                                   (_headers_and_commands,), (cue_findings, form_findings, escaped_findings), (near_a_cue,))):
        for scan in source:
            for start, end, shape, name in scan(view):
                if rank >= 4 and _inside(arns, arn_starts, start, end):
                    continue                                # an AWS resource name says "secret:" and holds none
                ranked.append((rank, start - end, start, end, shape, name or SHAPE_NAMES.get(shape, "API_KEY")))
    starts, kept = [], []                                   # kept spans never overlap, so a sorted list finds a neighbour quickly
    for _rank, _length, start, end, shape, name in sorted(ranked, key=lambda f: f[:3]):
        if end <= start:
            continue
        i = bisect.bisect_left(starts, end)
        if i and kept[i - 1][1] > start:
            continue
        starts.insert(i, start)
        kept.insert(i, (start, end, shape, name))
    out, seen = [], set()
    for start, end, shape, name in kept:
        value = text[start:end] if index is None else text[index[start]:index[end - 1] + 1]
        if value not in seen:
            seen.add(value)
            out.append((shape, value, name))
    return out


def detect(text):
    """[(shape, value)] for every secret in `text`."""
    return [(shape, value) for shape, value, _name in findings(text)]
