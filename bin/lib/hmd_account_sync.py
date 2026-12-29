#!/usr/bin/env python3
"""hmd_account_sync.py -- the laptop half of GitHub auto-login: this laptop's id, its relay grant, a repo's slot and repo_ref, the phones a repo refuses and
the account device to evict (stdlib only; loadable by path like the other bin/lib modules, no side effects at import).

Design: docs/superpowers/specs/2026-12-26-github-auto-login.md (3.2). Wire truth: relay/contract/account-sessions.json.

THE TOKEN AND THE GRANT. grant_fetch(relay, gh_token, repo) sends `gh auth token` once (POST /identity/github/laptop) and keeps the relay's 30-day grant beside
the SHA-256 of the token that made it; the token itself is never written, exported, logged or handed to a process. A token or a grant goes only to the default
relay or one the operator approved (hmd_relay_approval), over https or to this machine. `repo`, the repository the session is in, is required: HEIMDALL_HOME,
which a repository's environment sets, names the approval store, so a store inside `repo` is not believed, and with no `repo` no relay is used. Redirects are
not followed, no proxy is taken from the environment, and TLS trusts a CA file of the system (CA_FILES) and nothing the environment names: with no such file
nothing is sent. grant_load does not compare tokens: a caller holding one checks grant["token_sha256"] == token_sha256(gh_token) itself (`gh` may have
switched accounts, and a fetch that failed leaves the older grant where it was). grant_fetch answers (grant, "ok"), or (None, why) with why one of unsupported
(an old relay), disabled (the relay's kill switch, or HMD_ACCOUNT_SYNC here), rejected (GitHub or a malformed token), rate-limited or unavailable.

WHERE. <pw_dir>/.heimdall/app/account/, 0700 with 0600 files, written and read through bin/lib/hmd_private_state.py (no link followed; a file of this user's
with no group or other permission bits, or it is not believed). pw_dir is the account database's, never $HOME, and neither HEIMDALL_HOME nor hmd_pair_optin's
test seam (HMD_TEST_CANONICAL_HOME) moves anything: a session's environment, which a repository sets, names all three. The seam only ADDS a denylist or block mark,
read and cleared with the real one. Nothing is kept in, or believed from, a git work tree but the install's own clone, which that home is on a standard install
(hmd_relay_approval.in_a_repo); a dotfiles repository at $HOME gets no grant: there is no account sync there. Files: laptop-id.json, grant-<relay>.json, fetch-<relay>.json (how the last fetch ended, for `status`), denied-<repo>.json,
blocked-<repo>.json (a removal the denylist could not take).

A REPOSITORY IS A DIRECTORY, NOT A SPELLING. slot() and the denylist go by the directory's own path (hmd_pair_optin.canonical_dir: links resolved, every name
as its parent lists it), so a case-insensitive volume (APFS, macOS's default) cannot give one checkout two slots or two lists.

FAIL CLOSED.
  * a grant that is missing, damaged, loose, foreign or expired is no grant;
  * a laptop id that is there and cannot be believed raises OSError (laptop_id, slot): a new one would show the phone a new laptop and orphan every slot;
  * a denylist that cannot be read DENIES EVERYTHING, and so does one longer than the DENY_INSTALLS_MAX a registration can carry: denied() answers a list
    equal to ["*"] in which every value is `in`. Test a phone with `install_fp in denied(repo)`, never through a set() or a copy, which would forget that.
    "*" is no digest, so the relay refuses such a roster too;
  * no denial is ever dropped to make room: deny() raises OSError on a full list, and a caller that cannot record one stops offering the repo.
deny() and clear_denied() raise OSError when the list cannot be changed, deny() ValueError for something that is no install fingerprint; grant_save() raises
ValueError or OSError, grant_delete() OSError.

CLI: hmd_account_sync.py status --relay URL --repo DIR prints {"enabled":bool,"grant":bool,"gh_login":str|null,"reason":str}; reason is switched-off, repo-off,
untrusted-relay, denylist-unreadable, ok (a grant is held), or how the last grant_fetch ended (no-grant when there was none).
"""
import argparse
import base64
import contextlib
import hashlib
import http.client
import ipaddress
import json
import os
import re
import ssl
import sys
import time
import urllib.parse
from importlib.util import module_from_spec, spec_from_file_location

