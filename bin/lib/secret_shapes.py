#!/usr/bin/env python3
"""secret_shapes: what counts as a key, a password or a token in a piece of text.

`findings(text)` returns [(shape, value, name)]: `value` is an exact slice of `text` (callers redact by replacing it) and `name` the .env
variable to suggest. `detect(text)` is the same without the names. Stdlib only and standalone, so bin/lib/paste_secret_filter.py and the
phone-side modules can load it by path.

Looked for: vendor shapes (also glued to words, written in pieces over lines, with spaces or as joined strings, with invisible characters
inside, or base64-encoded), passwords inside connection URLs, private-key blocks (whole or cut off), Authorization and command-line
credentials, a value given for a named cue ("DB_PASSWORD=...", "the password is ...", "use token ..."), and a long random value near a cue
word. Next to a cue, a value that cannot be told apart from a secret counts as one. Ordinary text must pass: env lookups, $NAMES,
placeholders, hashes, UUIDs, paths and prose about passwords.

Every pattern is bounded or anchored: this runs on every prompt that passes the shell pre-filter.
"""
import base64
import binascii
import bisect
import math
import re
import unicodedata
from collections import Counter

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
    ("jwt", "AUTH_TOKEN", r"eyJ[A-Za-z0-9_\-]{8,}\.eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"),
]
_VENDOR_RX = [(shape, name, re.compile(rx)) for shape, name, rx in VENDORS]

SHAPE_NAMES = {"private-key-pem": "PRIVATE_KEY", "connection-url-password": "DATABASE_URL", "bearer-token": "API_TOKEN",
               "basic-auth-password": "API_PASSWORD", "command-line-password": "DB_PASSWORD"}

_INVISIBLE = {0x034F, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180E} | set(range(0xFE00, 0xFE10))
_JOIN_RX = re.compile(r"[\"'`][ \t]*\+[ \t]*[\"'`]")
_PIECE_RX = re.compile(r"[^\s\\]+")
_B64_RX = re.compile(r"(?<![A-Za-z0-9+/_\-])[A-Za-z0-9+/_\-]{16,}={0,2}")
_URL_RX = re.compile(r"[A-Za-z][A-Za-z0-9+.\-]{1,30}://[^\s/@:'\"`]{0,128}:([^\s/@'\"`]{1,256})@")
_PLACEHOLDER_URL_PASSWORDS = {"password", "pass", "passwd", "pwd", "secret", "changeme", "user", "token"}
_PEM_HEAD_RX = re.compile(r"-----BEGIN[A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----")
_PEM_END_RX = re.compile(r"-----END[A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----")
_PEM_CUT_RX = re.compile(r"(?:\s|\\[rn])*[A-Za-z0-9+/=]{16,}(?:(?:\s|\\[rn])+[A-Za-z0-9+/=]{4,})*")
_BEARER_RX = re.compile(r"\b[Bb]earer[ \t]+([A-Za-z0-9._~+/\-]{12,}={0,2})")
_BASIC_RX = re.compile(r"\b[Bb]asic[ \t]+([A-Za-z0-9+/]{8,}={0,2})")
_COMMAND_RX = [
    re.compile(r"\bcurl\b[^\n]{0,300}?[ \t](?:-u|--user)(?:[ \t]+|=)[\"']?[^\s:\"']{1,128}:([^\s\"']{3,})"),
    re.compile(r"\b(?:mysql|mariadb|mysqldump)\b[^\n]{0,300}?[ \t]-p([^\s\"'\-][^\s\"']{2,})"),
    re.compile(r"\bsshpass[ \t]+-p[ \t]*[\"']?([^\s\"']{3,})"),
    re.compile(r"\b(?:[Cc]reds?|[Cc]redentials?|[Ll]og[ \-]?in)\b(?:[ \t]*(?:are|is|:|=))?[ \t]*[\"']?[^\s/\"',]{1,64}[ \t]+/[ \t]+"
               r"([^\s\"',]*[0-9!@#$%^&*][^\s\"',]*)"),
]

