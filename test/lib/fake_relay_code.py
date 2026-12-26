#!/usr/bin/env python3
"""test/lib/fake_relay_code.py -- a hermetic stand-in for the relay's pair-by-session-code surface
(hmdapp's docs/superpowers/specs/2026-10-05-pair-by-session-code.md section 6), imported by
test/lib/app_pair_code_cases.py to drive the REAL bin/heimdall-relay-client and the REAL
bin/heimdall-app against a loopback HTTP server. test/lib/fake-relay.py stays the stand-in for the
QR-only relay surface; this one answers the routes code pairing adds and, unlike that one, never
sends a device_bound on its own: a test says when, and with what, the "phone" claimed the window.

Routes (every answer is the shape section 6 documents):
  POST /pair/init                    session_id, 26-char pairing_code, relay_session_token, exp (now + ttl_s)
  POST /session/:id/code             bearer; {code, gh_token, hmd_commit} -> 200 {code, gh_login, exp},
                                     or whatever `code_status` says for that registration
  POST /session/:id/frames           bearer; state | ack | key_reveal envelopes, recorded -> {ok, delivered}
  POST /session/:id/revoke           bearer; ends the session (its stream gets session_ended)
  GET  /session/:id/stream           bearer; chunked NDJSON, fed by inject_device_bound / end_session
  POST /identity/github/revoke       {gh_token} -> 200 {gh_login, not_before}, or `identity_status`

What it records (all in memory, read by the tests): `registrations` (one dict per /code call, with
`token_ok` -- the token compared against `expect_token` -- and `token_len`, NEVER the token itself, so
a test that scans files for the token cannot find it here either), `frames`, `revokes`,
`identity_revokes`, `pair_inits` and `requests`.

Two knobs make it hostile: `ignore_revokes` (a revoke is answered and recorded but the session and its stream
stay open -- a relay that does not end what hmd asked it to end) and `frames_status` (answers a frame it has
already recorded with a status of the test's choosing -- a relay that refuses a key_reveal it has read).

ACCOUNT SYNC (relay/contract/account-sessions.json, the wire truth; test/lib/app_account_sync_cases.py compares this file's answers with it, row by
row, so it cannot drift):
  POST /identity/github/laptop       {gh_token, laptop_id} -> 200 {laptop_grant, gh_id, gh_login, exp}
  POST /session/:id/code             also {code, hmd_commit, laptop_grant, roster} -> 200 {.., gh_id, account}
  POST /account/sessions, /account/claim   the phone's list and claim, each with an Ed25519 proof of possession that is really verified
  GET  /session/:id/ws               plain HTTP here (the real relay upgrades to a WebSocket): consumes a claim, answers a device_token
                                     and feeds hmd's stream a device_bound via account
  POST /session/:id/leave            bearer device_token; hmd gets session_ended device_left
The knobs: `account_mode` (on | disabled: the kill switch | no-secrets | unreadable: its revocation state cannot be read | old: a relay that
predates all of it), `roster_full`, `github_down`,
`throttled` (a set of "grant", "list", "claim"), `offline` (session ids), `grant_status` (override a grant request) and `account_exp_in_s`.
`register_phone()` makes the phone side; `tls=(certfile, keyfile)` serves https.

Stdlib only.
"""
import base64
import hashlib
import http.client
import json
import queue
import re
import secrets
import ssl
import sys
import threading
import time
import urllib.parse
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CODE_RE = re.compile(r"^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{5}$")
B64URL_32_RE = re.compile(r"^[A-Za-z0-9_-]{43}$")
SESSION_PATH_RE = re.compile(r"^/session/([^/]+)/(code|frames|revoke|stream|leave|ws)$")
# account-sync numbers and shapes, the contract's `constants` and `bindings`
LAPTOP_GRANT_TTL_S = 2592000
POP_SKEW_S = 60
POLL_AFTER_S = 15
CLAIM_RESERVATION_S = 60
ROSTER_MAX_ENTRIES = 32
DENY_INSTALLS_MAX = 16
LAPTOP_ID_RE = re.compile(r"^[A-Za-z0-9_-]{22}$")
DIGEST_RE = re.compile(r"^[A-Za-z0-9_-]{43}$")
LIST_POP = "hmd-account-list-v1\n%d"
CLAIM_POP = "hmd-account-claim-v1\n%s\n%d"
ACCOUNT_BUSY = {"error": "too many account requests", "retry_after_s": 15}