DEFAULT_RELAY = "https://hmd-relay.therishabh16.workers.dev"  # DEFAULT_RELAY_URL of bin/heimdall-app
GRANT_PATH = "/identity/github/laptop"
REL = "app/account"  # under the account's own heimdall home
LAPTOP_ID_FILE = "laptop-id.json"
VERSION = 1
DENY_INSTALLS_MAX = 16  # the most a roster registration may carry
BLOCK_WHY = ("unnamed", "full")  # why a removal could not be put on the denylist: the phone named no install, or the list is full
LAPTOP_EVICT_AFTER_S = 86400
HTTP_TIMEOUT_S = 15
RESPONSE_LIMIT = 16384
TOKEN_MAX_CHARS = 255
GRANT_MAX_CHARS = 3072  # a stored grant stays under hmd_private_state.READ_LIMIT
LOGIN_MAX_CHARS = 64
REASONS = ("ok", "unsupported", "disabled", "rejected", "unavailable", "rate-limited")
GRANT_KEYS = ("laptop_grant", "gh_id", "gh_login", "exp", "token_sha256")
# The system's CA bundles; the first that holds a certificate is the whole trust: Debian/Ubuntu/Arch, Fedora/RHEL (two layouts), openSUSE, macOS/Alpine/BSD.
CA_FILES = ("/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt", "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem",
            "/etc/ssl/ca-bundle.pem", "/etc/ssl/cert.pem")

_LAPTOP_ID_RE = re.compile(r"[A-Za-z0-9_-]{22}")
_DIGEST_RE = re.compile(r"[A-Za-z0-9_-]{43}")
_SHA256_HEX_RE = re.compile(r"[0-9a-f]{64}")
_GRAPHIC_RE = re.compile(r"[\x21-\x7e]+")  # a token or a grant: no space, control or non-ASCII character
_SWITCHED_OFF = ("0", "off", "false", "no")
_MISSING = object()  # nothing is there
_BAD = object()  # something is there, or may be, and it cannot be believed


def _sibling(name):
    spec = spec_from_file_location(name, os.path.join(os.path.dirname(os.path.realpath(__file__)), name + ".py"))
    mod = module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


OPTIN = _sibling("hmd_pair_optin")  # the account's own home, and whether a repo switched pairing off
APPROVAL = OPTIN.APPROVAL  # the relays the operator approved, and the judge of "inside a git work tree"
PRIVATE = APPROVAL.PRIVATE  # files no link and no other account reaches


def _digest(data):
    """b64url_nopad(sha256(data)), the form of every fingerprint, slot and repo ref in the contract."""
    return base64.urlsafe_b64encode(hashlib.sha256(data).digest()).decode("ascii").rstrip("=")


def _key(text):
    return hashlib.sha256(os.fsencode(text)).hexdigest()[:16]


def _body(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":")).encode("utf-8")


def _warn(message):
    print("hmd_account_sync: %s" % message, file=sys.stderr)


def _whole(value):
    return value if isinstance(value, int) and not isinstance(value, bool) else None


def enabled():
    """False when HMD_ACCOUNT_SYNC is 0, off, false or no: account sync is then off and nothing is sent."""
    return os.environ.get("HMD_ACCOUNT_SYNC", "").strip().lower() not in _SWITCHED_OFF


def token_sha256(gh_token):
    """What a grant keeps of the token that made it."""
    return hashlib.sha256(gh_token.encode("utf-8")).hexdigest()


# ── the account store ────────────────────────────────────────────────────────

def _read(base, name):
    """The record `name` of the account store under the heimdall home `base`: a dict, _MISSING or _BAD. Creates nothing."""
    if base is None:
        return _BAD
    try:
        store = PRIVATE.open_dir(base, REL, False)
    except FileNotFoundError:
        return _MISSING
    except OSError:
        return _BAD
    try:
        try:
            os.stat(name, dir_fd=store, follow_symlinks=False)
        except FileNotFoundError:
            return _MISSING
        if APPROVAL.in_a_repo(store, base=base):
            return _BAD
        record = APPROVAL._record(store, name)  # read through the descriptor in_a_repo judged: the check and the read cannot disagree
    except OSError:
        return _BAD
    finally:
        os.close(store)
    return _BAD if record is None else record


