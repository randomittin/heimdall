#!/usr/bin/env bash
# test/account-sync-lib.test.sh -- bin/lib/hmd_account_sync.py, the laptop half of GitHub auto-login (design docs/superpowers/specs/2026-12-26-github-auto-login.md,
# wire truth relay/contract/account-sessions.json), and the account-device fields bin/lib/hmd_devices.py keeps.
# budget: 10 -- in-process library cases against a loopback fake relay, plus a few CLI subprocesses
#
# Hermetic: a throwaway HOME with the account database (pwd) patched to it, so the real ~/.heimdall is never read or written; the fake relay is on 127.0.0.1 and any
# connection to another address is refused by the harness, so the real relay cannot be reached. Token-shaped input is assembled at run time.
#
#   1. contract: every derivation vector, the constants the library shares with it, the default relay equal to bin/heimdall-app's
#   2. laptop_id: shape, stable, 0600 under the account's own home, one winner under a race, an unbelievable record is never replaced
#   3. slot / repo_ref: the repo's realpath, this laptop's id
#   4. grant_fetch: the request, the stored grant, no second send for the same token, one send for concurrent fetches
#   5. every response row of the contract -> one reason, nothing stored on a failure; redirects not followed; garbage, oversize and wrong types refused
#   6. an unapproved relay gets nothing, one a repository approved for itself included; plain http only to this machine; TLS trusts a fixed CA file and no
#      environment variable; HMD_ACCOUNT_SYNC; a token that is not one
#   7. corrupt, loose, expired, foreign and linked records are "no grant"; a home in a git tree and a linked store directory are sent nothing; a home that is
#      itself the install's git clone works, one inside another work tree (a dotfiles $HOME) still keeps nothing
#   8. grant_delete
#   9. the denylist, which denies everything when it cannot be read, drops nothing, is one per directory however spelled, and is not hidden by the test seam
#  10. evictable
#  11. the status CLI
#  12. hmd_devices: the account fields and `install-fp`
#  last: the gh token is nowhere on disk, in the environment, in any output or server log, and was handed to no process
set -u

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SELF_DIR="$REPO/test"

echo "account-sync-lib (bin/lib/hmd_account_sync.py: the laptop half of GitHub auto-login)"

for f in "$REPO/bin/lib/hmd_account_sync.py" "$REPO/bin/lib/hmd_devices.py" "$REPO/relay/contract/account-sessions.json"; do
  if [ ! -f "$f" ]; then
    printf '  FAIL %s is absent\n' "$f"
    printf '\n0 passed, 1 failed\n'
    exit 1
  fi
done
for tool in python3 openssl; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    printf '  FAIL required tool missing: %s\n' "$tool"
    printf '\n0 passed, 1 failed\n'
    exit 1
  fi
done

# shellcheck source=lib/private-tmp.sh disable=SC1091  # the default run never opens sourced files
. "$SELF_DIR/lib/private-tmp.sh" && hmd_private_tmp account-sync-lib || exit 1
unset HMD_ACCOUNT_SYNC HMD_TEST_CANONICAL_HOME
export HOME="$TMPDIR/home" HEIMDALL_HOME="$TMPDIR/home/.heimdall"
mkdir -p "$HEIMDALL_HOME"

# one self-signed certificate for 127.0.0.1: the HTTPS fake relay's, and the only CA that vouches for it
mkdir -p "$TMPDIR/tls"
cat > "$TMPDIR/tls/cert.cnf" <<'CNF'
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = 127.0.0.1
[ext]
subjectAltName = IP:127.0.0.1
basicConstraints = critical,CA:TRUE
CNF
if ! openssl req -x509 -newkey rsa:2048 -nodes -days 2 -config "$TMPDIR/tls/cert.cnf" -keyout "$TMPDIR/tls/key.pem" -out "$TMPDIR/tls/cert.pem" >/dev/null 2>&1; then
  printf '  FAIL openssl could not make the test certificate\n'
  printf '\n0 passed, 1 failed\n'
  exit 1
fi

python3 -B - "$REPO" "$TMPDIR" <<'PY'
import base64, contextlib, hashlib, http.server, io, json, os, pwd, re, shutil, socket, ssl, stat, subprocess, sys, tempfile, threading, time, traceback, types
from importlib.util import module_from_spec, spec_from_file_location

REPO, TMP = sys.argv[1], sys.argv[2]
LIB = os.path.join(REPO, "bin", "lib", "hmd_account_sync.py")
with open(os.path.join(REPO, "relay", "contract", "account-sessions.json"), encoding="utf-8") as fh:
    CONTRACT = json.load(fh)

# the account database: a directory of this test is the account's home, so the real one is never touched
ACCOUNT = {"home": None}
pwd.getpwuid = lambda uid: types.SimpleNamespace(pw_dir=ACCOUNT["home"])

# nothing leaves this machine: a connection to anything but loopback is refused and remembered
NETWORK_ATTEMPTS = []
_create_connection = socket.create_connection


def _loopback_only(address, *args, **kwargs):
    if address[0] not in ("127.0.0.1", "::1", "localhost"):
        NETWORK_ATTEMPTS.append(address)
        raise OSError("test: no network")
    return _create_connection(address, *args, **kwargs)


socket.create_connection = _loopback_only


def load(name):
    spec = spec_from_file_location(name, os.path.join(REPO, "bin", "lib", name + ".py"))
    mod = module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


AS = load("hmd_account_sync")
APPROVAL = load("hmd_relay_approval")
OPTIN = load("hmd_pair_optin")
DEVICES = load("hmd_devices")


def token(seed="a"):
    """What stands in for `gh auth token`: assembled at run time, shaped like nothing a scanner knows."""
    return "FIXTURE-token-" + seed * 12


def fp(seed):
    return base64.urlsafe_b64encode(hashlib.sha256(seed.encode()).digest()).decode().rstrip("=")


GRANT_BODY = CONTRACT["laptop_grant"]["responses"][0]["body"]
TTL = CONTRACT["constants"]["LAPTOP_GRANT_TTL_S"]
CERT, KEY = os.path.join(TMP, "tls", "cert.pem"), os.path.join(TMP, "tls", "key.pem")
PROJECT = tempfile.mkdtemp(prefix="project-", dir=TMP)  # the repository a session is in when it asks for a grant


def good(**over):
    """The contract's 200 answer, with an `exp` still ahead of the clock this test runs under."""
    return dict(GRANT_BODY, exp=int(time.time()) + TTL, **over)