# ── a value given for a named cue ──
_CUE = r"(?:pass(?:word|wd|phrase|code)|pwd|pw|api[ _\-]?key|secret[ _\-]?key|access[ _\-]?key|private[ _\-]?key|client[ _\-]?secret|secret|token|credential|key)s?"
_ASSIGN_RX = re.compile(r"(?<![A-Za-z0-9_.\-])([A-Za-z_][A-Za-z0-9_.\-]{0,79})[\"'`]?[ \t]*(:=|=>|==|=|:)")
_VALUE_RX = re.compile(r"[ \t]*(?:\"(?P<dq>[^\"\n]{1,512})\"|'(?P<sq>[^'\n]{1,512})'|`(?P<bq>[^`\n]{1,512})`|(?P<bare>[^\s\"'`,;]{1,512}))")
_NEXT_LINE_RX = re.compile(r"[ \t]*\r?\n[ \t]*([^\s\"'`]{3,128})[ \t]*(?=\r?$)", re.M)
_STATED_RX = re.compile(
    r"(?<![A-Za-z0-9_\-])(?P<cue>" + _CUE + r")(?![A-Za-z0-9_\-])"
    r"(?P<about>(?:[ \t]+(?:for|of|on|to)(?:[ \t]+[^\s:=\"'.,;]{1,24}){1,5}?)?)"
    r"(?:[ \t]*(?::=|=>|->|=|:)|[ \t]+(?P<word>is|was|are|equals|set[ \t]+to|changed[ \t]+to|should[ \t]+be)(?![A-Za-z0-9_])(?:[ \t]*:)?)"
    r"(?P<gap>[ \t]*(?:\r?\n[ \t]*)?)"
    r"(?:\"(?P<dq>[^\"\n]{1,200})\"|'(?P<sq>[^'\n]{1,200})'|`(?P<bq>[^`\n]{1,200})`|(?P<bare>[^\s\"'`]{1,200}))", re.I)
# A lookahead keeps one cue from swallowing the next ("the secret password hunter2").
_MENTIONED_RX = re.compile(r"(?<![A-Za-z0-9_\-])(?P<cue>" + _CUE + r")(?=[ \t]+(?P<val>[^\s\"'`]{4,200}))", re.I)
_REVERSED_RX = re.compile(r"(?<![^\s\"'(])(?P<val>[^\s\"']{4,128})[\"']?[ \t]+(?:is|as|was)[ \t]+(?:my|the|our|your)[ \t]+"
                          r"(?P<cue>password|passphrase|passcode|token|secret|api[ _\-]?key)(?![A-Za-z0-9_\-])", re.I)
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
_SETTINGS = set("password passwd secret changeme postgres root guest minioadmin admin redis mysql test testing dummy example foo bar baz "
                "user username none null true false yes no on off string str int bytes bool boolean undefined optional number object value "
                "values xxx default empty".split())
_STOPWORDS = set("required missing wrong incorrect invalid expired not the and for with from into that this these those here there then "
                 "than same different new old blank hidden encrypted hashed valid optional sensitive secure long short strong weak fine okay "
                 "unknown private public shown below above used needed saved kept changed reset generated rotated revoked leaked exposed "
                 "safe unsafe always never now just only also still already what where why how when which who whose your our their his her "
                 "its are was were been being will would should could can may might must have has had does did done get got set see use via "
                 "per out off too very more less some any all each every about after before between during under over again once".split())
_PLACEHOLDERS = ("your_", "your-", "yourkey", "changeme", "change_me", "change-me", "placeholder", "redacted", "insert_", "replace_with",
                 "replace-with", "_here", "-here", "xxxxxxxx", "process.env", "os.environ", "os.getenv", "getenv(", "import.meta.env",
                 "config.get", "secrets.token", "...")
_WORD_ENDINGS_RX = re.compile(r"(?:ed|ing|ly|able|ible|tion|sion|ment|ness|ity|ive|ous|ful|less|ant|ent|ary|ory|ical|ance|ence)$")
_CODE_RX = re.compile(r"(?:[A-Za-z_]\w*\.)+[A-Za-z_]\w*[\(\[]|(?:os|process|env|config|settings|request|req|res|params|self|this|ctx|opts|"
                      r"options|secrets|vault|import|cfg|conf|args|kwargs|form|headers|query|data|body|props|state|module)\.[A-Za-z_]|[a-z_]\w*[\(\[]|"
                      r"(?:String|Number|Boolean|Buffer|Object|Array|JSON|Date|URL|Path|UUID|Optional|List|Dict)[\(\[.]")