def _writable_home():
    """The account's own heimdall home, made when missing. OSError when there is none, or when it is in a git work tree other than its own install clone: nothing is
    written there."""
    base = OPTIN.real_home()
    if base is None:
        raise OSError("the account database names no home directory to keep state in")
    probe = APPROVAL._deepest_dir(os.path.join(base, REL))  # judged before anything is created
    try:
        refused = APPROVAL.in_a_repo(probe, base=base)
    finally:
        os.close(probe)
    if refused:
        raise OSError("%r is inside a git work tree, where nothing is kept" % base)
    os.makedirs(base, mode=0o700, exist_ok=True)
    return base


# ── this laptop, and a repo's names on the relay ─────────────────────────────

def laptop_id():
    """This machine's id (16 random bytes, base64url), made once. OSError when it cannot be kept, or is there and cannot be believed."""
    record = _read(OPTIN.real_home(), LAPTOP_ID_FILE)
    if record is _MISSING:
        base = _writable_home()
        fresh = base64.urlsafe_b64encode(os.urandom(16)).decode("ascii").rstrip("=")
        with contextlib.suppress(FileExistsError):  # another process made one first: theirs is read below
            PRIVATE.create_once(base, REL, LAPTOP_ID_FILE, _body({"v": VERSION, "laptop_id": fresh}))
        record = _read(OPTIN.real_home(), LAPTOP_ID_FILE)
    if isinstance(record, dict) and record.get("v") == VERSION:
        value = record.get("laptop_id")
        if isinstance(value, str) and _LAPTOP_ID_RE.fullmatch(value):
            return value
    raise OSError("the laptop id cannot be believed (%s/%s/%s): remove it to make a new one" % (OPTIN.real_home(), REL, LAPTOP_ID_FILE))


def repo_ref(haid, repo):
    """What the phone, which knows a session's haid and the repo's directory name from its state, can compute too."""
    name = os.path.basename(os.path.realpath(repo))
    return _digest(b"hmd-roster-v1\0" + haid.encode("utf-8") + b"|" + os.fsencode(name))


def _slot_of(lid, real):
    return _digest(b"hmd-slot-v1\0" + lid.encode("ascii") + b"\0" + os.fsencode(real))


def slot(repo):
    """This checkout on this laptop: two checkouts of one name are two slots, two spellings of one directory are one."""
    return _slot_of(laptop_id(), OPTIN.canonical_dir(repo))


# ── the grant ────────────────────────────────────────────────────────────────

def _loopback(host):
    if host == "localhost":
        return True
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return False


def _relay_origin(relay, repo):
    """`relay` as an origin when it may be sent a token or a grant -- the default relay, or one the operator approved in a store that is not inside `repo`, over
    https or to this machine -- else None. With no `repo` to judge a store against, none."""
    origin = APPROVAL.normalize(relay)
    if origin is None or not repo:
        return None
    parsed = urllib.parse.urlsplit(origin)
    if parsed.scheme != "https" and not _loopback(parsed.hostname):
        return None
    return origin if APPROVAL.trusted(origin, DEFAULT_RELAY, repo) else None


def _grant_name(origin):
    return "grant-%s.json" % _key(origin)


def _outcome_name(origin):
    return "fetch-%s.json" % _key(origin)


def _graphic(value, limit):
    return isinstance(value, str) and len(value) <= limit and _GRAPHIC_RE.fullmatch(value) is not None


def _grant_of(value, now):
    """The grant in `value` as exactly GRANT_KEYS, or None when a field is not what it must be or `exp` is not after `now`."""
    gh_id, exp = _whole(value.get("gh_id")), _whole(value.get("exp"))
    login, digest = value.get("gh_login"), value.get("token_sha256")
    if not (_graphic(value.get("laptop_grant"), GRANT_MAX_CHARS)
            and isinstance(login, str) and 0 < len(login) <= LOGIN_MAX_CHARS and login.isprintable()
            and gh_id is not None and gh_id > 0 and exp is not None and exp > now
            and isinstance(digest, str) and _SHA256_HEX_RE.fullmatch(digest)):
        return None
    return {key: value[key] for key in GRANT_KEYS}