def b64url(raw):
    return base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")


def unb64url(text):
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


# -- Ed25519 (RFC 8032 section 6, pure Python: slow, and only for this fake relay and its fake phone) ----------------------------------
_P = 2 ** 255 - 19
_L = 2 ** 252 + 27742317777372353535851937790883648493
_D = -121665 * pow(121666, _P - 2, _P) % _P
_SQRT_M1 = pow(2, (_P - 1) // 4, _P)


def _pt_add(a, b):
    e1, e2 = (a[1] - a[0]) * (b[1] - b[0]) % _P, (a[1] + a[0]) * (b[1] + b[0]) % _P
    c, d = 2 * a[3] * b[3] * _D % _P, 2 * a[2] * b[2] % _P
    e, f, g, h = e2 - e1, d - c, d + c, e2 + e1
    return e * f % _P, g * h % _P, f * g % _P, e * h % _P


def _pt_mul(scalar, point):
    out = (0, 1, 1, 0)
    while scalar > 0:
        if scalar & 1:
            out = _pt_add(out, point)
        point = _pt_add(point, point)
        scalar >>= 1
    return out


def _recover_x(y, sign):
    if y >= _P:
        return None
    x2 = (y * y - 1) * pow(_D * y * y + 1, _P - 2, _P) % _P
    if x2 == 0:
        return None if sign else 0
    x = pow(x2, (_P + 3) // 8, _P)
    if (x * x - x2) % _P != 0:
        x = x * _SQRT_M1 % _P
    if (x * x - x2) % _P != 0:
        return None
    return _P - x if (x & 1) != sign else x


_GY = 4 * pow(5, _P - 2, _P) % _P
_GX = _recover_x(_GY, 0)
_BASE = (_GX, _GY, 1, _GX * _GY % _P)


def _pt_compress(point):
    zinv = pow(point[2], _P - 2, _P)
    x, y = point[0] * zinv % _P, point[1] * zinv % _P
    return int.to_bytes(y | ((x & 1) << 255), 32, "little")


def _pt_decompress(raw):
    if len(raw) != 32:
        return None
    y = int.from_bytes(raw, "little")
    sign, y = y >> 255, y & ((1 << 255) - 1)
    x = _recover_x(y, sign)
    return None if x is None else (x, y, 1, x * y % _P)


def _expand(secret):
    digest = hashlib.sha512(secret).digest()
    scalar = int.from_bytes(digest[:32], "little") & ((1 << 254) - 8) | (1 << 254)
    return scalar, digest[32:]


def _mod_l(data):
    return int.from_bytes(hashlib.sha512(data).digest(), "little") % _L


def ed25519_public(secret):
    return _pt_compress(_pt_mul(_expand(secret)[0], _BASE))


def ed25519_sign(secret, message):
    scalar, prefix = _expand(secret)
    public = _pt_compress(_pt_mul(scalar, _BASE))
    r = _mod_l(prefix + message)
    point_r = _pt_compress(_pt_mul(r, _BASE))
    s = (r + _mod_l(point_r + public + message) * scalar) % _L
    return point_r + int.to_bytes(s, 32, "little")


def ed25519_verify(public, message, signature):
    a, r = _pt_decompress(public), _pt_decompress(signature[:32]) if len(signature) == 64 else None
    if a is None or r is None:
        return False
    s = int.from_bytes(signature[32:], "little")
    if s >= _L:
        return False
    left, right = _pt_mul(s, _BASE), _pt_add(r, _pt_mul(_mod_l(signature[:32] + public + message), a))
    return (left[0] * right[2] - right[0] * left[2]) % _P == 0 and (left[1] * right[2] - right[1] * left[2]) % _P == 0


def valid_roster(value):
    """A roster is {slot, repo_ref, deny_installs}: two digests and a list of at most DENY_INSTALLS_MAX more."""
    return (isinstance(value, dict) and sorted(value) == ["deny_installs", "repo_ref", "slot"]
            and all(isinstance(value[k], str) and DIGEST_RE.match(value[k]) for k in ("slot", "repo_ref"))
            and isinstance(value["deny_installs"], list) and len(value["deny_installs"]) <= DENY_INSTALLS_MAX
            and all(isinstance(i, str) and DIGEST_RE.match(i) for i in value["deny_installs"]))


class AccountPhone:
    """The phone's side of account sync: an install Ed25519 key, the identity pass the relay issued it for one GitHub account, and the calls the
    app makes. `post`, `list`, `claim`, `connect` and `leave` answer (status, body)."""

    def __init__(self, relay, gh_id, gh_login):
        self.relay = relay
        self.gh_id, self.gh_login = gh_id, gh_login
        self.secret = secrets.token_bytes(32)
        self.public = ed25519_public(self.secret)
        self.install_fp = b64url(hashlib.sha256(self.public).digest())
        self.assertion = "FIXTUREassertion." + secrets.token_urlsafe(24)
        self.revoked = False

    def proof(self, message):
        return b64url(ed25519_sign(self.secret, message.encode("utf-8")))

    def _call(self, method, path, body=None, headers=None):
        parsed = urllib.parse.urlsplit(self.relay.url)
        conn = http.client.HTTPConnection(parsed.hostname, parsed.port, timeout=15)
        try:
            conn.request(method, path, body=None if body is None else _compact(body), headers=headers or {})
            resp = conn.getresponse()
            return resp.status, json.loads(resp.read().decode("utf-8"))
        finally:
            conn.close()

    def post(self, path, body, headers=None):
        return self._call("POST", path, body, headers)

    def list(self, ts=None):
        ts = int(time.time()) if ts is None else ts
        return self.post("/account/sessions", {"gh_assertion": self.assertion, "ts": ts, "sig": self.proof(LIST_POP % ts)})

    def claim(self, session_id, device_label="Pixel 9", ts=None):
        ts = int(time.time()) if ts is None else ts
        return self.post("/account/claim", {"gh_assertion": self.assertion, "ts": ts, "sig": self.proof(CLAIM_POP % (session_id, ts)),
                                            "session_id": session_id, "device_label": device_label})

    def connect(self, session_id, pairing_code, device_pub_b64url, device_name="Pixel 9"):
        query = urllib.parse.urlencode({"pairing_code": pairing_code, "device_pubkey": device_pub_b64url, "device_name": device_name})
        return self._call("GET", "/session/%s/ws?%s" % (session_id, query))

    def leave(self, session_id, device_token):
        return self.post("/session/%s/leave" % session_id, {}, {"Authorization": "Bearer %s" % device_token})


def _compact(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":"))


class _QuietServer(ThreadingHTTPServer):
    """A client that closes a connection mid-request (the code-window renewal cuts hmd's stream on purpose) is
    not a fault of this fake: the default handler would print a traceback for it into the suite's output."""

    daemon_threads = True

    def handle_error(self, request, client_address):
        if isinstance(sys.exc_info()[1], (ConnectionError, TimeoutError)):
            return
        super().handle_error(request, client_address)


class Session:
    def __init__(self, sid, token, pairing_code, exp):
        self.id = sid
        self.token = token
        self.pairing_code = pairing_code
        self.exp = exp
        self.outbox = queue.Queue()  # NDJSON lines for hmd's stream; None ends it
        self.ended = False
        self.stream_gen = 0
        self.stream_opens = 0
        self.roster = None        # account sync: what a roster registration listed it as
        self.commit = None        # the hmd_commit registered for it
        self.install_fp = None     # the install it is bound to by an account claim


class FakeCodeRelay:
    def __init__(self, ttl_s=60, gh_login="octocat", expect_token=None, gh_id=1, tls=None):
        self.ttl_s = ttl_s
        self.gh_login = gh_login
        self.expect_token = expect_token
        self.code_status = None      # callable(registration dict) -> (status, body) or None for the default
        self.identity_status = None  # callable(identity dict) -> (status, body) or None for the default
        self.frames_status = None    # callable(envelope dict) -> (status, body) or None for the default; recorded first
        self.pair_init_status = None  # callable() -> (status, body) or None for the default; answered before a session is made
        self.ignore_revokes = False  # a hostile relay: a revoke is recorded and answered, the session stays open
        self.revoke_status = None    # a relay that will not take a revoke: it is answered with this status and nothing is recorded or ended
        self.gh_id = gh_id
        self.tls = tls
        self.account_mode = "on"
        self.roster_full = False
        self.github_down = False
        self.throttled = set()
        self.offline = set()
        self.grant_status = None     # callable(grant request record) -> (status, body) or None for the default
        self.account_exp_in_s = None  # a listed window's exp: the grant's, or this many seconds from now
        self.grants = {}             # laptop_grant -> {gh_id, gh_login, laptop_id, exp}
        self.grant_requests = []
        self.phones = {}             # gh_assertion -> AccountPhone
        self.reservations = {}       # session id -> the claim that holds it
        self.device_tokens = {}      # device_token -> session id
        self.lock = threading.Lock()
        self.sessions = {}
        self.order = []
        self.registrations = []
        self.frames = []
        self.revokes = []
        self.identity_revokes = []
        self.pair_inits = []
        self.requests = []
        self.closing = False
        self.httpd = None
        self.thread = None
        self.port = None

    # -- lifecycle -------------------------------------------------------------------------
    def start(self):
        handler = type("BoundHandler", (_Handler,), {"relay": self})
        self.httpd = _QuietServer(("127.0.0.1", 0), handler)
        if self.tls is not None:
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(*self.tls)
            self.httpd.socket = context.wrap_socket(self.httpd.socket, server_side=True)
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        self.thread.start()
        return self

    def stop(self):
        self.closing = True
        with self.lock:
            sessions = list(self.sessions.values())
        for sess in sessions:
            sess.outbox.put(None)
        if self.httpd is not None:
            self.httpd.shutdown()
            self.httpd.server_close()

    @property
    def url(self):
        return "%s://127.0.0.1:%d" % ("https" if self.tls is not None else "http", self.port)

    # -- state the tests read and drive ---------------------------------------------------------
    def new_session(self):
        sid = str(uuid.uuid4())
        token = base64.urlsafe_b64encode(uuid.uuid4().bytes + uuid.uuid4().bytes).decode("ascii").rstrip("=")
        pairing_code = base64.b32encode(uuid.uuid4().bytes).decode("ascii").rstrip("=")
        sess = Session(sid, token, pairing_code, int(time.time()) + self.ttl_s)
        with self.lock:
            self.sessions[sid] = sess
            self.order.append(sid)
            self.pair_inits.append(sid)
        return sess

    def get(self, sid):
        with self.lock:
            return self.sessions.get(sid)

    def latest(self):
        with self.lock:
            return self.sessions[self.order[-1]] if self.order else None

    def frames_of(self, sid, type_=None):
        with self.lock:
            return [env for s, env in self.frames if s == sid and (type_ is None or env.get("type") == type_)]

    def all_frames(self, type_):
        with self.lock:
            return [(s, env) for s, env in self.frames if env.get("type") == type_]

    def register_phone(self, gh_id=None, gh_login=None):
        phone = AccountPhone(self, self.gh_id if gh_id is None else gh_id, self.gh_login if gh_login is None else gh_login)
        with self.lock:
            self.phones[phone.assertion] = phone
        return phone

    def authenticate(self, body, message):
        """(phone, None) for a list or claim whose pass, time and proof of possession hold, else (None, the 401's error)."""
        phone = self.phones.get(body["gh_assertion"])
        if phone is None:
            return None, "identity expired"
        if abs(time.time() - body["ts"]) > POP_SKEW_S:
            return None, "stale timestamp"
        try:
            signature = unb64url(body["sig"])
        except ValueError:
            signature = b""
        if not ed25519_verify(phone.public, message.encode("utf-8"), signature):
            return None, "bad signature"
        if phone.revoked:
            return None, "identity revoked"
        return phone, None

    def view(self, sess, phone):
        """The roster entry `phone` sees for `sess`, or None: another account's, ended, denied to this install or bound to another."""
        roster = sess.roster if sess is not None and not sess.ended else None
        if roster is None or roster["gh_id"] != phone.gh_id or phone.install_fp in roster["deny_installs"] \
                or sess.install_fp not in (None, phone.install_fp):
            return None
        offline = sess.id in self.offline
        return {"session_id": sess.id, "laptop_id": roster["laptop_id"], "slot": roster["slot"], "repo_ref": roster["repo_ref"],
                "state": "yours" if sess.install_fp else "open", "online": not offline,
                "offline_since": int(time.time()) - 120 if offline else None, "registered_at": roster["registered_at"]}

    def inject_device_bound(self, sid, device_pub_b64url, via="code", device_label="Pixel 9a", gh_login=None, gh_id=None, install_fp=None):
        """What the relay tells hmd once a phone claimed the session (section 6.5): the device's key and,
        for a claim by code or account, who it is. `via` None leaves the field out, as a relay that predates it would."""
        payload = {"device_pubkey": device_pub_b64url, "bound_at": int(time.time())}
        if via is not None:
            payload["via"] = via
        if via in ("code", "account"):
            payload["device_label"] = device_label
            payload["gh_login"] = gh_login if gh_login is not None else self.gh_login
        if gh_id is not None:
            payload["gh_id"] = gh_id
        if install_fp is not None:
            payload["install_fp"] = install_fp
        self.get(sid).outbox.put(_compact({"v": 1, "session_id": sid, "seq": 0, "sender": "relay",
                                           "type": "device_bound", "nonce": None, "ciphertext": None,
                                           "payload": payload}))

    def end_session(self, sid, reason="revoked"):
        sess = self.get(sid)
        sess.ended = True
        sess.outbox.put(_compact({"v": 1, "session_id": sid, "seq": 0, "sender": "relay", "type": "session_ended",
                                  "nonce": None, "ciphertext": None, "payload": {"reason": reason}}))
        sess.outbox.put(None)


class _Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "fake-relay-code/1"
    relay = None  # bound by FakeCodeRelay.start

    def log_message(self, fmt, *args):
        return

    # -- helpers --------------------------------------------------------------------------------
    def _json(self, status, obj):
        body = _compact(obj).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            return

    def _body(self):
        length = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(length) if length else b""

    def _bearer(self):
        auth = self.headers.get("Authorization") or ""
        return auth[len("Bearer "):] if auth.startswith("Bearer ") else None

    def _record(self, method):
        with self.relay.lock:
            self.relay.requests.append("%s %s" % (method, self.path))

    def _parsed(self, raw):
        try:
            body = json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return None
        return body if isinstance(body, dict) else None

    def _account_off(self):
        """The answers every account route shares (the contract's errors_common): True when this relay has given one."""
        mode = self.relay.account_mode
        if mode == "old":
            self._json(404, {"error": "not found"})
        elif mode == "disabled":
            self._json(503, {"error": "account sync disabled"})
        elif mode == "no-secrets":
            self._json(503, {"error": "code pairing disabled"})
        elif mode == "unreadable":
            self._json(503, {"error": "account sync unavailable"})
        return mode != "on"

    def _laptop_grant(self, raw):
        relay = self.relay
        body = self._parsed(raw) or {}
        token, laptop_id = body.get("gh_token"), body.get("laptop_id")
        record = {"keys": sorted(body), "laptop_id": laptop_id, "token_len": len(token) if isinstance(token, str) else 0,
                  "token_ok": isinstance(token, str) and token == relay.expect_token}
        with relay.lock:
            relay.grant_requests.append(record)
        override = relay.grant_status(record) if relay.grant_status is not None else None
        if override is not None:
            self._json(*override)
        elif self._account_off():
            return
        elif "grant" in relay.throttled:
            self._json(429, {"error": "too many identity requests", "retry_after_s": 60})
        elif not isinstance(laptop_id, str) or not LAPTOP_ID_RE.match(laptop_id):
            self._json(400, {"error": "invalid laptop_id"})
        elif not isinstance(token, str) or not token:
            self._json(400, {"error": "gh_token required"})
        elif not record["token_ok"]:
            self._json(401, {"error": "github token rejected"})
        elif relay.github_down:
            self._json(502, {"error": "github unavailable"})
        else:
            grant = "FIXTUREgrant." + secrets.token_urlsafe(24)
            exp = int(time.time()) + LAPTOP_GRANT_TTL_S
            with relay.lock:
                relay.grants[grant] = {"gh_id": relay.gh_id, "gh_login": relay.gh_login, "laptop_id": laptop_id, "exp": exp}
            self._json(200, {"laptop_grant": grant, "gh_id": relay.gh_id, "gh_login": relay.gh_login, "exp": exp})

    def _code_grant(self, sess, body):
        relay = self.relay
        code, commit, roster = body.get("code"), body.get("hmd_commit"), body.get("roster")
        entry = relay.grants.get(body.get("laptop_grant"))
        if relay.account_mode in ("disabled", "no-secrets", "unreadable"):
            self._account_off()
        elif not isinstance(code, str) or not CODE_RE.match(code):
            self._json(400, {"error": "invalid code"})
        elif not isinstance(commit, str) or not B64URL_32_RE.match(commit):
            self._json(400, {"error": "invalid hmd_commit"})
        elif entry is None or entry["exp"] <= time.time():
            self._json(401, {"error": "laptop grant invalid"})
        elif not valid_roster(roster):
            self._json(400, {"error": "invalid roster"})
        elif sess.ended:
            self._json(410, {"error": "session no longer claimable"})
        else:
            with relay.lock:
                holders = [s for s in relay.sessions.values() if s is not sess and not s.ended and s.roster and s.roster["code"] == code]
                if any(s.roster["slot"] != roster["slot"] for s in holders):
                    held = True
                else:
                    held = False
                    for older in holders:
                        older.roster = None  # the same slot supersedes
                    listed = sum(1 for s in relay.sessions.values() if s.roster and not s.ended and s.roster["gh_id"] == entry["gh_id"])
                    account = not relay.roster_full and listed < ROSTER_MAX_ENTRIES
                    sess.commit = commit
                    if account:
                        sess.roster = dict(roster, code=code, gh_id=entry["gh_id"], gh_login=entry["gh_login"], laptop_id=entry["laptop_id"],
                                           registered_at=int(time.time()))
            if held:
                self._json(409, {"error": "code in use by another open window"})
            else:
                if not account:
                    exp = sess.exp  # the pairing window's, as in the token form
                elif relay.account_exp_in_s is None:
                    exp = entry["exp"]
                else:
                    exp = int(time.time()) + relay.account_exp_in_s
                self._json(200, {"code": code, "gh_login": entry["gh_login"], "gh_id": entry["gh_id"], "exp": exp, "account": account})

    def _account_list(self, raw):
        relay = self.relay
        if self._account_off():
            return
        body = self._parsed(raw)
        if "list" in relay.throttled:
            self._json(429, ACCOUNT_BUSY)
        elif not (body and isinstance(body.get("gh_assertion"), str) and type(body.get("ts")) is int and isinstance(body.get("sig"), str)):
            self._json(400, {"error": "invalid request"})
        else:
            phone, error = relay.authenticate(body, LIST_POP % body["ts"])
            if error:
                self._json(401, {"error": error})
                return
            with relay.lock:
                seen = [relay.view(relay.sessions[sid], phone) for sid in relay.order]
            self._json(200, {"gh_id": phone.gh_id, "gh_login": phone.gh_login, "poll_after_s": POLL_AFTER_S,
                             "sessions": [entry for entry in seen if entry is not None]})

    def _account_claim(self, raw):
        relay = self.relay
        if self._account_off():
            return
        body = self._parsed(raw)
        if "claim" in relay.throttled:
            self._json(429, ACCOUNT_BUSY)
            return
        if not (body and isinstance(body.get("gh_assertion"), str) and type(body.get("ts")) is int and isinstance(body.get("sig"), str)
                and isinstance(body.get("session_id"), str)):
            self._json(400, {"error": "invalid request"})
            return
        label = body.get("device_label")
        if not isinstance(label, str) or not label.strip() or len(label) > 64 or not label.isprintable():
            self._json(400, {"error": "invalid device_label"})
            return
        phone, error = relay.authenticate(body, CLAIM_POP % (body["session_id"], body["ts"]))
        if error:
            self._json(401, {"error": error})
            return
        with relay.lock:
            sess = relay.sessions.get(body["session_id"])
            entry = relay.view(sess, phone) if sess is not None else None
            held = relay.reservations.get(body["session_id"])
            if entry is None or entry["state"] != "open":
                answer = (404, {"error": "no such session"})
            elif not entry["online"]:
                answer = (409, {"error": "laptop offline", "retry_after_s": 15})
            elif held is not None and held["until"] > time.time() and held["install_fp"] != phone.install_fp:
                answer = (409, {"error": "session busy", "retry_after_s": CLAIM_RESERVATION_S})
            else:
                exp = int(time.time()) + CLAIM_RESERVATION_S
                pairing_code = secrets.token_urlsafe(18)
                relay.reservations[sess.id] = {"pairing_code": pairing_code, "install_fp": phone.install_fp, "until": exp,
                                               "label": label, "gh_id": phone.gh_id, "gh_login": phone.gh_login, "phone": phone}
                answer = (200, {"session_id": sess.id, "pairing_code": pairing_code, "hmd_commit": sess.commit, "exp": exp})
        self._json(*answer)

    def _ws(self, sess, query):
        relay = self.relay
        params = dict(urllib.parse.parse_qsl(query))
        refusal = None
        with relay.lock:
            held = relay.reservations.get(sess.id)
            ok = held is not None and held["until"] > time.time() and held["pairing_code"] == params.get("pairing_code") \
                and params.get("device_pubkey")
            if ok and relay.account_mode == "unreadable":
                refusal = (503, {"error": "account sync unavailable"})
            elif ok and held["phone"].revoked:
                refusal = (401, {"error": "identity revoked"})
            if ok and refusal is None:
                del relay.reservations[sess.id]
                sess.install_fp = held["install_fp"]
                token = secrets.token_urlsafe(24)
                relay.device_tokens[token] = sess.id
        if not ok or refusal is not None:
            self._json(*(refusal or (401, {"error": "unauthorized"})))
            return
        relay.inject_device_bound(sess.id, params["device_pubkey"], via="account", device_label=held["label"], gh_login=held["gh_login"],
                                  gh_id=held["gh_id"], install_fp=held["install_fp"])
        self._json(200, {"device_token": token})

    def _leave(self, sid):
        relay = self.relay
        sess = relay.get(sid)
        if relay.account_mode == "old" or sess is None:
            self._json(404, {"error": "not found"})
        elif relay.device_tokens.get(self._bearer()) != sid:
            self._json(401, {"error": "unauthorized"})
        else:
            self._json(200, {"left": True})
            relay.end_session(sid, "device_left")

    def _session(self, sid):
        """The session when the bearer matches; otherwise answers 404/401 itself and returns None."""
        sess = self.relay.get(sid)
        if sess is None:
            self._json(404, {"error": "session not found"})
            return None
        if self._bearer() != sess.token:
            self._json(401, {"error": "unauthorized"})
            return None
        return sess

    # -- routes ---------------------------------------------------------------------------------
    def do_POST(self):
        self._record("POST")
        relay = self.relay
        raw = self._body()
        if self.path == "/pair/init":
            if relay.pair_init_status is not None:
                answer = relay.pair_init_status()
                if answer is not None:
                    self._json(*answer)
                    return
            sess = relay.new_session()
            self._json(200, {"session_id": sess.id, "pairing_code": sess.pairing_code,
                             "relay_session_token": sess.token, "exp": sess.exp})
            return
        if self.path == "/identity/github/revoke":
            self._identity_revoke(raw)
            return
        if self.path == "/identity/github/laptop":
            self._laptop_grant(raw)
            return
        if self.path == "/account/sessions":
            self._account_list(raw)
            return
        if self.path == "/account/claim":
            self._account_claim(raw)
            return
        m = SESSION_PATH_RE.match(self.path)
        if not m or m.group(2) in ("stream", "ws"):
            self._json(404, {"error": "no such route"})
            return
        if m.group(2) == "leave":
            self._leave(m.group(1))
            return
        sess = self._session(m.group(1))
        if sess is None:
            return
        route = m.group(2)
        if route == "code":
            self._code(sess, raw)
        elif route == "frames":
            self._frames(sess, raw)
        elif relay.revoke_status:
            self._json(relay.revoke_status, {"error": "unavailable"})
        else:
            with relay.lock:
                relay.revokes.append(sess.id)
            if not relay.ignore_revokes:
                relay.end_session(sess.id)
            self._json(200, {"ok": True})

    def _code(self, sess, raw):
        relay = self.relay
        try:
            body = json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            body = None
        body = body if isinstance(body, dict) else {}
        token = body.get("gh_token")
        registration = {
            "account": "laptop_grant" in body,
            "roster": body.get("roster"),
            "session_id": sess.id,
            "code": body.get("code"),
            "hmd_commit": body.get("hmd_commit"),
            "keys": sorted(body),
            "token_ok": isinstance(token, str) and relay.expect_token is not None and token == relay.expect_token,
            "token_len": len(token) if isinstance(token, str) else 0,
            "content_type": self.headers.get("Content-Type"),
            "at": time.time(),
        }
        with relay.lock:
            relay.registrations.append(registration)
        if relay.code_status is not None:
            answer = relay.code_status(registration)
            if answer is not None:
                self._json(*answer)
                return
        if relay.account_mode == "no-secrets":
            self._account_off()
            return
        if "roster" in body and "gh_token" in body and "laptop_grant" not in body and relay.account_mode != "old":
            self._json(400, {"error": "invalid roster"})
            return
        if relay.account_mode == "old":
            if "gh_token" not in body:
                self._json(400, {"error": "gh_token required"})
                return
        elif ("gh_token" in body) == ("laptop_grant" in body):
            self._json(400, {"error": "one of gh_token or laptop_grant required"})
            return
        elif "laptop_grant" in body:
            self._code_grant(sess, body)
            return
        if not isinstance(registration["code"], str) or not CODE_RE.match(registration["code"]):
            self._json(400, {"error": "invalid code"})
        elif not isinstance(registration["hmd_commit"], str) or not B64URL_32_RE.match(registration["hmd_commit"]):
            self._json(400, {"error": "invalid hmd_commit"})
        elif not registration["token_ok"]:
            self._json(401, {"error": "github token rejected"})
        else:
            self._json(200, {"code": registration["code"], "gh_login": relay.gh_login, "exp": sess.exp})

    def _frames(self, sess, raw):
        try:
            envelope = json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            self._json(400, {"error": "invalid JSON"})
            return
        if not isinstance(envelope, dict) or envelope.get("sender") != "hmd" \
                or envelope.get("type") not in ("state", "ack", "key_reveal"):
            self._json(400, {"error": "invalid envelope"})
            return
        with self.relay.lock:
            self.relay.frames.append((sess.id, envelope))
        if self.relay.frames_status is not None:
            answer = self.relay.frames_status(envelope)
            if answer is not None:
                self._json(*answer)
                return
        self._json(200, {"ok": True, "delivered": True})

    def _identity_revoke(self, raw):
        relay = self.relay
        try:
            body = json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            body = None
        body = body if isinstance(body, dict) else {}
        token = body.get("gh_token")
        record = {
            "keys": sorted(body),
            "token_ok": isinstance(token, str) and relay.expect_token is not None and token == relay.expect_token,
            "token_len": len(token) if isinstance(token, str) else 0,
        }
        with relay.lock:
            relay.identity_revokes.append(record)
        if relay.identity_status is not None:
            answer = relay.identity_status(record)
            if answer is not None:
                self._json(*answer)
                return
        if not record["token_ok"]:
            self._json(401, {"error": "github token rejected"})
        else:
            self._json(200, {"gh_login": relay.gh_login, "not_before": int(time.time())})

    def do_GET(self):
        self._record("GET")
        parts = urllib.parse.urlsplit(self.path)
        m = SESSION_PATH_RE.match(parts.path)
        if m and m.group(2) == "ws":
            sess = self.relay.get(m.group(1))
            if sess is None:
                self._json(404, {"error": "not found"})
            else:
                self._ws(sess, parts.query)
            return
        if not m or m.group(2) != "stream":
            self._json(404, {"error": "no such route"})
            return
        sess = self._session(m.group(1))
        if sess is None:
            return
        if sess.ended and sess.outbox.empty():
            self._json(410, {"error": "session ended"})
            return
        sess.stream_gen += 1
        gen = sess.stream_gen
        sess.stream_opens += 1
        self.send_response(200)
        self.send_header("Content-Type", "application/x-ndjson")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        try:
            while True:
                if self.relay.closing or sess.stream_gen != gen:
                    return
                try:
                    line = sess.outbox.get(timeout=0.1)
                except queue.Empty:
                    continue
                if line is None:
                    self.wfile.write(b"0\r\n\r\n")
                    self.wfile.flush()
                    return
                data = line.encode("utf-8") + b"\n"
                self.wfile.write(("%x\r\n" % len(data)).encode("ascii") + data + b"\r\n")
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            return