class Relay:
    """A relay on loopback: every request is kept in .seen, the server's log in .log, and each is answered with .answer (status, body, extra headers)."""

    def __init__(self, tls=False):
        self.seen, self.log, self.delay, self.on_request = [], [], 0.0, None
        self.answer = (200, good(), {})
        relay = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                relay.seen.append({"path": self.path, "headers": dict(self.headers), "raw": raw})
                time.sleep(relay.delay)
                if relay.on_request:
                    relay.on_request()
                status, body, extra = relay.answer
                data = body if isinstance(body, bytes) else json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                for name, value in extra.items():
                    self.send_header(name, value)
                self.end_headers()
                with contextlib.suppress(OSError):
                    self.wfile.write(data)

            def log_message(self, form, *args):
                relay.log.append(form % args)

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        if tls:
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(CERT, KEY)
            self.server.socket = context.wrap_socket(self.server.socket, server_side=True)
        self.url = "%s://127.0.0.1:%d" % ("https" if tls else "http", self.server.server_address[1])

    def __enter__(self):
        threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
        return self

    def __exit__(self, *exc):
        self.server.shutdown()
        self.server.server_close()


def approved_relay(tls=False):
    """A fake relay this laptop's operator has approved."""
    relay = Relay(tls)
    APPROVAL.approve(relay.url)
    return relay


def fresh_home():
    home = tempfile.mkdtemp(prefix="account-", dir=TMP)
    os.mkdir(os.path.join(home, ".heimdall"), 0o700)
    ACCOUNT["home"] = home
    os.environ["HOME"] = home
    os.environ["HEIMDALL_HOME"] = os.path.join(home, ".heimdall")
    for name in ("HMD_ACCOUNT_SYNC", "HMD_TEST_CANONICAL_HOME", "SSL_CERT_FILE", "SSL_CERT_DIR", "SSLKEYLOGFILE"):
        os.environ.pop(name, None)
    return home


@contextlib.contextmanager
def environ(**values):
    before = {name: os.environ.get(name) for name in values}
    os.environ.update(values)
    try:
        yield
    finally:
        for name, value in before.items():
            if value is None:
                os.environ.pop(name, None)
            else:
                os.environ[name] = value


def new_repo(name=None):
    parent = tempfile.mkdtemp(prefix="repo-", dir=TMP)
    if name is None:
        return parent
    path = os.path.join(parent, name)
    os.mkdir(path)
    return path


def store_dir(home):
    return os.path.join(home, ".heimdall", "app", "account")


def stored(home, prefix):
    """The path of the one file of that kind in the account store."""
    names = [n for n in os.listdir(store_dir(home)) if n.startswith(prefix) and n.endswith(".json")]
    assert len(names) == 1, "%s files: %r" % (prefix, names)
    return os.path.join(store_dir(home), names[0])


def mode(path):
    return stat.S_IMODE(os.stat(path).st_mode)


def check(condition, what=""):
    if not condition:
        raise AssertionError(what)


def raises(kind, fn, *args):
    try:
        fn(*args)
    except kind:
        return True
    return False


def write_bytes(path, data, perms=0o600):
    with contextlib.suppress(FileNotFoundError):
        os.unlink(path)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, perms)
    os.write(fd, data)
    os.fchmod(fd, perms)
    os.close(fd)


def read_bytes(path):
    with open(path, "rb") as fh:
        return fh.read()


CASES = []


def case(name):
    def register(fn):
        CASES.append((name, fn))
        return fn
    return register


# ── 1. the contract ──────────────────────────────────────────────────────────

@case("every derivation vector of the contract")
def _(home):
    d = CONTRACT["derivations"]
    check(set(d) == {"install_fp", "repo_ref", "slot", "list_pop_message", "claim_pop_message"}, "vectors: %s" % sorted(d))
    v = d["install_fp"]["vector"]
    check(AS._digest(bytes.fromhex(v["raw_hex"])) == v["out"], "install_fp")
    v = d["repo_ref"]["vector"]
    check(AS.repo_ref(v["haid"], "/nowhere/" + v["repo_basename"]) == v["out"], "repo_ref")
    v = d["slot"]["vector"]
    check(AS._slot_of(v["laptop_id"], v["repo_realpath"]) == v["out"], "slot")
    v = d["list_pop_message"]["vector"]  # the two pop messages are the phone's and the relay's: pinned here, no laptop code builds them
    check("hmd-account-list-v1\n%d" % v["ts"] == v["out"], "list_pop_message")
    v = d["claim_pop_message"]["vector"]
    check("hmd-account-claim-v1\n%s\n%d" % (v["session_id"], v["ts"]) == v["out"], "claim_pop_message")


@case("the constants and binding patterns shared with the contract")
def _(home):
    constants, bindings = CONTRACT["constants"], CONTRACT["bindings"]
    check(AS.DENY_INSTALLS_MAX == constants["DENY_INSTALLS_MAX"], "DENY_INSTALLS_MAX")
    check(AS.LAPTOP_EVICT_AFTER_S == constants["LAPTOP_EVICT_AFTER_S"], "LAPTOP_EVICT_AFTER_S")
    check(re.match(bindings["laptop_id"]["match"], AS.laptop_id()), "laptop_id pattern")
    repo = new_repo()
    AS.deny(repo, bindings["digest32"]["example"])
    check(AS.denied(repo) == [bindings["digest32"]["example"]], "digest32 example")


@case("the default relay is bin/heimdall-app's and needs no approval")
def _(home):
    with open(os.path.join(REPO, "bin", "heimdall-app"), encoding="utf-8") as fh:
        found = re.search(r'^DEFAULT_RELAY_URL="([^"]+)"$', fh.read(), re.M)
    check(found and AS.DEFAULT_RELAY == found.group(1), "DEFAULT_RELAY %r" % AS.DEFAULT_RELAY)
    grant = {"laptop_grant": "FIXTUREgrant", "gh_id": 1, "gh_login": "octocat", "exp": int(time.time()) + 60, "token_sha256": "0" * 64}
    AS.grant_save(AS.DEFAULT_RELAY, grant, PROJECT)
    check(AS.grant_load(AS.DEFAULT_RELAY, PROJECT) == grant, "no approval needed for the default relay")


# ── 2. laptop_id ─────────────────────────────────────────────────────────────