def grant_load(relay, repo):
    """The grant held for `relay` as {laptop_grant, gh_id, gh_login, exp, token_sha256}, or None: none, expired, unbelievable, or a relay not approved for `repo`."""
    origin = _relay_origin(relay, repo)
    if origin is None:
        return None
    record = _read(OPTIN.real_home(), _grant_name(origin))
    if not isinstance(record, dict) or record.get("v") != VERSION or record.get("relay") != origin:
        return None
    return _grant_of(record, time.time())


def grant_save(relay, grant, repo):
    """Keep `grant` (the five keys grant_load answers) for `relay`."""
    origin = _relay_origin(relay, repo)
    if origin is None:
        raise ValueError("no grant is kept for a relay that is not approved")
    kept = _grant_of(grant, 0) if isinstance(grant, dict) else None  # an expired one may be kept: grant_load never hands it out
    if kept is None:
        raise ValueError("not a laptop grant")
    base = _writable_home()
    PRIVATE.write(base, REL, _grant_name(origin), _body(dict(kept, v=VERSION, relay=origin)))


def grant_delete(relay):
    """Forget the grant for `relay`. Fine when there is none; OSError when one stays. Needs no approval: a grant may outlive it."""
    origin = APPROVAL.normalize(relay)
    if origin is None:
        return
    base = OPTIN.real_home()
    for name in (_grant_name(origin), _outcome_name(origin)):
        if base is not None:
            PRIVATE.remove(base, REL, name)
        if _read(base, name) is not _MISSING:
            raise OSError("%s could not be removed from %s/%s" % (name, base, REL))


def _tls_context():
    """A client context that verifies the relay's certificate and name against a CA file of this system's alone. Not ssl.create_default_context, which takes its CA
    locations from SSL_CERT_FILE and SSL_CERT_DIR and its key log from SSLKEYLOGFILE -- variables a repository's environment sets. OSError when no file of
    CA_FILES holds a certificate."""
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)  # requires a certificate and checks the host name
    for path in CA_FILES:
        with contextlib.suppress(OSError):  # absent, or nothing to load in it (ssl.SSLError is an OSError)
            context.load_verify_locations(cafile=path)
        if context.cert_store_stats()["x509"]:
            return context
    raise OSError("no CA certificate in any of %s" % ", ".join(CA_FILES))


def _post(origin, path, body):
    """(status, raw body) of one POST. http.client follows no redirect and takes no proxy from the environment, which a repository can set."""
    parsed = urllib.parse.urlsplit(origin)
    if parsed.scheme == "https":
        conn = http.client.HTTPSConnection(parsed.hostname, parsed.port or 443, context=_tls_context(), timeout=HTTP_TIMEOUT_S)
    else:
        conn = http.client.HTTPConnection(parsed.hostname, parsed.port or 80, timeout=HTTP_TIMEOUT_S)
    try:
        conn.request("POST", path, body=body, headers={"Content-Type": "application/json", "Accept": "application/json", "User-Agent": "heimdall"})
        answer = conn.getresponse()
        return answer.status, answer.read(RESPONSE_LIMIT + 1)
    finally:
        conn.close()


def _json_object(raw):
    if len(raw) > RESPONSE_LIMIT:
        return None
    try:
        obj = json.loads(raw.decode("utf-8"))
    except (ValueError, RecursionError):
        return None
    return obj if isinstance(obj, dict) else None


def _exchange(origin, gh_token, lid):
    """Send the token once: (grant, "ok"), else (None, why). Nothing of the request or of the answer is ever logged."""
    try:
        status, raw = _post(origin, GRANT_PATH, _body({"gh_token": gh_token, "laptop_id": lid}))
    except (OSError, http.client.HTTPException) as exc:
        _warn("the relay could not be asked: %s" % exc.__class__.__name__)
        return None, "unavailable"
    answer = _json_object(raw)
    if status == 200 and answer is not None:
        grant = _grant_of(dict(answer, token_sha256=token_sha256(gh_token)), time.time())
        return (grant, "ok") if grant is not None else (None, "unavailable")
    if status == 401:
        return None, "rejected"
    if status == 404:
        return None, "unsupported"
    if status == 429:
        return None, "rate-limited"
    if status == 503 and answer is not None and answer.get("error") in ("account sync disabled", "code pairing disabled"):
        return None, "disabled"
    return None, "unavailable"