# "$NAME", "${X}", "$(cmd)", "%VAR%", "%s", "{x}", "{{ x }}", "<...>": the value is elsewhere. "%40..." is an escaped character, not one.
_REFERENCE_RX = re.compile(r"\$\{?[A-Za-z_(]|\$\(|\$\{\{|%[A-Za-z_]+%|%\(\w+\)|%[sdv](?![A-Za-z0-9])|\{\{?[A-Za-z_ ]|<")
_VERSION_RX = re.compile(r"v?[0-9]+(?:\.[0-9]+)+(?:[.\-+][A-Za-z0-9.\-+]*)?$")
_DATE_RX = re.compile(r"\d{4}-\d{2}-\d{2}(?:[T ].*)?$")
_ADDRESS_RX = re.compile(r"[\w.+\-]+@[\w\-]+\.[\w.\-]+(?::.*)?|[\w.+\-]+@[\w.\-]+:/.*")
_CUE_INSIDE_RX = re.compile(r"pass|pwd|secret|token|key|auth|cred", re.I)
_MESSAGE_WORDS = {"or", "and", "missing", "invalid", "expired", "required", "not", "the", "is", "a", "an", "to", "your", "please", "incorrect", "wrong", "of"}
_TECH_WORDS = {"base64", "sha1", "sha256", "sha512", "md5", "oauth", "oauth2", "ed25519", "rsa2048", "rsa4096", "utf-8", "es256", "hs256", "rs256", "x509"}

# ── a random value near a cue ──
_LONG_RX = re.compile(r"[A-Za-z0-9_\-+/=.]{32,}")
_NEAR_RX = re.compile(r"pass(?:word|wd|phrase|code)?|pwd|secret|token|key|credential|auth", re.I)
_SSH_BEFORE_RX = re.compile(r"(?:ssh-(?:rsa|ed25519|dss)|ecdsa-sha2-[a-z0-9]+)[ \t]+$")
_UUID_RX = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
_PUBLIC_ID_RX = re.compile(r"(?:req|msg|chatcmpl|resp|run|step|thread|asst|toolu|call|file|batch|evt|trace|span)[\-_]")     # ids an API returns
_ARN_RX = re.compile(r"\barn:[a-z\-]*:[^\s\"']+")


def shannon_entropy(s):
    """Shannon entropy in bits per character."""
    if not s:
        return 0.0
    n = len(s)
    return -sum((c / n) * math.log2(c / n) for c in Counter(s).values())


def _placeholder(value):
    low = value.lower()
    return "<" in value or ">" in value or "xxxxxxxx" in low or any(mark in low for mark in _PLACEHOLDERS)


def _word_share(s):
    """Share of `s` covered by words: capitalised or lowercase runs of two letters or more."""
    return sum(map(len, re.findall(r"[A-Z]?[a-z]{2,}|[A-Z]{3,}", s))) / max(1, len(s))


def _reference(value):
    return bool(_REFERENCE_RX.match(value))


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


def _vendor_hits(view):
    for shape, name, rx in _VENDOR_RX:
        for m in rx.finditer(view):
            if not _placeholder(m.group(0)):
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

    for shape, name, rx in _VENDOR_RX:
        at, retries = 0, 0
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
            if again and re.search(r"[0-9]", again.group(0)) and not _placeholder(again.group(0)):
                yield place(m.start()), place(again.end() - 1) + 1, shape, name
            elif retries < 50:          # a word ending in the prefix swallowed the match: a key may start in a later piece (bounded)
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


def _url_passwords(view):
    for m in _URL_RX.finditer(view):
        password = m.group(1)
        if (password.lower() in _PLACEHOLDER_URL_PASSWORDS or _reference(password) or set(password) <= set("*xX.")
                or _placeholder(password)):
            continue
        yield m.start(1), m.end(1), "connection-url-password", None