@case("laptop_id: 22 characters, stable, 0600 in the account's own home whatever HEIMDALL_HOME says")
def _(home):
    elsewhere = tempfile.mkdtemp(dir=TMP)
    os.environ["HEIMDALL_HOME"] = elsewhere
    first, second = AS.laptop_id(), AS.laptop_id()
    check(first == second and re.match(r"[A-Za-z0-9_-]{22}\Z", first), "%r %r" % (first, second))
    path = os.path.join(store_dir(home), "laptop-id.json")
    check(os.path.isfile(path), "not stored under the account home")
    check(mode(path) == 0o600 and mode(store_dir(home)) == 0o700, "modes %o %o" % (mode(path), mode(store_dir(home))))
    check(os.listdir(elsewhere) == [], "HEIMDALL_HOME was written: %r" % os.listdir(elsewhere))


@case("laptop_id: eight racing threads agree on one id")
def _(home):
    gate, out = threading.Barrier(8), []

    def run():
        gate.wait()
        out.append(AS.laptop_id())

    threads = [threading.Thread(target=run) for _ in range(8)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    check(len(out) == 8 and len(set(out)) == 1, "%r" % sorted(set(out)))


@case("laptop_id: when another process makes the id first, theirs is the id and is not written over")
def _(home):
    path = os.path.join(store_dir(home), "laptop-id.json")
    theirs = "B" * 22
    urandom = os.urandom

    def racing(n):
        if n == 16 and not os.path.exists(path):  # after laptop_id() found none, before it makes one
            os.makedirs(store_dir(home), 0o700, exist_ok=True)
            write_bytes(path, json.dumps({"v": 1, "laptop_id": theirs}).encode())
        return urandom(n)

    os.urandom = racing
    try:
        mine = AS.laptop_id()
    finally:
        os.urandom = urandom
    check(mine == theirs, "their id was not taken: %r" % mine)
    check(json.loads(read_bytes(path))["laptop_id"] == theirs, "their record was written over")


@case("laptop_id: a record that cannot be believed raises and is left as it is")
def _(home):
    AS.laptop_id()
    path = os.path.join(store_dir(home), "laptop-id.json")
    for bad, perms in ((b'{"v":1,"laptop_id":"short"}', 0o600), (b"{", 0o600), (b'{"v":1,"laptop_id":"AAAAAAAAAAAAAAAAAAAAAA"}', 0o644)):
        write_bytes(path, bad, perms)
        check(raises(OSError, AS.laptop_id), "%r accepted" % bad)
        check(read_bytes(path) == bad, "overwritten")


# ── 3. slot and repo_ref ─────────────────────────────────────────────────────

@case("slot and repo_ref come from the repo's realpath and this laptop's id")
def _(home):
    repo = new_repo("hmdapp")
    link = os.path.join(os.path.dirname(repo), "linked")
    os.symlink(repo, link)
    check(AS.slot(link) == AS.slot(repo) == AS._slot_of(AS.laptop_id(), os.path.realpath(repo)), "slot of a link")
    check(AS.slot(new_repo("hmdapp")) != AS.slot(repo), "another checkout of the same name, another slot")
    check(AS.repo_ref("haid:x", link) == AS.repo_ref("haid:x", repo), "repo_ref of a link")
    check(AS.repo_ref("haid:x", repo) != AS.repo_ref("haid:y", repo), "repo_ref takes the haid")
    first = AS.slot(repo)
    fresh_home()
    check(AS.slot(repo) != first, "another laptop, another slot")


# ── 4. grant_fetch ───────────────────────────────────────────────────────────

@case("grant_fetch: sends the token once, keeps the grant 0600, answers from the store afterwards")
def _(home):
    with approved_relay() as relay:
        grant, reason = AS.grant_fetch(relay.url, token(), PROJECT)
        check(reason == "ok" and grant is not None, "reason %r" % reason)
        check(set(grant) == {"laptop_grant", "gh_id", "gh_login", "exp", "token_sha256"}, "keys %r" % sorted(grant))
        check((grant["laptop_grant"], grant["gh_id"], grant["gh_login"]) == (GRANT_BODY["laptop_grant"], GRANT_BODY["gh_id"], GRANT_BODY["gh_login"]), "%r" % grant)
        check(grant["token_sha256"] == hashlib.sha256(token().encode()).hexdigest() == AS.token_sha256(token()), "token_sha256")
        request = relay.seen[0]
        check(request["path"] == CONTRACT["laptop_grant"]["path"], request["path"])
        check(json.loads(request["raw"]) == {"gh_token": token(), "laptop_id": AS.laptop_id()}, "body %r" % request["raw"])
        check(len(request["raw"]) <= CONTRACT["constants"]["MAX_BODY_BYTES"], "body too large")
        check(request["headers"].get("Content-Type") == "application/json", "content type")
        check(AS.grant_load(relay.url, PROJECT) == grant, "load")
        check(mode(stored(home, "grant-")) == 0o600, "grant mode")
        check(AS.grant_fetch(relay.url, token(), PROJECT) == (grant, "ok") and len(relay.seen) == 1, "sent again for the same token")
        other, reason = AS.grant_fetch(relay.url, token("b"), PROJECT)
        check(reason == "ok" and len(relay.seen) == 2 and other["token_sha256"] == AS.token_sha256(token("b")), "another token is sent")


@case("five concurrent fetches send the token once")
def _(home):
    with approved_relay() as relay:
        relay.delay = 0.2
        AS.laptop_id()
        results = []
        threads = [threading.Thread(target=lambda: results.append(AS.grant_fetch(relay.url, token(), PROJECT))) for _ in range(5)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        check(len(relay.seen) == 1, "%d requests" % len(relay.seen))
        check(len(results) == 5 and all(reason == "ok" for _g, reason in results), "%r" % [r for _g, r in results])


@case("a grant that cannot be stored is still returned, with a warning that names no secret")
def _(home):
    with approved_relay() as relay:
        def break_store():
            shutil.rmtree(store_dir(home))
            write_bytes(store_dir(home), b"a file where the store was")

        relay.on_request = break_store
        errors = io.StringIO()
        with contextlib.redirect_stderr(errors):
            grant, reason = AS.grant_fetch(relay.url, token(), PROJECT)
        check(reason == "ok" and grant["gh_login"] == "octocat", "%r %r" % (grant, reason))
        check(errors.getvalue().strip(), "no warning")
        check(token() not in errors.getvalue() and grant["laptop_grant"] not in errors.getvalue(), "secret printed")


# ── 5. the relay's answers ───────────────────────────────────────────────────

@case("every response row of the contract maps to its reason and keeps nothing on a failure")
def _(home):
    want = {200: "ok", 400: "unavailable", 401: "rejected", 404: "unsupported", 429: "rate-limited", 502: "unavailable", 503: "disabled"}
    for row in CONTRACT["laptop_grant"]["responses"] + CONTRACT["errors_common"]:
        with approved_relay() as relay:
            relay.answer = (row["status"], good() if row["status"] == 200 else row["body"], {})
            grant, reason = AS.grant_fetch(relay.url, token(), PROJECT)
            expected = want[row["status"]]
            if row["status"] == 503 and isinstance(row["body"], dict) and row["body"].get("error") == "account sync unavailable":
                expected = "unavailable"
            check(reason == expected, "%s %s -> %s (want %s)" % (row["status"], row["body"], reason, expected))
            check((grant is not None) == (reason == "ok"), "grant for %s" % reason)
            check((AS.grant_load(relay.url, PROJECT) is not None) == (reason == "ok"), "stored for %s" % reason)
    with approved_relay() as relay:
        relay.answer = (503, b"<html>over capacity</html>", {})
        check(AS.grant_fetch(relay.url, token(), PROJECT) == (None, "unavailable"), "a 503 that is not the relay's refusal")


@case("redirects are not followed")
def _(home):
    with approved_relay() as target, approved_relay() as relay:
        for status in (301, 302, 303, 307, 308):
            relay.answer = (status, {}, {"Location": target.url + CONTRACT["laptop_grant"]["path"]})
            check(AS.grant_fetch(relay.url, token(), PROJECT) == (None, "unavailable"), "status %d" % status)
        check(target.seen == [], "the redirect was followed: %r" % target.seen)
        check(AS.grant_load(relay.url, PROJECT) is None, "stored")


@case("garbage, oversize and ill-typed answers are refused and nothing is stored")
def _(home):
    padded = json.dumps(good()).encode() + b" " * 20000
    bad = [b"<html>", b"[]", b"{}", padded, good(gh_id=True), good(gh_id="1"), good(gh_id=0), good(gh_id=-3), good(laptop_grant=""),
           good(laptop_grant="two words"), good(laptop_grant="x" * 3500), good(gh_login=""), good(gh_login="x\x1b[2J"), good(gh_login="x" * 80),
           dict(GRANT_BODY, exp=int(time.time()) - 1), dict(GRANT_BODY, exp="soon"), dict(GRANT_BODY, exp=True)]
    with approved_relay() as relay:
        for body in bad:
            relay.answer = (200, body, {})
            check(AS.grant_fetch(relay.url, token(), PROJECT) == (None, "unavailable"), "accepted %r" % (body[:80] if isinstance(body, bytes) else body))
        check(AS.grant_load(relay.url, PROJECT) is None, "stored")
    closed = socket.socket()
    closed.bind(("127.0.0.1", 0))
    url = "http://127.0.0.1:%d" % closed.getsockname()[1]
    closed.close()
    APPROVAL.approve(url)
    check(AS.grant_fetch(url, token(), PROJECT) == (None, "unavailable"), "connection refused")


# ── 6. who is asked at all ───────────────────────────────────────────────────

@case("an unapproved relay is sent nothing and handed no grant")
def _(home):
    with Relay() as relay:
        check(AS.grant_fetch(relay.url, token(), PROJECT) == (None, "unavailable"), "fetched from an unapproved relay")
        check(relay.seen == [], "a request was sent")
        check(not os.path.exists(store_dir(home)), "something was written for it")
        grant = {"laptop_grant": "FIXTUREgrant", "gh_id": 1, "gh_login": "octocat", "exp": int(time.time()) + 60, "token_sha256": "0" * 64}
        check(raises(ValueError, AS.grant_save, relay.url, grant, PROJECT), "saved for an unapproved relay")
        APPROVAL.approve(relay.url)
        AS.grant_fetch(relay.url, token(), PROJECT)
        check(AS.grant_load(relay.url, PROJECT) is not None, "approved")
        APPROVAL.forget(relay.url)
        check(AS.grant_load(relay.url, PROJECT) is None, "handed out after the approval was taken back")


@case("plain http goes to this machine only")
def _(home):
    for url in ("http://relay.example.test", "http://192.0.2.7:8787"):
        APPROVAL.approve(url)
        before = len(NETWORK_ATTEMPTS)
        check(AS.grant_fetch(url, token(), PROJECT) == (None, "unavailable"), url)
        check(len(NETWORK_ATTEMPTS) == before, "a connection was tried to %s" % url)
    APPROVAL.approve("https://relay.example.test")
    before = len(NETWORK_ATTEMPTS)
    check(AS.grant_fetch("https://relay.example.test", token(), PROJECT) == (None, "unavailable"), "https")
    check(len(NETWORK_ATTEMPTS) == before + 1, "the harness saw no https attempt, so the check above proves nothing")


@case("an approval planted in the repository does not get its relay the token; no repository, no relay")
def _(home):
    repo = new_repo("checkout")  # no .git: only naming the repository guards it
    with Relay() as relay:
        planted = os.path.join(repo, ".hh", "app", "relay-approved")
        os.makedirs(planted, 0o700)
        name = hashlib.sha256(relay.url.encode()).hexdigest()[:16] + ".json"
        write_bytes(os.path.join(planted, name), json.dumps({"v": 1, "relay": relay.url, "approved_at": 1}).encode())
        os.environ["HEIMDALL_HOME"] = os.path.join(repo, ".hh")
        check(APPROVAL.trusted(relay.url, AS.DEFAULT_RELAY), "the planted record is not a believable one, so this proves nothing")
        check(AS.grant_fetch(relay.url, token(), repo) == (None, "unavailable"), "fetched")
        check(relay.seen == [], "the token went to the relay the repository approved")
        grant = {"laptop_grant": "FIXTUREgrant", "gh_id": 1, "gh_login": "octocat", "exp": int(time.time()) + 60, "token_sha256": "0" * 64}
        check(raises(ValueError, AS.grant_save, relay.url, grant, repo), "saved")
        said = AS.status(relay.url, repo)  # hmd_pair_optin already calls a repo with such a home off
        check((said["reason"], said["grant"]) == ("repo-off", False), "status %r" % said)
    os.environ["HEIMDALL_HOME"] = os.path.join(home, ".heimdall")
    with approved_relay() as relay:  # the operator's own approval
        check(AS.grant_fetch(relay.url, token(), repo)[1] == "ok", "an approved relay")
        for nothing in (None, ""):
            check(AS.grant_load(relay.url, nothing) is None, "a grant was handed out with no repository to judge by")
            check(AS.grant_fetch(relay.url, token("b"), nothing) == (None, "unavailable"), "fetched with no repository")
        check(len(relay.seen) == 1, "sent with no repository")


@case("TLS takes neither its trust nor a key log from the environment")
def _(home):
    repo = new_repo()
    keys = os.path.join(home, "keys.log")
    with approved_relay(tls=True) as relay:
        with environ(SSL_CERT_FILE=CERT, SSL_CERT_DIR=os.path.dirname(CERT), SSLKEYLOGFILE=keys):
            got = AS.grant_fetch(relay.url, token(), repo)
        check(got == (None, "unavailable"), "a CA the environment named was trusted: %r" % (got,))
        check(relay.seen == [], "the token was sent")
        check(not os.path.exists(keys), "TLS secrets were logged where the environment said")


@case("TLS verifies with a fixed CA file of this system and sends nothing without one")
def _(home):
    repo = new_repo()
    context = AS._tls_context()  # this machine's own
    check(context.verify_mode == ssl.CERT_REQUIRED and context.check_hostname, "not verifying")
    check(context.cert_store_stats()["x509"] > 0, "no CA loaded")
    empty = os.path.join(home, "empty.pem")
    write_bytes(empty, b"")
    fixed = AS.CA_FILES
    with approved_relay(tls=True) as relay:
        try:
            for files in ((), (os.path.join(home, "absent.pem"),), (empty,)):
                AS.CA_FILES = files
                check(AS.grant_fetch(relay.url, token(), repo) == (None, "unavailable"), "fetched with CA files %r" % (files,))
            check(relay.seen == [], "sent unverified")
            AS.CA_FILES = (os.path.join(home, "absent.pem"), empty, CERT)
            check(AS.grant_fetch(relay.url, token(), repo)[1] == "ok" and len(relay.seen) == 1, "the fixed file was not used")
        finally:
            AS.CA_FILES = fixed


@case("HMD_ACCOUNT_SYNC=0, off, false and no switch it off: nothing is sent")
def _(home):
    with approved_relay() as relay:
        for value in ("0", "off", "false", "no", "OFF", " No "):
            os.environ["HMD_ACCOUNT_SYNC"] = value
            check(AS.enabled() is False, repr(value))
            check(AS.grant_fetch(relay.url, token(), PROJECT) == (None, "disabled"), "fetched with %r" % value)
        check(relay.seen == [], "a request was sent")
        for value in ("", "1", "on", "yes"):
            os.environ["HMD_ACCOUNT_SYNC"] = value
            check(AS.enabled() is True, repr(value))
        os.environ.pop("HMD_ACCOUNT_SYNC")
        check(AS.enabled() is True, "unset")


@case("a token that is not one is refused without a request")
def _(home):
    with approved_relay() as relay:
        for bad in ("", "a b", "x\ny", "x" * 256, "é", None):
            check(AS.grant_fetch(relay.url, bad, PROJECT) == (None, "rejected"), repr(bad))
        check(relay.seen == [], "a request was sent")


# ── 7. the stores ────────────────────────────────────────────────────────────

@case("corrupt, loose, expired, foreign and linked grants are no grant, and a fetch replaces them")
def _(home):
    with approved_relay() as relay:
        AS.grant_fetch(relay.url, token(), PROJECT)
        path = stored(home, "grant-")
        record = json.loads(read_bytes(path))
        variants = [(b"{", 0o600), (b"[]", 0o600)]
        for over in ({"v": 2}, {"relay": "https://other.example.test"}, {"exp": int(time.time()) - 1}, {"gh_id": True},
                     {"token_sha256": "zz"}, {"laptop_grant": None}, {"gh_login": "a\nb"}):
            variants.append((json.dumps(dict(record, **over)).encode(), 0o600))
        variants.append((json.dumps(record).encode(), 0o644))
        for data, perms in variants:
            write_bytes(path, data, perms)
            check(AS.grant_load(relay.url, PROJECT) is None, "believed %r mode %o" % (data[:100], perms))
        kept = os.path.join(TMP, "kept-%s.json" % os.path.basename(home))
        write_bytes(kept, json.dumps(record).encode())
        os.unlink(path)
        os.symlink(kept, path)
        check(AS.grant_load(relay.url, PROJECT) is None, "a link was followed")
        sent = len(relay.seen)
        grant, reason = AS.grant_fetch(relay.url, token(), PROJECT)
        check(reason == "ok" and len(relay.seen) == sent + 1 and AS.grant_load(relay.url, PROJECT) == grant, "not replaced: %r" % reason)
        check(not os.path.islink(path) and read_bytes(kept) == json.dumps(record).encode(), "written through the link")


@case("a home inside a git work tree keeps nothing and is sent nothing")
def _(home):
    outside = tempfile.mkdtemp(dir=TMP)
    os.environ["HEIMDALL_HOME"] = outside  # the approval store, which is outside the tree
    with approved_relay() as relay:
        os.mkdir(os.path.join(home, ".git"))
        check(AS.grant_fetch(relay.url, token(), PROJECT) == (None, "unavailable"), "fetched")
        check(relay.seen == [], "the token was sent with nowhere to keep the grant")
        check(not os.path.exists(os.path.join(home, ".heimdall", "app")), "a store was made in a git tree")
        grant = {"laptop_grant": "FIXTUREgrant", "gh_id": 1, "gh_login": "octocat", "exp": int(time.time()) + 60, "token_sha256": "0" * 64}
        check(raises(OSError, AS.grant_save, relay.url, grant, PROJECT), "grant_save")
        check(raises(OSError, AS.laptop_id), "laptop_id")
        check(raises(OSError, AS.deny, new_repo(), fp("a")), "deny")
        check(AS.grant_load(relay.url, PROJECT) is None, "load")


@case("an account home installed as a git clone (what install.sh leaves) keeps the laptop id, the grant and the denylist")
def _(home):
    subprocess.run(["git", "init", "-q", os.path.join(home, ".heimdall")], check=True, timeout=30)
    with approved_relay() as relay:
        grant, reason = AS.grant_fetch(relay.url, token(), PROJECT)
        check(reason == "ok" and AS.grant_load(relay.url, PROJECT) == grant, "%r %r" % (grant, reason))
        check(mode(stored(home, "grant-")) == 0o600 and mode(store_dir(home)) == 0o700, "modes")
        check(len(AS.laptop_id()) == 22, "laptop id")
        repo = new_repo()
        AS.deny(repo, fp("a"))
        check(AS.denied(repo) == [fp("a")], "%r" % AS.denied(repo))
        AS.block(repo, "full")
        check(AS.blocked(repo) == "full", "blocked")
        AS.clear_denied(repo)
        check(AS.denied(repo) == [] and AS.blocked(repo) is None, "cleared")
        out, _text = status(relay.url, repo)
        check(out == {"enabled": True, "grant": True, "gh_login": "octocat", "reason": "ok"}, "%r" % out)


@case("an install clone inside another git work tree (a dotfiles repository at $HOME) keeps nothing")
def _(home):
    subprocess.run(["git", "init", "-q", os.path.join(home, ".heimdall")], check=True, timeout=30)
    os.mkdir(os.path.join(home, ".git"))
    os.environ["HEIMDALL_HOME"] = tempfile.mkdtemp(dir=TMP)  # the approval store, which is outside the tree
    with approved_relay() as relay:
        check(AS.grant_fetch(relay.url, token(), PROJECT) == (None, "unavailable") and relay.seen == [], "sent with nowhere to keep the grant")
        check(raises(OSError, AS.laptop_id) and raises(OSError, AS.deny, new_repo(), fp("a")), "written")
        check(not os.path.exists(os.path.join(home, ".heimdall", "app")), "a store was made")


@case("a store directory that is a link is sent nothing and written nowhere")
def _(home):
    target = tempfile.mkdtemp(dir=TMP)
    os.mkdir(os.path.join(home, ".heimdall", "app"), 0o700)
    os.symlink(target, store_dir(home))
    with approved_relay() as relay:
        check(AS.grant_fetch(relay.url, token(), PROJECT) == (None, "unavailable"), "fetched")
        check(relay.seen == [], "sent")
        check(os.listdir(target) == [], "written through the link: %r" % os.listdir(target))


# ── 8. grant_delete ──────────────────────────────────────────────────────────

@case("grant_delete removes the grant; absent is fine and creates nothing; one that stays is an error")
def _(home):
    AS.grant_delete("https://relay.example.test")
    AS.grant_delete("not a url")
    check(not os.path.exists(store_dir(home)), "delete created the store")
    with approved_relay() as relay:
        AS.grant_fetch(relay.url, token(), PROJECT)
        APPROVAL.forget(relay.url)
        AS.grant_delete(relay.url)  # deleting needs no approval
        APPROVAL.approve(relay.url)
        check(AS.grant_load(relay.url, PROJECT) is None, "still there")
        AS.grant_delete(relay.url)
        AS.grant_fetch(relay.url, token(), PROJECT)
        check(len(relay.seen) == 2, "not fetched again after a delete")
        os.chmod(store_dir(home), 0o500)
        try:
            check(raises(OSError, AS.grant_delete, relay.url), "a grant that stayed was reported deleted")
        finally:
            os.chmod(store_dir(home), 0o700)


# ── 9. the denylist ──────────────────────────────────────────────────────────

@case("the denylist is per repo realpath and lives under the account's home")
def _(home):
    repo = new_repo("hmdapp")
    link = os.path.join(os.path.dirname(repo), "linked")
    os.symlink(repo, link)
    check(AS.denied(repo) == [], "empty")
    AS.deny(repo, fp("a"))
    AS.deny(link, fp("b"))
    AS.deny(repo, fp("a"))  # already denied: nothing moves
    check(AS.denied(repo) == AS.denied(link) == [fp("a"), fp("b")], "%r" % AS.denied(repo))
    check(AS.denied(new_repo("hmdapp")) == [], "another repo")
    check(os.listdir(repo) == [], "the repo was written to: %r" % os.listdir(repo))
    AS.clear_denied(link)
    check(AS.denied(repo) == [], "cleared")
    AS.clear_denied(repo)
    for bad in ("", "short", "a" * 44, "a" * 42 + "=", None):
        check(raises(ValueError, AS.deny, repo, bad), "accepted %r" % (bad,))


@case("a denylist that cannot be read denies everything and is never written over")
def _(home):
    repo = new_repo()
    AS.deny(repo, fp("a"))
    path = stored(home, "denied-")
    record = json.loads(read_bytes(path))
    variants = [(b"{", 0o600), (b"[]", 0o600), (json.dumps(record).encode(), 0o644)]
    for over in ({"v": 2}, {"repo": "/elsewhere"}, {"installs": "all"}, {"installs": ["not a digest"]}):
        variants.append((json.dumps(dict(record, **over)).encode(), 0o600))
    for data, perms in variants:
        write_bytes(path, data, perms)
        held = AS.denied(repo)
        check(fp("zzz") in held and fp("a") in held and "*" in held and held == ["*"], "not fail closed: %r %r" % (data[:80], held))
        check(raises(OSError, AS.deny, repo, fp("b")), "written over %r" % data[:80])
        check(read_bytes(path) == data, "changed")
    AS.clear_denied(repo)
    check(AS.denied(repo) == [] and fp("a") not in AS.denied(repo), "clear resets")


@case("a denial is never dropped: the seventeenth is refused and the sixteen stay")
def _(home):
    repo = new_repo()
    full = [fp(str(n)) for n in range(AS.DENY_INSTALLS_MAX)]
    for one in full:
        AS.deny(repo, one)
    check(raises(OSError, AS.deny, repo, fp("one-more")), "a seventeenth denial was taken")
    check(AS.denied(repo) == full, "a denial was dropped: %r" % AS.denied(repo))
    AS.deny(repo, full[0])  # already denied: nothing to add, nothing to refuse
    check(AS.denied(repo) == full, "changed")
    path = stored(home, "denied-")  # a longer list, which no registration can carry whole, denies everything
    write_bytes(path, json.dumps(dict(json.loads(read_bytes(path)), installs=full + [fp("one-more")])).encode())
    check(fp("zzz") in AS.denied(repo), "an over-long list was handed on as it is")


@case("one directory spelled two ways is one slot and one denylist")
def _(home):
    repo = new_repo("Case-Repo")
    other = os.path.join(os.path.dirname(repo), "case-repo")
    if not os.path.exists(other):
        print("       (this filesystem is case-sensitive: there is no second spelling to compare)")
        return
    AS.deny(repo, fp("one"))
    check(AS.denied(other) == [fp("one")], "the other spelling missed the denial: %r" % AS.denied(other))
    AS.deny(other, fp("two"))
    check(AS.denied(repo) == [fp("one"), fp("two")], "two lists for one directory: %r" % AS.denied(repo))
    check(AS.slot(other) == AS.slot(repo) == AS._slot_of(AS.laptop_id(), os.path.realpath(repo)), "not one slot, of the directory's own spelling")
    AS.clear_denied(other)
    check(AS.denied(repo) == [], "cleared under one spelling, kept under the other")


@case("HMD_TEST_CANONICAL_HOME adds a denylist to read and moves nothing else")
def _(home):
    repo = new_repo()
    real = os.path.realpath(repo)
    AS.deny(repo, fp("real"))
    mine = AS.laptop_id()
    seam = tempfile.mkdtemp(prefix="seam-", dir=TMP)  # what a repository's environment can name: any directory with the marker
    write_bytes(os.path.join(seam, OPTIN.SEAM_MARKER), b"")
    theirs = os.path.join(seam, "app", "account")
    os.makedirs(theirs, 0o700)
    write_bytes(os.path.join(theirs, "laptop-id.json"), json.dumps({"v": 1, "laptop_id": "Z" * 22}).encode())
    listed = os.path.join(theirs, AS._denied_name(real))
    with environ(HMD_TEST_CANONICAL_HOME=seam):
        check(seam in OPTIN.canonical_homes(), "the seam is not believed, so this proves nothing")
        check(AS.denied(repo) == [fp("real")], "the seam hid the real home's denials: %r" % AS.denied(repo))
        check(AS.laptop_id() == mine, "the seam moved the laptop id")
        write_bytes(listed, json.dumps({"v": 1, "repo": real, "installs": [fp("real"), fp("seam")]}).encode())
        check(AS.denied(repo) == [fp("real"), fp("seam")], "the two lists are not one: %r" % AS.denied(repo))
        AS.deny(repo, fp("later"))
    check(AS.denied(repo) == [fp("real"), fp("later")], "a denial made under the seam was lost when the seam went")
    with approved_relay() as relay:
        grant, reason = AS.grant_fetch(relay.url, token(), repo)
        check(reason == "ok", reason)
        with environ(HMD_TEST_CANONICAL_HOME=seam):
            check(AS.grant_load(relay.url, repo) == grant, "the seam hid the grant")
            check(AS.grant_fetch(relay.url, token(), repo) == (grant, "ok") and len(relay.seen) == 1, "the token was sent again")
    with environ(HMD_TEST_CANONICAL_HOME=seam):
        write_bytes(listed, b"{")
        check(fp("zzz") in AS.denied(repo), "an unreadable list in the seam did not deny everything")
        AS.clear_denied(repo)
        check(AS.denied(repo) == [], "clear left a list behind")
    check(AS.denied(repo) == [], "clear did not reach the real home")


@case("a removal the denylist could not take is marked beside it, kept until cleared, and an unreadable mark counts")
def _(home):
    repo, other = new_repo("hmdapp"), new_repo("hmdapp")
    check(AS.blocked(repo) is None, "nothing marked")
    AS.block(repo, "unnamed")
    check(AS.blocked(repo) == "unnamed" and AS.blocked(other) is None and AS.denied(repo) == [], "%r %r" % (AS.blocked(repo), AS.denied(repo)))
    check(raises(ValueError, AS.block, repo, "because"), "an unknown reason was recorded")
    AS.block(repo, "full")
    check(AS.blocked(repo) == "full", "the later reason was not kept")
    path = stored(home, "blocked-")
    check(mode(path) == 0o600, "%o" % mode(path))
    record = json.loads(read_bytes(path))
    for data, perms in ((b"{", 0o600), (json.dumps(record).encode(), 0o644), (json.dumps(dict(record, repo="/elsewhere")).encode(), 0o600),
                        (json.dumps(dict(record, why="?")).encode(), 0o600), (json.dumps(dict(record, v=2)).encode(), 0o600)):
        write_bytes(path, data, perms)
        check(AS.blocked(repo) == "full", "an unreadable mark did not count: %r" % data[:80])
    AS.clear_denied(repo)
    check(AS.blocked(repo) is None, "clear_denied left the mark")


# ── 10. evictable ────────────────────────────────────────────────────────────

@case("evictable: the account device longest without delivery, past 24 h; never a QR or code one")
def _(home):
    now, day = 2000000000, 86400

    def rec(ident, via="account", last=None, bound=now - 5 * day, **more):
        row = dict(more, id=ident, via=via, bound_at=bound)
        if last is not None:
            row["last_delivered_at"] = last
        return row

    rows = [rec("qr", "qr", now - 9 * day), rec("code", "code", now - 9 * day), rec("fresh", last=now - 3600),
            rec("old", last=now - 2 * day), rec("older", last=now - 3 * day)]
    check(AS.evictable(rows, now) == "older", "%r" % AS.evictable(rows, now))
    check(AS.evictable(rows[:3], now) is None, "a QR or code device was picked")
    check(AS.evictable([rec("edge", last=now - day)], now) is None, "exactly 24 h")
    check(AS.evictable([rec("edge", last=now - day - 1)], now) == "edge", "past 24 h")
    check(AS.evictable([rec("never", bound=now - 2 * day)], now) == "never", "never delivered counts from the bind")
    check(AS.evictable([rec("young", bound=now - 100)], now) is None, "young")
    check(AS.evictable([rec("gone", last=now - 9 * day, revoked=True)], now) is None, "revoked")
    check(AS.evictable([], now) is None, "none")
    check(AS.evictable([{"via": "account"}, "junk", rec("x", last="yesterday", bound=now - 2 * day)], now) == "x", "junk")


# ── 11. the status CLI ───────────────────────────────────────────────────────

CLI_WRAPPER = ("import pwd, runpy, sys, types\n"
               "home = sys.argv.pop(1)\n"
               "pwd.getpwuid = lambda uid: types.SimpleNamespace(pw_dir=home)\n"
               "sys.argv = sys.argv[1:]\n"
               "runpy.run_path(sys.argv[0], run_name='__main__')\n")


def cli(*args, **env):
    return subprocess.run([sys.executable, "-B", "-c", CLI_WRAPPER, ACCOUNT["home"], LIB] + list(args),
                          capture_output=True, text=True, env=dict(os.environ, **env), timeout=30)


def status(relay, repo, **env):
    done = cli("status", "--relay", relay, "--repo", repo, **env)
    check(done.returncode == 0, "exit %d: %s" % (done.returncode, done.stderr))
    return json.loads(done.stdout), done.stdout + done.stderr


@case("status CLI: four fields and a reason for each state, never the grant or the token")
def _(home):
    repo = new_repo()
    with approved_relay() as relay:
        out, _text = status(relay.url, repo)
        check(out == {"enabled": True, "grant": False, "gh_login": None, "reason": "no-grant"}, "%r" % out)
        relay.answer = (401, {"error": "github token rejected"}, {})
        AS.grant_fetch(relay.url, token(), PROJECT)
        check(status(relay.url, repo)[0]["reason"] == "rejected", "the last fetch's reason")
        relay.answer = (200, good(), {})
        AS.grant_fetch(relay.url, token(), PROJECT)
        out, text = status(relay.url, repo)
        check(out == {"enabled": True, "grant": True, "gh_login": "octocat", "reason": "ok"}, "%r" % out)
        check(GRANT_BODY["laptop_grant"] not in text and token() not in text, "secret printed")
        out, _text = status(relay.url, repo, HMD_ACCOUNT_SYNC="0")
        check(out == {"enabled": False, "grant": True, "gh_login": "octocat", "reason": "switched-off"}, "%r" % out)
        other = new_repo()
        OPTIN.off(other)
        check(status(relay.url, other)[0]["reason"] == "repo-off", "repo off")
        out, _text = status("https://unapproved.example.test", repo)
        check(out == {"enabled": True, "grant": False, "gh_login": None, "reason": "untrusted-relay"}, "%r" % out)
        AS.deny(repo, fp("a"))
        write_bytes(stored(home, "denied-"), b"{")
        check(status(relay.url, repo)[0]["reason"] == "denylist-unreadable", "denylist")
    check(cli("status", "--relay", "https://x.example.test").returncode == 2, "--repo is required")


# ── 12. hmd_devices ──────────────────────────────────────────────────────────

@case("hmd_devices keeps the account fields, disbelieves ill-typed ones and prints a record's install_fp")
def _(home):
    repo = new_repo()
    gone = subprocess.Popen([sys.executable, "-c", "raise SystemExit(0)"])
    gone.wait()
    base = {"v": 1, "label": "Pixel", "gh_login": "octocat", "code": None, "bound_at": 100, "last_seen": 100, "caps": [], "push_fps": [], "pid": gone.pid}
    for ident, more in (("aaaaaaaa", {"via": "account", "install_fp": fp("a"), "gh_id": 7, "last_delivered_at": 500}),
                        ("bbbbbbbb", {"via": "qr"}),
                        ("cccccccc", {"via": "account", "install_fp": "bad\x1b[31m"}),
                        ("dddddddd", {"via": "account", "gh_id": True}),
                        ("eeeeeeee", {"via": "account", "last_delivered_at": "x"}),
                        ("ffffffff", {"via": "code", "install_fp": None, "gh_id": None, "last_delivered_at": None})):
        DEVICES.write_record(repo, dict(base, id=ident, **more))
    got = {r["id"]: r for r in DEVICES.records(repo)}
    check(sorted(got) == ["aaaaaaaa", "bbbbbbbb", "ffffffff"], "%r" % sorted(got))
    check((got["aaaaaaaa"]["install_fp"], got["aaaaaaaa"]["gh_id"], got["aaaaaaaa"]["last_delivered_at"]) == (fp("a"), 7, 500), "fields kept")
    check(AS.evictable(DEVICES.records(repo), 500 + 86401) == "aaaaaaaa", "evictable over records()")

    def install_fp(ident):
        return subprocess.run([sys.executable, "-B", os.path.join(REPO, "bin", "lib", "hmd_devices.py"), "install-fp", "--repo", repo, ident],
                              capture_output=True, text=True, timeout=30)

    done = install_fp("aaaaaaaa")  # a dead record: what `hmd app disconnect --device` needs when the client is gone
    check(done.returncode == 0 and done.stdout.strip() == fp("a"), "%d %r %r" % (done.returncode, done.stdout, done.stderr))
    for ident in ("bbbbbbbb", "99999999"):
        done = install_fp(ident)
        check(done.returncode == 1 and done.stdout == "", "%s: %d %r" % (ident, done.returncode, done.stdout))


# ── the run ──────────────────────────────────────────────────────────────────

@case("the gh token is never on disk, in the environment, printed, logged or handed to a process")
def _(home):
    spawned, real_popen = [], subprocess.Popen

    class Spy(real_popen):
        def __init__(self, args, *a, **kw):
            spawned.append(args)
            super().__init__(args, *a, **kw)

    output = io.StringIO()
    with approved_relay() as relay:
        subprocess.Popen = Spy
        try:
            with contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
                AS.grant_fetch(relay.url, token(), PROJECT)
                relay.answer = (401, {}, {})
                AS.grant_fetch(relay.url, token("z"), PROJECT)
        finally:
            subprocess.Popen = real_popen
        check(len(relay.seen) == 2, "the fetches did not reach the relay")
        check("FIXTURE-token-" not in "\n".join(relay.log), "token in the server's request log")
    held = []
    for where, _dirs, names in os.walk(TMP):  # everything every case before this one made, too
        for name in names:
            path = os.path.join(where, name)
            if os.path.isfile(path) and not os.path.islink(path):
                with contextlib.suppress(OSError):
                    if b"FIXTURE-token-" in read_bytes(path):
                        held.append(path)
    check(not held, "token on disk: %r" % held)
    check(not [k for k, v in os.environ.items() if "FIXTURE-token-" in v], "token in the environment")
    check("FIXTURE-token-" not in output.getvalue(), "token printed")
    check(not spawned, "a process was started: %r" % spawned)


passed = failed = 0
for name, fn in CASES:
    noise = io.StringIO()  # the library's expected warnings: shown only for a case that fails
    try:
        with contextlib.redirect_stderr(noise):
            fn(fresh_home())
    except Exception as exc:  # one failing case must not hide the others
        failed += 1
        where = traceback.extract_tb(exc.__traceback__)[-1]
        print("  FAIL %s: %s: %s (line %d)" % (name, type(exc).__name__, exc, where.lineno))
        for line in noise.getvalue().splitlines():
            print("         %s" % line)
    else:
        passed += 1
        print("  ok   %s" % name)
print("\n%d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
PY