def _keep(base, origin, grant, reason):
    """Keep what the relay answered. A failure here costs only the next send; it is said, and the grant is still the caller's."""
    try:
        if grant is not None:
            PRIVATE.write(base, REL, _grant_name(origin), _body(dict(grant, v=VERSION, relay=origin)))
        PRIVATE.write(base, REL, _outcome_name(origin), _body({"v": VERSION, "relay": origin, "reason": reason, "at": int(time.time())}))
    except OSError as exc:
        _warn("the relay's answer could not be kept: %s" % exc)


def grant_fetch(relay, gh_token, repo):
    """(grant, "ok") -- the one held when this token made it, else a new one from the relay -- or (None, why). One fetch at a time per relay, so one token
    goes out once however many processes ask. A grant that could not be kept is not asked for: nothing is sent when the store cannot be used."""
    if not enabled():
        return None, "disabled"
    origin = _relay_origin(relay, repo)
    if origin is None:
        return None, "unavailable"
    if not _graphic(gh_token, TOKEN_MAX_CHARS):
        return None, "rejected"
    try:
        base = _writable_home()
        lid = laptop_id()
        with PRIVATE.lock(base, REL, _grant_name(origin) + ".lock"):
            held = grant_load(origin, repo)
            if held is not None and held["token_sha256"] == token_sha256(gh_token):
                return held, "ok"
            grant, reason = _exchange(origin, gh_token, lid)
            _keep(base, origin, grant, reason)
            return grant, reason
    except OSError as exc:
        _warn("no grant: %s" % exc)
        return None, "unavailable"


# ── the denylist ─────────────────────────────────────────────────────────────

class _DenyAll(list):
    """What denied() answers when its list cannot be read: ["*"], and every value is `in` it."""

    def __init__(self):
        super().__init__(["*"])

    def __contains__(self, item):
        return True


def _denied_name(real):
    return "denied-%s.json" % _key(real)


def _denied_in(base, real):
    """The list the store under `base` keeps for the directory `real`: [] when none was recorded, None when it cannot be read."""
    record = _read(base, _denied_name(real))
    if record is _MISSING:
        return []
    if isinstance(record, dict) and record.get("v") == VERSION and record.get("repo") == real:
        installs = record.get("installs")
        if isinstance(installs, list) and all(isinstance(i, str) and _DIGEST_RE.fullmatch(i) for i in installs):
            return list(installs)
    return None


def denied(repo):
    """The install fingerprints this repo refuses: the real home's, then any only a test home has (hmd_pair_optin.canonical_homes). [] when there are none; ["*"]
    (everything is `in` it) when a list cannot be read, there is no real home, or there are more than a registration carries."""
    real = OPTIN.canonical_dir(repo)
    if OPTIN.real_home() is None:
        return _DenyAll()
    found = []
    for base in OPTIN.canonical_homes():
        installs = _denied_in(base, real)
        if installs is None:
            return _DenyAll()
        found += [i for i in installs if i not in found]
    return found if len(found) <= DENY_INSTALLS_MAX else _DenyAll()


def deny(repo, install_fp):
    """Refuse `install_fp` in this repo (`hmd app disconnect --device`). Nothing already refused is dropped to make room: OSError when the list holds
    DENY_INSTALLS_MAX (the caller then stops offering the repo) or cannot be read."""
    if not (isinstance(install_fp, str) and _DIGEST_RE.fullmatch(install_fp)):
        raise ValueError("not an install fingerprint")
    real = OPTIN.canonical_dir(repo)
    base = _writable_home()
    name = _denied_name(real)
    with PRIVATE.lock(base, REL, name + ".lock"):
        held = _denied_in(base, real)
        if held is None:
            raise OSError("the denylist of %s cannot be read, so it is not written over: clear_denied() resets it" % real)
        if install_fp in held:
            return
        if len(held) >= DENY_INSTALLS_MAX:
            raise OSError("the denylist of %s is full (%d): clear_denied() resets it" % (real, DENY_INSTALLS_MAX))
        PRIVATE.write(base, REL, name, _body({"v": VERSION, "repo": real, "installs": held + [install_fp]}))