def _private_keys(view):
    for head in _PEM_HEAD_RX.finditer(view):
        end = _PEM_END_RX.search(view, head.end(), head.end() + 20000)
        if end:
            if re.search(r"[A-Za-z0-9+/=]{16,}", view[head.end():end.start()]):
                yield head.start(), end.end(), "private-key-pem", None
            continue
        body = _PEM_CUT_RX.match(view, head.end())
        if body:
            yield head.start(), body.end(), "private-key-pem", None


def _headers_and_commands(view):
    for m in _BEARER_RX.finditer(view):
        value = m.group(1)
        mixed_case = re.search(r"[a-z]", value) and re.search(r"[A-Z]", value)
        if (mixed_case or re.search(r"[0-9]", value)) and not _placeholder(value):
            yield m.start(1), m.end(1), "bearer-token", None
    for m in _BASIC_RX.finditer(view):
        _user, colon, password = _decoded(m.group(1)).partition(":")
        if colon and len(password) >= 3 and not _placeholder(password):
            yield m.start(1), m.end(1), "basic-auth-password", None
    for rx in _COMMAND_RX:
        for m in rx.finditer(view):
            value = m.group(1)
            if not _reference(value) and set(value) - set("*xX.") and not _placeholder(value):
                yield m.start(1), m.end(1), "command-line-password", None


def _words(identifier):
    return [p.lower() for p in re.split(r"[_.\-]+|(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])", identifier) if p]


def _kind_of(identifier):
    """"password", "secret" or "weak" when the identifier names a value worth hiding, else None."""
    words = _words(identifier)
    last, kind = -1, None
    for i, word in enumerate(words):
        if _PASSWORD_WORD_RX.match(word):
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
    return not re.search(r"[0-9]", v) and bool(re.search(r"[_\-]|[a-z][A-Z]" if camel else r"_", v))


def _ordinary(value, kind, prose=False):
    """True when `value`, next to a cue of `kind`, is plainly not a secret. In doubt it is not ordinary."""
    v = value.strip()
    low = v.lower()
    if len(v) < 3 or low in _SETTINGS or low in _STOPWORDS:
        return True
    if _reference(v) or v[0] in "([{" or v.startswith(("./", "../", "~/", "data:")) or re.fullmatch(r"[#?:][A-Za-z_]*[:,]?", v):
        return True
    if v[0] == "/" and (v == v.lower() or _word_share(v) >= 0.5 or re.search(r"\.[A-Za-z0-9]{1,8}$", v)):
        return True                                        # a path; base64 may start with a slash too
    if _placeholder(v) or "${" in v or "{{" in v or "}}" in v or "<%" in v or set(low) <= set("*x•.-_"):
        return True
    if _CODE_RX.match(v) or re.match(r"[A-Za-z][A-Za-z0-9+.\-]*://", v):
        return True
    if re.fullmatch(r"[\w.\-~]*(?:/[\w.\-~]*)+", v) and (re.search(r"\.[A-Za-z0-9]{1,8}$", v) or v == low):
        return True                                        # a path, not base64 with slashes in it
    if _ADDRESS_RX.fullmatch(v) or _VERSION_RX.match(v) or _DATE_RX.match(v):
        return True
    if _names_a_secret(v, camel=not prose):               # in prose "MySecretPassphrase" may well be one
        return True
    if v.isdigit():
        return not (kind in ("password", "secret") and len(v) >= 6)
    if v.isalpha() and (len(v) <= 3 or (prose and _WORD_ENDINGS_RX.search(low))):
        return True
    if kind == "weak":
        return not (len(v) >= 12 and re.search(r"[0-9]", v) and re.search(r"[A-Za-z]", v) and "/" not in v and ":" not in v
                    and _word_share(v) < 0.7               # "userProfileV2Cache" is a name
                    and not re.fullmatch(r"[0-9a-fA-F\-]+|[a-z0-9]+(?:[_\-][a-z0-9]+)+|[A-Z0-9]+(?:_[A-Z0-9]+)+", v))
    return False


def _env_name(cue, kind):
    """The variable to suggest: the identifier the person already used when it reads like one, else one for the kind of cue."""
    if re.fullmatch(r"[A-Z][A-Z0-9_]{2,63}", cue) and re.search(r"KEY|TOKEN|SECRET|PASS|PWD|CRED", cue) and "_" in cue:
        return cue
    bare = re.sub(r"[^a-z]", "", cue.lower())
    if kind == "password":
        return "APP_PASSWORD"
    if "token" in bare:
        return "API_TOKEN"
    return "API_SECRET" if "secret" in bare else "API_KEY"


def _assigned(view):
    for m in _ASSIGN_RX.finditer(view):
        cue = m.group(1)
        kind = _kind_of(cue)
        if not kind:
            continue
        value = _VALUE_RX.match(view, m.end())
        if not value:
            if kind == "password" and m.group(2) == ":":
                lone = _NEXT_LINE_RX.match(view, m.end())
                if lone and not _ordinary(lone.group(1), kind, prose=True):
                    yield lone.start(1), lone.end(1), "generic-assignment", _env_name(cue, kind)
            continue
        group = value.lastgroup
        text = value.group(group).rstrip(".)]}") if group == "bare" else value.group(group)
        if not _ordinary(text, kind):
            yield value.start(group), value.start(group) + len(text), "generic-assignment", _env_name(cue, kind)


def _stated(view):
    """"the password is X", "password for the db: X"."""
    for m in _STATED_RX.finditer(view):
        cue = m.group("cue")
        kind = _cue_kind(cue)
        if kind != "password" and (m.group("about").split()[:1] == ["to"] or "\n" in m.group("gap")):
            continue                                        # "the secret to good tests is ..."
        group = next(g for g in ("dq", "sq", "bq", "bare") if m.group(g) is not None)
        text = m.group(group)
        if group == "bare":
            text = text.rstrip(".,;:!?)]}")
        elif " " in text.strip() and (kind == "weak" or _MESSAGE_WORDS.intersection(text.lower().split())):
            continue                                        # a quoted message, not a passphrase
        if m.group("word") is None and _names_a_secret(text):
            continue                                        # "secret: clientSecret" is code naming a variable
        if text and not _ordinary(text, kind, prose=True):
            yield m.start(group), m.start(group) + len(text), "value-after-cue", _env_name(cue, kind)


def _mentioned(view):
    """"use token X", "ssh in with password X": no linking word, so the value has to look typed by a machine or a person, not prose."""
    for m in _MENTIONED_RX.finditer(view):
        cue = m.group("cue")
        kind = _cue_kind(cue)
        value = m.group("val").rstrip(".,;:!?)]}")
        if len(value) < (6 if kind == "password" else 8) or value.lower() in _TECH_WORDS:
            continue
        if re.search(r"[A-Za-z]", value) and re.search(r"[0-9!@#$%^&*]", value) and not _ordinary(value, kind, prose=True):
            yield m.start("val"), m.start("val") + len(value), "value-after-cue", _env_name(cue, kind)


def _reversed(view):
    """"X is the password"."""
    for m in _REVERSED_RX.finditer(view):
        value, cue = m.group("val"), m.group("cue")
        kind = _cue_kind(cue)
        if not re.search(r"[0-9!@#$%^&*]", value) and (kind != "password" or len(value) < 6):
            continue
        if not _ordinary(value, kind, prose=True):
            yield m.start("val"), m.end("val"), "value-after-cue", _env_name(cue, kind)


def _random_looking(run):
    """A long run that reads as random rather than as a name: it has digits, a long mixed part, and is not mostly words."""
    if len(re.findall(r"[A-Za-z]", run)) < 4 or len(re.findall(r"[0-9]", run)) < 2 or shannon_entropy(run) < 3.5:
        return False
    if not any(len(part) >= 12 and re.search(r"[0-9]", part) and re.search(r"[A-Za-z]", part) for part in re.split(r"[\-_./+=]+", run)):
        return False                                       # pod names, dated slugs, versioned file names have only short mixed parts
    return _word_share(run) < 0.65 or len(re.findall(r"[0-9]+", run)) >= 4