def clear_denied(repo):
    """Forget the repo's denylist and block mark in every home they are read from (`hmd app connect`, `add-device`). Fine when there are none; OSError when one
    stays."""
    real = OPTIN.canonical_dir(repo)
    if OPTIN.real_home() is None:
        raise OSError("the account database names no home directory, so no denylist can be cleared")
    for base in OPTIN.canonical_homes():
        for name in (_denied_name(real), _blocked_name(real)):
            PRIVATE.remove(base, REL, name)
            if _read(base, name) is not _MISSING:
                raise OSError("the denylist of %s could not be removed from %s/%s" % (real, base, REL))


# ── the block mark ───────────────────────────────────────────────────────────

def _blocked_name(real):
    return "blocked-%s.json" % _key(real)


def blocked(repo):
    """Why this repo offers only the QR -- a phone removed with `disconnect --device` that the denylist could not take: "unnamed" (it named no install) or
    "full" -- or None. "full" too when the mark cannot be read or there is no real home: nothing automatic or typed is offered then. Read across the same
    homes as denied()."""
    real = OPTIN.canonical_dir(repo)
    if OPTIN.real_home() is None:
        return "full"
    for base in OPTIN.canonical_homes():
        record = _read(base, _blocked_name(real))
        if record is _MISSING:
            continue
        if isinstance(record, dict) and record.get("v") == VERSION and record.get("repo") == real and record.get("why") in BLOCK_WHY:
            return record["why"]
        return "full"
    return None


def block(repo, why):
    """Mark the repo as unable to refuse a removed phone on its own (see blocked()). clear_denied() lifts it."""
    if why not in BLOCK_WHY:
        raise ValueError("not a reason to block: %r" % (why,))
    real = OPTIN.canonical_dir(repo)
    PRIVATE.write(_writable_home(), REL, _blocked_name(real), _body({"v": VERSION, "repo": real, "why": why}))


# ── eviction and status ──────────────────────────────────────────────────────

def evictable(records, now):
    """The id of the account device that may be disconnected to make room: the one longest without a delivered frame (a device never delivered to counts from
    its bind), more than 24 h ago. None when there is none. QR and code devices are never picked."""
    found = []
    for rec in records:
        if not isinstance(rec, dict) or rec.get("via") != "account" or rec.get("revoked") or not isinstance(rec.get("id"), str):
            continue
        bound = _whole(rec.get("bound_at"))
        last = _whole(rec.get("last_delivered_at"))
        last = bound if last is None else last
        if last is not None and now - last > LAPTOP_EVICT_AFTER_S:
            found.append((last, bound or 0, rec["id"]))
    return min(found)[2] if found else None


def _last_reason(relay):
    origin = APPROVAL.normalize(relay)
    record = _read(OPTIN.real_home(), _outcome_name(origin)) if origin is not None else None
    reason = record.get("reason") if isinstance(record, dict) else None
    return reason if reason in REASONS and reason != "ok" else "no-grant"


def status(relay, repo):
    """What the CLI prints: whether account sync is switched on, whether a grant is held and whose, and why not when not. Sends nothing."""
    on = enabled()
    grant = grant_load(relay, repo)
    if not on:
        reason = "switched-off"
    elif OPTIN.state(repo) == OPTIN.OFF:
        reason = "repo-off"
    elif _relay_origin(relay, repo) is None:
        reason = "untrusted-relay"
    elif "*" in denied(repo):
        reason = "denylist-unreadable"
    elif grant is not None:
        reason = "ok"
    else:
        reason = _last_reason(relay)
    return {"enabled": on, "grant": grant is not None, "gh_login": None if grant is None else grant["gh_login"], "reason": reason}


def main(argv=None):
    ap = argparse.ArgumentParser(prog="hmd_account_sync.py", description=__doc__.split("\n")[0])
    ap.add_argument("action", choices=("status",))
    ap.add_argument("--relay", required=True)
    ap.add_argument("--repo", required=True)
    args = ap.parse_args(argv)
    print(json.dumps(status(args.relay, args.repo), separators=(",", ":")))
    return 0


if __name__ == "__main__":
    sys.exit(main())