def _in_public_key(view, at):
    begin = view.rfind("-----BEGIN", max(0, at - 4000), at)
    return begin >= 0 and "PUBLIC KEY" in view[begin:begin + 60] and view.find("-----END", begin, at) < 0


def _plainly_public(view, start, run):
    """A long run that is a hash, an id, an address, a path, a link, a name ending in a hex id, or a public key."""
    before = view[max(0, start - 40):start]
    return bool(
        _UUID_RX.fullmatch(run) or re.fullmatch(r"[0-9a-fA-F]{40}|[0-9a-fA-F]{64}|0x[0-9a-fA-F]{40}|[0-9a-f]+(?:-[0-9a-f]+)+", run)
        or re.search(r"(?i)(?:sha-?(?:1|256|384|512)|md5|h1)[:=][ \t]?$", before)
        or _PUBLIC_ID_RX.match(run) or re.fullmatch(r"(?:[a-z]+[\-_./])+[0-9a-f]{7,40}", run)     # a branch, a container, a build
        or re.match(r"(?:[a-z0-9\-]+\.)+[a-z]{2,}/", run)                                          # a link without its scheme
        or (re.fullmatch(r"[0-9a-fA-F]{32}", run) and re.search(r"(?i)hash|md5|\bid\b|etag|sha", before))
        or run.startswith(("/", "./", "../", "sha1-", "sha256-", "sha384-", "sha512-"))
        or ("/" in run and (re.search(r"\.[A-Za-z0-9]{1,8}$", run) or run == run.lower()))
        or "base64," in before or _SSH_BEFORE_RX.search(before) or _in_public_key(view, start))


def _near_a_cue(view):
    cues = [(m.start(), m.group(0)) for m in _NEAR_RX.finditer(view)]
    starts = [at for at, _ in cues]
    if not starts:
        return
    for m in _LONG_RX.finditer(view):
        head = re.match(r"(?:[\w.\-]{1,60}=(?=[^=]{8}))?", m.group(0)).end()
        start = m.start() + head
        run = view[start:m.end()].rstrip(".")
        if len(run) < 32 or _NEAR_RX.search(run):
            continue
        i = bisect.bisect_left(starts, start - 80)
        if i < len(starts) and starts[i] <= start + len(run) + 80 and not _plainly_public(view, start, run) and _random_looking(run):
            yield start, start + len(run), "random-value-near-cue", _env_name(cues[i][1], _cue_kind(cues[i][1]))


def findings(text):
    """[(shape, value, env name)] for every secret in `text`, in reading order; each value once, and no two overlapping."""
    if not text:
        return []
    view, index = _normalize(text)
    arns = [(m.start(), m.end()) for m in _ARN_RX.finditer(view)]
    ranked = []
    # A lower rank wins an overlap; within a rank the longer match wins (a whole key block over a key-shaped run inside it).
    for rank, source in enumerate(((_vendor_hits, _in_pieces, _private_keys), (_url_passwords,), (_encoded,), (_headers_and_commands,),
                                   (_assigned, _stated, _mentioned, _reversed), (_near_a_cue,))):
        for scan in source:
            for start, end, shape, name in scan(view):
                if rank >= 4 and any(a <= start and end <= b for a, b in arns):
                    continue                                # an AWS resource name says "secret:" and holds none
                ranked.append((rank, start - end, start, end, shape, name or SHAPE_NAMES.get(shape, "API_KEY")))
    kept = []
    for _rank, _length, start, end, shape, name in sorted(ranked, key=lambda f: f[:3]):
        if end > start and not any(start < e and s < end for s, e, _, _ in kept):
            kept.append((start, end, shape, name))
    out, seen = [], set()
    for start, end, shape, name in sorted(kept):
        value = text[start:end] if index is None else text[index[start]:index[end - 1] + 1]
        if value not in seen:
            seen.add(value)
            out.append((shape, value, name))
    return out


def detect(text):
    """[(shape, value)] for every secret in `text`."""
    return [(shape, value) for shape, value, _name in findings(text)]
