#!/usr/bin/env python3
"""test/lib/app_account_sync_cases.py -- the laptop client's half of GitHub auto-login (task L2 of
docs/superpowers/specs/2026-12-26-github-auto-login.md): the REAL bin/heimdall-relay-client against the fake relay
(test/lib/fake_relay_code.py), which the last case holds to relay/contract/account-sessions.json row by row.

Hermetic: each case has a sandbox of its own whose HOME is also the account database's home (pwd is patched in the case process
and in every child it starts, and a child refuses to run when the library would still resolve the home elsewhere), a relay on a
loopback port the sandbox approved, and obviously fake tokens. Nothing reads or writes the real ~/.heimdall, the live relay or the
real GitHub. Run: bash test/app-account-sync.test.sh
"""
import contextlib
import hashlib
import http.client
import io
import json
import os
import pwd
import shutil
import subprocess
import sys
import tempfile
import time
import types
import urllib.parse

HERE = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, HERE)
import fake_relay_code as F  # noqa: E402
import pair_code_harness as H  # noqa: E402

ACCOUNT_PATH = os.path.join(H.REPO, "bin", "lib", "hmd_account_sync.py")
APPROVAL_PATH = os.path.join(H.REPO, "bin", "lib", "hmd_relay_approval.py")
CONTRACT_PATH = os.path.join(H.REPO, "relay", "contract", "account-sessions.json")
E2E = H.load_module("hmd_relay_e2e", H.E2E_PATH)
DEVICES = H.load_module("hmd_devices", os.path.join(H.REPO, "bin", "lib", "hmd_devices.py"))
T = H.Tally()

GH_ID = 1
FP = F.b64url(hashlib.sha256(b"an install key").digest())
FAST = {"HMD_RELAY_CODE_RENEW_MIN_S": "0.2", "HMD_RELAY_CODE_RENEW_EVENT_MIN_S": "0.2", "HMD_RELAY_CODE_RENEW_MARGIN_S": "0.2"}
DEVNULL = subprocess.DEVNULL

# A child of this suite runs through this: the account database names the sandbox's home, so nothing it starts can read or write the
# operator's real ~/.heimdall. It refuses to go on when the library would still resolve the home elsewhere.
WRAPPER = ("import importlib.util, os, pwd, runpy, sys, types\n"
           "home, lib = sys.argv.pop(1), sys.argv.pop(1)\n"
           "pwd.getpwuid = lambda uid: types.SimpleNamespace(pw_dir=home)\n"
           "spec = importlib.util.spec_from_file_location('guard_account_sync', lib)\n"
           "guard = importlib.util.module_from_spec(spec)\n"
           "spec.loader.exec_module(guard)\n"
           "if guard.OPTIN.real_home() != os.path.join(home, '.heimdall'):\n"
           "    sys.exit('the account home did not move to the test sandbox: not running')\n"
           "sys.argv = sys.argv[1:]\n"
           "runpy.run_path(sys.argv[0], run_name='__main__')\n")


def wait_for(pred, timeout=20.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if pred():
            return True
        time.sleep(0.05)
    return bool(pred())


def event(proc, name, timeout=20.0, start=0):
    """The first `name` event after the first `start`, or None; a client that has exited is not waited for."""
    def found():
        return [e for e in proc.events()[start:] if e.get("event") == name]

    wait_for(lambda: bool(found()) or proc.rc is not None, timeout)
    if proc.rc is not None:
        time.sleep(0.2)  # what an exited child printed is still in the pipe
    hits = found()
    return hits[0] if hits else None


def read_json(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def contract():
    return read_json(CONTRACT_PATH)


def inbox_text(repo):
    try:
        with open(os.path.join(repo, ".heimdall", "ui", "inbox.jsonl"), encoding="utf-8") as f:
            return " ".join(json.loads(line)["text"] for line in f if line.strip())
    except OSError:
        return ""


def records(repo):
    return DEVICES.records(repo)


def init_repo(path):
    os.makedirs(path, exist_ok=True)
    for command in (["git", "init", "-q", "."], ["git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "fixture"]):
        subprocess.run(command, cwd=path, check=True, stdout=DEVNULL, stderr=DEVNULL)
    return path


class World:
    """One sandbox: the account database's home is its HOME, a fake relay the sandbox approved, and the clients started against it."""

    def __init__(self, tls=None):
        self.box = H.Sandbox()
        self.home = os.path.realpath(self.box.home)
        self.main_repo = os.path.realpath(self.box.repo)
        self.relay = F.FakeCodeRelay(ttl_s=120, gh_login="octocat", expect_token=H.TOKEN, gh_id=GH_ID, tls=tls).start()
        self.env = self.box.env(HOME=self.home, HEIMDALL_HOME=os.path.join(self.home, ".heimdall"))
        self.store = os.path.join(self.home, ".heimdall", "app", "account")
        self.procs = []
        done = subprocess.run([sys.executable, "-B", APPROVAL_PATH, "approve", "--relay", self.relay.url], env=self.env,
                              capture_output=True, text=True, timeout=30)
        if done.returncode != 0:
            raise RuntimeError("the sandbox could not approve the fake relay: %s" % done.stderr)

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        for proc in self.procs:
            proc.stop()
        self.relay.stop()
        self.box.close()
        return False

    def repo(self, name):
        return init_repo(os.path.join(os.path.realpath(self.box.root), name))

    def library(self):
        """bin/lib/hmd_account_sync.py in this process, the account database naming the sandbox's home (and nothing else)."""
        home = self.home
        pwd.getpwuid = lambda uid: types.SimpleNamespace(pw_dir=home)
        os.environ.update(HOME=home, HEIMDALL_HOME=self.env["HEIMDALL_HOME"])
        os.environ.pop("HMD_TEST_CANONICAL_HOME", None)
        lib = H.load_module("hmd_account_sync", ACCOUNT_PATH)
        if lib.OPTIN.real_home() != os.path.join(home, ".heimdall"):
            raise RuntimeError("the account home did not move to the sandbox")
        return lib

    def client(self, repo=None, account=True, no_confirm=True, code_only=True, token=H.TOKEN, env=None, extra=(), code=H.CODE):
        repo = repo or self.main_repo
        argv = [sys.executable, "-B", "-c", WRAPPER, self.home, ACCOUNT_PATH, H.CLIENT_PATH, "--relay", self.relay.url,
                "--repo", repo, "--ui-port", "1", "--code", code]
        argv += ["--no-confirm"] if no_confirm else []
        argv += ["--code-only"] if code_only else []
        argv += ["--account"] if account else []
        proc = H.Proc(argv + list(extra), dict(self.env, **(env or {})), cwd=repo)
        self.procs.append(proc)
        if token is not None:
            proc.send(token + "\n")
        return proc

    def marker(self, repo=None):
        return read_json(os.path.join(repo or self.main_repo, ".heimdall", "app", "registered-%s.json" % H.CODE))

    def session_ids(self):
        return [r["session_id"] for r in self.relay.registrations]


def claim_and_connect(world, sid, label="Pixel 9"):
    """A signed-in phone lists nothing: it claims `sid` and opens its socket. (phone, device, claim answer, socket answer)."""
    phone = world.relay.register_phone()
    device = H.Phone(E2E)
    _status, claim = phone.claim(sid, label)
    _status, socket_answer = phone.connect(sid, claim.get("pairing_code", ""), device.pub_b64url, label)
    return phone, device, claim, socket_answer


def refused(world, proc, seen, fields, reason, name):
    """A device_bound with `fields` on the client's newest session is refused with `reason`: the session revoked, nothing sealed or
    revealed, nothing paired. `seen`: how many code_window events the client has said so far."""
    if proc.count_events("device_bound"):
        T.check(False, name, "the client paired on an earlier bind")
        return
    wait_for(lambda: proc.count_events("code_window") >= seen or proc.rc is not None, 20)
    sid = (world.session_ids() or [None])[-1]
    if proc.rc is not None or sid is None:
        T.check(False, name, "no open window | %s" % proc.tail(300))
        return
    start, before = len(proc.events()), proc.count_events("code_rejected")
    world.relay.inject_device_bound(sid, H.Phone(E2E).pub_b64url, **fields)
    wait_for(lambda: proc.count_events("code_rejected") > before or proc.count_events("device_bound") or proc.rc is not None, 15)
    said = event(proc, "code_rejected", 1, start)
    revoked = wait_for(lambda: sid in world.relay.revokes, 10)
    sealed = [e.get("type") for e in world.relay.frames_of(sid)]
    T.check(bool(said) and said["reason"] == reason and revoked and not sealed and not proc.count_events("code_paired")
            and not proc.count_events("device_bound"), name, "said %r, revoked %r, frames %r | %s" % (said, revoked, sealed, proc.tail(300)))


# ── the account path ─────────────────────────────────────────────────────────

def case_account_listing_claim_and_leave():
    with World() as w:
        lib = w.library()
        c = w.client()
        window = event(c, "code_window")
        T.check(bool(window) and window["code"] == H.CODE and window["gh_login"] == "octocat",
                "with --account the laptop's grant opens the window: code_window", c.tail())
        grants, regs = w.relay.grant_requests, w.relay.registrations
        wire = contract()
        T.check(len(grants) == 1 and grants[0]["token_ok"] and grants[0]["keys"] == sorted(wire["laptop_grant"]["request"]),
                "the token goes once, to the grant route, as the contract asks", repr(grants))
        reg = regs[0] if regs else {}
        roster = reg.get("roster") or {}
        ask = wire["session_code_register"]["request_grant"]
        T.check(len(regs) == 1 and reg.get("keys") == sorted(ask) and sorted(roster) == sorted(ask["roster"]) and not reg.get("token_len"),
                "the registration carries the grant and a roster, never the token", repr(reg))
        T.check(roster.get("slot") == lib.slot(w.main_repo) and roster.get("deny_installs") == [],
                "the roster names this checkout's slot and the repo's (empty) denylist", repr(roster))
        T.check(w.marker() == {"code": H.CODE, "exp": window and window["exp"], "pid": c.pid, "account": True},
                "the registered marker says account: true", repr(w.marker()))
        phone = w.relay.register_phone()
        status, listing = phone.list()
        seen = [(s["session_id"], s["state"]) for s in listing.get("sessions", [])]
        sid = reg.get("session_id", "")
        T.check(status == 200 and seen == [(sid, "open")], "a phone of the same GitHub account sees the session: open", repr((status, listing)))
        status, claim = phone.claim(sid, "Pixel 9")
        device = H.Phone(E2E)
        ws_status, ws = phone.connect(sid, claim.get("pairing_code", ""), device.pub_b64url, "Pixel 9")
        paired, bound = event(c, "code_paired"), event(c, "device_bound", 10)
        T.check(status == 200 and ws_status == 200 and bool(paired) and bool(bound) and paired["device_label"] == "Pixel 9"
                and paired["gh_login"] == "octocat" and not c.count_events("approve_request"),
                "claiming it binds with nothing typed or compared: code_paired and device_bound", c.tail())
        wait_for(lambda: w.relay.frames_of(sid, "state") or c.rc is not None, 20)
        reveal = (w.relay.frames_of(sid, "key_reveal") or [{}])[0].get("payload") or {}
        hmd_pub = H.b64_any(reveal["hmd_pubkey"]) if reveal else b""
        T.check(bool(reveal) and H.commit_ref(hmd_pub, H.b64_any(reveal["nonce"])) == claim.get("hmd_commit"),
                "hmd reveals the key it committed to before the phone claimed", repr(reveal))
        frames = w.relay.frames_of(sid, "state")
        opened = device.open_hmd_frame(hmd_pub, sid, frames[0]) if frames and hmd_pub else None
        haid = (((opened or {}).get("state") or {}).get("identity") or {}).get("haid") or ""
        ref = F.b64url(hashlib.sha256(b"hmd-roster-v1\x00" + haid.encode() + b"|" + os.path.basename(w.main_repo).encode()).digest())
        T.check(opened is not None and roster.get("repo_ref") == ref,
                "the sealed state opens with the phone's key, and its haid gives the roster's repo_ref", repr((haid, roster)))
        rec = (records(w.main_repo) or [{}])[0]
        T.check(len(records(w.main_repo)) == 1 and rec.get("via") == "account" and rec.get("install_fp") == phone.install_fp
                and rec.get("gh_id") == GH_ID, "the device record says account and keeps the install and the GitHub id", repr(rec))
        T.check(wait_for(lambda: isinstance((records(w.main_repo) or [{}])[0].get("last_delivered_at"), int), 10),
                "...and last_delivered_at once a frame was answered delivered", repr(records(w.main_repo)))
        notice = inbox_text(w.main_repo)
        T.check("signed in as @octocat, no code" in notice and "session code" not in notice and "add-device" not in notice,
                "the Claude session is told: signed in as @octocat, no code", repr(notice))
        mark = read_json(os.path.join(w.main_repo, ".heimdall", "app", "paired-%s.json" % H.CODE))
        T.check(mark.get("via") == "code" and mark.get("pid") == c.pid, "the statusline's paired marker is kept", repr(mark))
        token = H.TOKEN.encode()
        T.check(H.TOKEN not in H.argv_of(c.pid) and not H.files_containing(w.box.root, token) and token not in c.out() + c.err(),
                "the token is on no argv, in no file and in no output")
        grant_files = [n for n in (os.listdir(w.store) if os.path.isdir(w.store) else []) if n.startswith("grant-") and n.endswith(".json")]
        held = read_json(os.path.join(w.store, grant_files[0])) if grant_files else {}
        T.check(len(grant_files) == 1 and held.get("token_sha256") == hashlib.sha256(token).hexdigest(),
                "the grant is kept in the sandbox's account store, beside the token's hash", repr(grant_files))
        status, _left = phone.leave(sid, ws.get("device_token", ""))
        rc = c.wait_exit(20)
        ended = event(c, "session_ended", 1)
        T.check(status == 200 and bool(ended) and ended["reason"] == "device_left" and rc == 0 and not records(w.main_repo),
                "leave ends it: session_ended device_left, exit 0, the record gone", repr((status, rc)) + c.tail())


def case_the_token_leaves_once_across_repos():
    with World() as w:
        first = w.client()
        event(first, "code_window")
        second = w.client(repo=w.repo("other"), code="FGHJK")  # each repo has a code of its own
        window = event(second, "code_window")
        regs = w.relay.registrations
        slots = [(r.get("roster") or {}).get("slot") for r in regs]
        T.check(bool(window) and len(w.relay.grant_requests) == 1 and len(regs) == 2 and len(set(slots)) == 2 and None not in slots
                and not any(r["token_len"] for r in regs),
                "a second repo uses the grant already held: the token left the laptop once", repr((w.relay.grant_requests, slots)) + second.tail())


def case_a_listed_session_has_no_deadline():
    with World() as w:
        w.relay.account_exp_in_s = 2
        c = w.client(env=dict(FAST, HMD_RELAY_CODE_WINDOW_S="1"))
        event(c, "code_window")
        if c.rc is None:
            time.sleep(3.5)  # past the window's lifetime and the registration's lapse, where today's code renews or closes
        T.check(len(w.relay.registrations) == 1 and c.rc is None,
                "a listed session is neither renewed on a schedule nor closed by the window deadline", c.tail())
        if len(w.relay.registrations) == 1 and c.rc is None:
            w.relay.end_session(w.relay.registrations[0]["session_id"])
            wait_for(lambda: len(w.relay.registrations) >= 2 or c.rc is not None, 15)
        regs = w.relay.registrations
        T.check(len(regs) == 2 and regs[1]["account"] and regs[1]["roster"]["slot"] == regs[0]["roster"]["slot"]
                and len(w.relay.grant_requests) == 1 and c.rc is None,
                "the relay ending it while unbound opens a new session and lists it again, with the grant alone", repr(regs) + c.tail())


def case_a_full_roster_keeps_todays_window():
    with World() as w:
        w.relay.roster_full = True
        c = w.client(env=dict(FAST, HMD_RELAY_CODE_WINDOW_S="1"))
        window = event(c, "code_window")
        T.check(bool(window) and w.marker().get("account") is False, "a full roster registers the code and says account: false",
                repr(w.marker()) + c.tail())
        if window:
            time.sleep(1.5)
            w.relay.end_session(w.session_ids()[0])
        rc = c.wait_exit(15)
        T.check(bool(window) and rc is not None and c.count_events("session_ended") == 1 and len(w.relay.registrations) == 1,
                "...and the window's lifetime still applies to it", repr(rc) + c.tail())


def case_only_identity_checked_binds_in_an_account_window():
    with World() as w:
        lib = w.library()
        c = w.client(env=FAST)
        ok = dict(via="account", gh_id=GH_ID, install_fp=FP)
        refusals = (
            ("a QR bind", dict(ok, via="qr"), "unverified-bind"),
            ("a bind with no via", dict(ok, via=None), "unverified-bind"),
            ("a bind with an unknown via", dict(ok, via="nfc"), "unverified-bind"),
            ("an account claim with another GitHub id", dict(ok, gh_id=999), "identity-mismatch"),
            ("an account claim with no GitHub id", dict(ok, gh_id=None), "identity-mismatch"),
            ("an account claim whose GitHub id is true", dict(ok, gh_id=True), "identity-mismatch"),
            ("an account claim with no install", dict(ok, install_fp=None), "unverified-bind"),
            ("an account claim with a malformed install", dict(ok, install_fp="nope"), "unverified-bind"),
            ("a typed-code claim with no install", dict(ok, via="code", install_fp=None), "unverified-bind"),
            ("a code claim with another GitHub id", dict(ok, via="code", gh_id=999), "identity-mismatch"),
            ("a code claim with no GitHub id, from a relay that told us ours", dict(ok, via="code", gh_id=None), "identity-mismatch"),
        )
        seen = 0
        for label, fields, reason in refusals:
            seen += 1
            refused(w, c, seen, fields, reason, "%s is refused (%s): revoked, nothing sealed or revealed" % (label, reason))
        if not c.count_events("device_bound") and c.rc is None:
            lib.deny(w.main_repo, FP)
        for label, fields in (("an account claim from a denied install", ok), ("a code claim from a denied install", dict(ok, via="code"))):
            seen += 1
            refused(w, c, seen, fields, "device-denied", "%s is refused: revoked, nothing sealed or revealed" % label)
        wait_for(lambda: c.count_events("code_window") > seen or c.rc is not None, 20)
        last = (w.relay.registrations or [{}])[-1]
        T.check((last.get("roster") or {}).get("deny_installs") == [FP], "the denylist goes to the relay with the roster", repr(last))
        other = F.b64url(hashlib.sha256(b"another install key").digest())
        if last and c.rc is None and not c.count_events("device_bound"):
            w.relay.inject_device_bound(last["session_id"], H.Phone(E2E).pub_b64url, via="code", gh_id=GH_ID, install_fp=other)
        rec = ([] if not event(c, "device_bound", 15) else records(w.main_repo) or [{}])
        T.check(bool(rec) and rec[0].get("via") == "code" and rec[0].get("gh_id") == GH_ID and rec[0].get("install_fp") == other,
                "a code claim of this GitHub account still pairs, and says who and which install", repr(rec) + c.tail())


def case_code_only_without_account_refuses_the_same_binds():
    with World() as w:
        c = w.client(account=False, env=FAST)
        window = event(c, "code_window")
        T.check(bool(window) and w.marker() == {"code": H.CODE, "exp": window and window["exp"], "pid": c.pid}
                and not w.relay.grant_requests, "without --account: today's registration, today's marker, no grant", repr(w.marker()))
        refusals = (
            ("a QR bind", dict(via="qr"), "unverified-bind"),
            ("a bind with no via", dict(via=None), "unverified-bind"),
            ("an account claim on a session never listed", dict(via="account", gh_id=GH_ID, install_fp=FP), "unverified-bind"),
            ("a code claim by another login", dict(via="code", gh_login="mallory"), "identity-mismatch"),
        )
        seen = 0
        for label, fields, reason in refusals:
            seen += 1
            refused(w, c, seen, fields, reason, "%s is refused in a headless window (%s)" % (label, reason))
        wait_for(lambda: c.count_events("code_window") > seen or c.rc is not None, 20)
        if c.rc is None and not c.count_events("device_bound"):
            w.relay.inject_device_bound(w.session_ids()[-1], H.Phone(E2E).pub_b64url, via="code", gh_login="OctoCat")
        T.check(bool(event(c, "code_paired", 15)), "an older relay's code claim with no GitHub id still pairs by login", c.tail())


def case_confirm_and_qr_paths_are_unchanged():
    with World() as w:
        c = w.client(account=False, no_confirm=False, env=FAST)
        event(c, "code_window")
        refused(w, c, 1, dict(via="qr"), "unverified-bind", "a QR bind on a headless --confirm window is refused")
        wait_for(lambda: c.count_events("code_window") >= 2 or c.rc is not None, 20)
        device = H.Phone(E2E)
        sid = (w.session_ids() or [""])[-1]
        if sid and c.rc is None and not c.count_events("device_bound"):
            w.relay.inject_device_bound(sid, device.pub_b64url, via="code", gh_id=GH_ID)
        ask = event(c, "approve_request", 15)
        wait_for(lambda: w.relay.frames_of(sid, "key_reveal"), 10)
        reveal = (w.relay.frames_of(sid, "key_reveal") or [{}])[0].get("payload") or {}
        sas = H.sas_ref(sid, H.b64_any(reveal["hmd_pubkey"]), device.pub) if reveal else ""
        T.check(bool(ask) and ask["sas"] == sas, "--confirm still asks the laptop to compare the number", repr(ask) + c.tail())
        c.send("approve\n")
        T.check(bool(event(c, "code_paired", 15)), "...and pairs on approve", c.tail())
        qr = w.client(repo=w.repo("qr"), account=False, code_only=False, env=FAST)
        event(qr, "code_window")
        sid = (w.session_ids() or [""])[-1]
        if sid and qr.rc is None:
            w.relay.inject_device_bound(sid, H.Phone(E2E).pub_b64url, via="qr")
        T.check(bool(event(qr, "device_bound", 15)) and not qr.count_events("code_rejected")
                and (records(os.path.join(os.path.realpath(w.box.root), "qr")) or [{}])[0].get("via") == "qr",
                "a QR bind on a client whose QR is shown still pairs as before", qr.tail())


# ── falling back ─────────────────────────────────────────────────────────────

def _account_form(answer):
    """A code_status knob that answers only the grant registration."""
    return lambda registration: answer if registration["account"] else None


def _held_grant(w):
    """A grant the laptop already holds for this token."""
    w.library().grant_save(w.relay.url, {"laptop_grant": "FIXTUREheldGrant", "gh_id": GH_ID, "gh_login": "octocat",
                                         "exp": int(time.time()) + 3600, "token_sha256": hashlib.sha256(H.TOKEN.encode()).hexdigest()},
                           w.main_repo)


def _old_relay_with_a_grant(w):
    _held_grant(w)
    w.relay.account_mode = "old"


def _fallback_case(slug, what, setup, reason):
    def case():
        with World() as w:
            setup(w)
            c = w.client()
            window = event(c, "code_window")
            said = event(c, "account_unavailable", 1)
            token_form = [r for r in w.relay.registrations if not r["account"]]
            T.check(bool(window) and bool(said) and said["reason"] == reason and len(token_form) == 1 and token_form[0]["token_ok"]
                    and w.marker().get("account") is False and c.rc is None,
                    "%s: account_unavailable %s, then today's one registration" % (what, reason),
                    "said %r, registrations %r | %s" % (said, [r["keys"] for r in w.relay.registrations], c.tail(400)))

    case.__name__ = "case_fallback_" + slug
    return case


FALLBACKS = (
    _fallback_case("old_relay", "a relay that predates account sync", lambda w: setattr(w.relay, "account_mode", "old"), "unsupported"),
    _fallback_case("old_relay_held_grant", "an old relay, with a grant still held", _old_relay_with_a_grant, "unsupported"),
    _fallback_case("kill_switch", "the relay's kill switch", lambda w: setattr(w.relay, "account_mode", "disabled"), "disabled"),
    _fallback_case("github_down", "GitHub down", lambda w: setattr(w.relay, "github_down", True), "unavailable"),
    _fallback_case("throttled", "a throttled grant request", lambda w: w.relay.throttled.add("grant"), "rate-limited"),
    _fallback_case("token_rejected", "a token turned down for the grant",
                   lambda w: setattr(w.relay, "grant_status", lambda record: (401, {"error": "github token rejected"})), "rejected"),
    _fallback_case("invalid_roster", "a roster the relay turns down",
                   lambda w: setattr(w.relay, "code_status", _account_form((400, {"error": "invalid roster"}))), "rejected"),
    _fallback_case("code_route_off", "account sync switched off at the registration",
                   lambda w: setattr(w.relay, "code_status", _account_form((503, {"error": "account sync disabled"}))), "disabled"),
    _fallback_case("revocation_unreadable", "a relay that cannot read its revocation state",
                   lambda w: setattr(w.relay, "code_status", _account_form((503, {"error": "account sync unavailable"}))), "unavailable"),
    _fallback_case("other_identity", "an answer naming another GitHub id",
                   lambda w: setattr(w.relay, "code_status", _account_form(
                       (200, {"code": H.CODE, "gh_login": "octocat", "gh_id": 999, "exp": int(time.time()) + 600, "account": True}))),
                   "unavailable"),
)


def case_switched_off_here_asks_for_no_grant():
    with World() as w:
        c = w.client(env={"HMD_ACCOUNT_SYNC": "0"})
        window = event(c, "code_window")
        said = event(c, "account_unavailable", 1)
        T.check(bool(window) and bool(said) and said["reason"] == "disabled" and not w.relay.grant_requests
                and [r["account"] for r in w.relay.registrations] == [False],
                "HMD_ACCOUNT_SYNC=0: no grant request, no roster, today's registration", c.tail())


def _no_typed_code(w, c, name):
    """The client gave no typed code because a removed phone could use one: the event says why, nothing was registered, exit 4."""
    said = event(c, "code_unavailable")
    rc = c.wait_exit(20)
    T.check(bool(said) and said.get("reason") == "denied-devices" and "disconnect --device" in said.get("detail", "")
            and not w.relay.registrations and rc == 4 and not w.marker(), name,
            "said %r, rc %r, registrations %r | %s" % (said, rc, [r["keys"] for r in w.relay.registrations], c.tail(400)))


def case_an_unreadable_denylist_registers_no_code():
    with World() as w:
        lib = w.library()
        lib.deny(w.main_repo, FP)
        with open(os.path.join(w.store, lib._denied_name(lib.OPTIN.canonical_dir(w.main_repo))), "w", encoding="utf-8") as f:
            f.write("not json")
        c = w.client()
        said = event(c, "account_unavailable")
        T.check(bool(said) and said["reason"] == "denylist-unreadable" and not w.relay.grant_requests,
                "no roster goes out without the denylist, and no grant is asked for", c.tail())
        _no_typed_code(w, c, "...and no typed code is registered while it cannot be read")


def case_removed_phones_and_no_grant_path_register_no_typed_code():
    for what, setup, reason in (
            ("the kill switch", lambda w: setattr(w.relay, "account_mode", "disabled"), "disabled"),
            ("an old relay", lambda w: setattr(w.relay, "account_mode", "old"), "unsupported")):
        with World() as w:
            w.library().deny(w.main_repo, FP)
            setup(w)
            c = w.client()
            _no_typed_code(w, c, "a removed phone and no account registration (%s): no typed code, and why, exit 4" % what)
            T.check((event(c, "account_unavailable", 1) or {}).get("reason") == reason, "...after account_unavailable %s" % reason, c.tail())


def case_removed_phones_without_account_keep_the_qr_and_confirm_is_unchanged():
    with World() as w:
        w.library().deny(w.main_repo, FP)
        c = w.client(account=False, code_only=False)
        said = event(c, "code_unavailable")
        T.check(bool(said) and said.get("reason") == "denied-devices" and "disconnect --device" in said.get("detail", "")
                and bool(event(c, "pair_init", 1)) and not w.relay.registrations and c.rc is None,
                "no --account and a removed phone: no typed code, and the QR session stays", c.tail())
    with World() as w:
        w.library().deny(w.main_repo, FP)
        c = w.client(account=False, no_confirm=False, code_only=False)
        window = event(c, "code_window")
        T.check(bool(window) and [r["token_ok"] for r in w.relay.registrations] == [True],
                "--confirm: a person answers every claim, so the code is offered as today", c.tail())


def case_a_phone_removed_while_a_window_is_open_ends_the_code_only():
    with World() as w:
        lib = w.library()
        w.relay.ttl_s = 3  # the registration lapses at once, so the next renewal is due inside this case
        c = w.client(account=False, code_only=False, env=FAST)
        window = event(c, "code_window")
        lib.deny(w.main_repo, FP)
        said = event(c, "code_unavailable")
        first = (w.session_ids() or [None])[0]
        T.check(bool(window) and bool(said) and said.get("reason") == "denied-devices" and first not in w.relay.revokes
                and len(w.relay.registrations) == 1,
                "a phone removed while a window is open: no further typed code, and the QR session it was on is left standing",
                "said %r, revokes %r, registrations %d | %s" % (said, w.relay.revokes, len(w.relay.registrations), c.tail(400)))


def case_a_code_claim_with_no_install_is_refused_while_a_phone_is_removed():
    """A claim by the typed code that names no install cannot be told from the removed phone: refused whatever registration it came from, QR and --confirm aside."""
    for label, shape in (("a headless window", dict()), ("connect's own client", dict(code_only=False))):
        with World() as w:
            lib = w.library()
            c = w.client(account=False, env=FAST, **shape)
            window = event(c, "code_window")
            lib.deny(w.main_repo, FP)  # the removal lands after the code was registered: only the check at the bind is left
            refused(w, c, 1, dict(via="code", gh_login="octocat"), "device-denied",
                    "%s, a phone removed since it registered: a code claim that names no install is refused, revoked, nothing sealed" % label)
    with World() as w:
        w.library().deny(w.main_repo, FP)
        c = w.client(account=False, no_confirm=False, code_only=False, env=FAST)
        window = event(c, "code_window")
        sid = (w.session_ids() or [None])[-1]
        if window and sid:
            w.relay.inject_device_bound(sid, H.Phone(E2E).pub_b64url, via="code", gh_login="octocat")
        asked = event(c, "approve_request", 15)
        T.check(bool(window) and bool(asked) and not c.count_events("code_rejected"),
                "--confirm with a removed phone: a code claim that names no install is still asked about, not refused", c.tail())


def case_a_removal_no_list_could_record_offers_only_the_qr():
    """`disconnect --device` on a phone that named no install records a mark only: with an empty denylist, no roster and no typed code go out."""
    with World() as w:
        lib = w.library()
        lib.block(w.main_repo, "unnamed")
        T.check(lib.denied(w.main_repo) == [], "...the denylist stays empty")
        c = w.client()
        said = event(c, "account_unavailable")
        T.check(bool(said) and said["reason"] == "denylist-unreadable" and not w.relay.grant_requests,
                "a marked repo: no roster goes out and no grant is asked for", c.tail())
        _no_typed_code(w, c, "...and no typed code is registered for it")
    with World() as w:
        w.library().block(w.main_repo, "unnamed")
        c = w.client(account=False, code_only=False)
        said = event(c, "code_unavailable")
        T.check(bool(said) and said.get("reason") == "denied-devices" and bool(event(c, "pair_init", 1)) and not w.relay.registrations
                and c.rc is None, "...and a client with a terminal keeps its QR", c.tail())


def case_an_unlisted_session_binds_a_code_claim_by_login():
    with World() as w:
        w.relay.roster_full = True
        c = w.client(env=FAST)
        refused(w, c, 1, dict(via="code", gh_login="mallory"), "identity-mismatch",
                "an unlisted session: a code claim of another login is refused (no GitHub id goes with it): revoked, nothing sealed")
        wait_for(lambda: c.count_events("code_window") >= 2 or c.rc is not None, 20)
        sid = (w.session_ids() or [None])[-1]
        if sid and c.rc is None and not c.count_events("device_bound"):
            w.relay.inject_device_bound(sid, H.Phone(E2E).pub_b64url, via="code", gh_login="octocat")
        rec = records(w.main_repo) if event(c, "device_bound", 15) else []
        T.check(bool(rec) and rec[0].get("via") == "code" and "gh_id" not in rec[0] and "install_fp" not in rec[0],
                "...and a code claim of this login, which carries no GitHub id and no install, pairs", repr(rec) + c.tail())


def case_a_listed_session_retries_when_the_relay_cannot_read_revocation():
    with World() as w:
        c = w.client(env=dict(FAST, HMD_RELAY_CODE_RENEW_RETRY_S="0.3"))
        event(c, "code_window")
        failed = []

        def once(registration):
            if registration["account"] and not failed:
                failed.append(True)
                return 503, {"error": "account sync unavailable"}
            return None

        w.relay.code_status = once
        if w.session_ids():
            w.relay.end_session(w.session_ids()[0])
        wait_for(lambda: c.count_events("code_window") >= 2 or c.rc is not None, 20)
        regs = w.relay.registrations
        T.check(c.count_events("code_window") >= 2 and c.rc is None and len(regs) == 3 and all(r["account"] for r in regs)
                and len(w.relay.grant_requests) == 1,
                "a 503 on the renewal of a listed session is tried again with the grant, not ended", c.tail())


def case_a_refused_grant_is_deleted_and_fetched_once():
    with World() as w:
        first = w.client()
        event(first, "code_window")
        w.relay.grants.clear()  # the relay no longer honours what it issued (identity revoked, then signed in again)
        second = w.client(repo=w.repo("second"), code="FGHJK")
        window = event(second, "code_window")
        regs = w.relay.registrations[1:]
        T.check(bool(window) and len(w.relay.grant_requests) == 2 and [r["account"] for r in regs] == [True, True]
                and not second.count_events("account_unavailable"),
                "a grant the relay calls invalid is deleted, fetched once more and used", repr(w.relay.grant_requests) + second.tail())
        w.relay.code_status = _account_form((401, {"error": "laptop grant invalid"}))
        third = w.client(repo=w.repo("third"), code="MNPQR")
        window = event(third, "code_window")
        said = event(third, "account_unavailable", 1)
        regs = w.relay.registrations[3:]
        T.check(bool(window) and bool(said) and said["reason"] == "rejected" and [r["account"] for r in regs] == [True, True, False]
                and len(w.relay.grant_requests) == 3, "...and once only: a second refusal falls back", repr(regs) + third.tail())


def case_no_grant_left_exits_for_a_new_token():
    with World() as w:
        c = w.client(env=FAST)
        window = event(c, "code_window")
        w.relay.grants.clear()
        if window:
            w.relay.end_session(w.session_ids()[0])
        rc = c.wait_exit(20)
        said = event(c, "code_unavailable", 1)
        T.check(rc == 4 and bool(said) and said["reason"] == "no-grant" and len(w.relay.grant_requests) == 1
                and all(r["account"] for r in w.relay.registrations),
                "with the token gone and no valid grant left, the client exits 4 for a new one", repr((rc, said)) + c.tail())


def case_resume_keeps_the_account_device():
    with World() as w:
        c = w.client()
        event(c, "code_window")
        phone = None
        if c.rc is None:
            phone, _device, _claim, _ws = claim_and_connect(w, w.session_ids()[0])
        event(c, "device_bound")
        wait_for(lambda: isinstance((records(w.main_repo) or [{}])[0].get("last_delivered_at"), int), 10)
        before = (records(w.main_repo) or [{}])[0]
        c.p.kill()
        c.wait_exit(10)
        again = w.client(extra=["--resume"])
        resumed = event(again, "session_resumed")
        after = (records(w.main_repo) or [{}])[0]
        kept = all(after.get(k) == before.get(k) for k in ("id", "via", "install_fp", "gh_id"))
        T.check(bool(resumed) and before.get("via") == "account" and before.get("install_fp") == (phone and phone.install_fp) and kept
                and isinstance(after.get("last_delivered_at"), int) and after.get("last_delivered_at") >= before.get("last_delivered_at", 0),
                "a resumed client keeps the device's account record", repr((before, after)) + again.tail())


# ── TLS ──────────────────────────────────────────────────────────────────────

def case_only_this_systems_certificates_are_trusted():
    tls = tempfile.mkdtemp(prefix="account-tls.")
    cert, key = os.path.join(tls, "cert.pem"), os.path.join(tls, "key.pem")
    conf = os.path.join(tls, "cert.cnf")
    with open(conf, "w", encoding="utf-8") as f:
        f.write("[req]\ndistinguished_name = dn\nx509_extensions = ext\nprompt = no\n[dn]\nCN = 127.0.0.1\n"
                "[ext]\nsubjectAltName = IP:127.0.0.1\nbasicConstraints = critical,CA:TRUE\n")
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-config", conf, "-keyout", key,
                    "-out", cert], check=True, stdout=DEVNULL, stderr=DEVNULL)
    try:
        with World(tls=(cert, key)) as w:
            keylog = os.path.join(tls, "keys.log")
            c = w.client(account=False, env={"SSL_CERT_FILE": cert, "SSL_CERT_DIR": tls, "SSLKEYLOGFILE": keylog})
            rc = c.wait_exit(20)
            said = event(c, "error", 1) or {}
            T.check(rc == 12 and not w.relay.requests and not os.path.exists(keylog) and "SSL_CERT_FILE" in said.get("detail", ""),
                    "a CA the environment names is not trusted, no key log is written, nothing is sent", repr((rc, w.relay.requests)) + c.tail())
            w.library()  # this process's account database names the sandbox too, before the client is loaded here
            client = H.load_module("relay_client_tls", H.CLIENT_PATH)
            status = None
            if getattr(client, "ACCOUNT", None) is not None:
                client.ACCOUNT.CA_FILES = (cert,)  # the system's own bundle, standing in for one that vouches for the relay
                with contextlib.redirect_stdout(io.StringIO()):
                    conn = client._connect(urllib.parse.urlsplit(w.relay.url), timeout=10)
                    try:
                        conn.request("POST", "/pair/init", body=b"", headers={"Content-Length": "0"})
                        status = conn.getresponse().status
                    finally:
                        conn.close()
            T.check(status == 200, "a relay whose certificate the system's bundle vouches for still works", repr(status))
    finally:
        shutil.rmtree(tls, ignore_errors=True)


# ── the fake relay is the contract ───────────────────────────────────────────

def _http(relay, method, path, body=None, bearer=None):
    conn = http.client.HTTPConnection("127.0.0.1", relay.port, timeout=15)
    try:
        headers = {"Authorization": "Bearer %s" % bearer} if bearer else {}
        conn.request(method, path, body=None if body is None else json.dumps(body), headers=headers)
        resp = conn.getresponse()
        return resp.status, json.loads(resp.read().decode("utf-8"))
    finally:
        conn.close()


def _matches(row, status, body):
    """True when `body` is the answer of the contract's row: an error exactly, a success by its fields, their types and its flags."""
    want = row["body"]
    if status != row["status"]:
        return False
    if "error" in want:
        return body == want
    if sorted(body) != sorted(want) or any(type(body[k]) is not type(want[k]) for k in want):
        return False
    return not isinstance(want.get("account"), bool) or body["account"] is want["account"]


def case_fake_relay_answers_the_contract():
    wire = contract()
    T.check(all(getattr(F, n) == wire["constants"][n] for n in ("LAPTOP_GRANT_TTL_S", "POP_SKEW_S", "POLL_AFTER_S",
                                                                  "CLAIM_RESERVATION_S", "ROSTER_MAX_ENTRIES", "DENY_INSTALLS_MAX")),
            "the fake relay's numbers are the contract's")
    vec = wire["derivations"]
    T.check(F.LIST_POP % vec["list_pop_message"]["vector"]["ts"] == vec["list_pop_message"]["vector"]["out"]
            and F.CLAIM_POP % (vec["claim_pop_message"]["vector"]["session_id"], vec["claim_pop_message"]["vector"]["ts"])
            == vec["claim_pop_message"]["vector"]["out"]
            and F.b64url(hashlib.sha256(bytes.fromhex(vec["install_fp"]["vector"]["raw_hex"])).digest()) == vec["install_fp"]["vector"]["out"],
            "the proof-of-possession messages and install_fp are the contract's derivations")
    secret = bytes.fromhex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")
    public = bytes.fromhex("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")
    signature = bytes.fromhex("e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46b"
                              "d25bf5f0595bbe24655141438e7a100b")
    T.check(F.ed25519_public(secret) == public and F.ed25519_sign(secret, b"") == signature and F.ed25519_verify(public, b"", signature)
            and not F.ed25519_verify(public, b"x", signature), "its Ed25519 is RFC 8032's (test 1)")
    relay = F.FakeCodeRelay(ttl_s=60, gh_login="octocat", expect_token=H.TOKEN).start()
    try:
        seen = {name: [] for name in ("errors_common", "laptop_grant", "session_code_register", "account_list", "account_claim", "session_leave")}

        def note(section, answer):
            seen[section].append(answer)
            return answer

        def grant(token=H.TOKEN, laptop_id="A" * 22):
            return _http(relay, "POST", "/identity/github/laptop", {"gh_token": token, "laptop_id": laptop_id})

        def pair_init():
            return _http(relay, "POST", "/pair/init")[1]

        def register(sess, **fields):
            body = dict({"code": "ABCDE", "hmd_commit": "A" * 43}, **fields)
            return _http(relay, "POST", "/session/%s/code" % sess["session_id"], body, sess["relay_session_token"])

        granted = note("laptop_grant", grant())[1]
        note("laptop_grant", grant(laptop_id="x"))
        note("laptop_grant", grant(token=""))
        note("laptop_grant", grant(token="some-other-token"))
        relay.throttled.add("grant")
        note("laptop_grant", grant())
        relay.throttled.clear()
        relay.github_down = True
        note("laptop_grant", grant())
        relay.github_down = False
        slot, ref = F.b64url(hashlib.sha256(b"slot").digest()), F.b64url(hashlib.sha256(b"ref").digest())
        roster = {"slot": slot, "repo_ref": ref, "deny_installs": []}
        note("session_code_register", register(pair_init(), gh_token=H.TOKEN))
        listed = pair_init()
        opened = note("session_code_register", register(listed, laptop_grant=granted.get("laptop_grant"), roster=roster))
        relay.roster_full = True
        full = pair_init()
        unlisted = note("session_code_register", register(full, code="FGHJK", laptop_grant=granted.get("laptop_grant"), roster=roster))
        relay.roster_full = False
        T.check(opened[1].get("exp") == granted.get("exp") and unlisted[1].get("exp") == full.get("exp") and unlisted[1].get("account") is False,
                "a listed registration's exp is the grant's, an unlisted one's the pairing window's", repr((opened[1], unlisted[1])))
        mixed = note("session_code_register", register(pair_init(), gh_token=H.TOKEN, roster=roster))
        T.check(mixed == (400, {"error": "invalid roster"}), "a token sent with a roster is an invalid roster", repr(mixed))
        note("session_code_register", register(pair_init()))
        note("session_code_register", register(pair_init(), laptop_grant=granted.get("laptop_grant"), roster={"slot": slot}))
        note("session_code_register", register(pair_init(), laptop_grant="no-such-grant", roster=roster))
        note("session_code_register", register(pair_init(), laptop_grant=granted.get("laptop_grant"), roster=dict(roster, slot=ref)))
        ended = pair_init()
        relay.end_session(ended["session_id"])
        note("session_code_register", register(ended, laptop_grant=granted.get("laptop_grant"), roster=roster))
        sid = listed["session_id"]
        phone, rival = relay.register_phone(), relay.register_phone()
        listing = note("account_list", phone.list())[1]
        entry = (listing.get("sessions") or [{}])[0]
        want = wire["account_list"]["responses"][0]["body"]["sessions"][0]
        T.check(sorted(entry) == sorted(want) and entry.get("session_id") == sid and entry.get("state") == "open"
                and entry.get("offline_since") is None, "a listed session carries the contract's fields", repr(entry))
        note("account_list", phone.post("/account/sessions", {"ts": 1}))
        unknown = F.AccountPhone(relay, 1, "octocat")  # a pass the relay never issued
        note("account_list", unknown.list())
        note("account_list", phone.list(ts=int(time.time()) - 120))
        note("account_list", phone.post("/account/sessions", {"gh_assertion": phone.assertion, "ts": int(time.time()), "sig": "AAAA"}))
        phone.revoked = True
        note("account_list", phone.list())
        note("account_claim", phone.claim(sid))
        phone.revoked = False
        relay.throttled.add("list")
        note("account_list", phone.list())
        relay.throttled.clear()
        note("account_claim", phone.post("/account/claim", {"gh_assertion": phone.assertion, "ts": 1, "sig": "AAAA"}))
        note("account_claim", phone.claim(sid, device_label=""))
        note("account_claim", unknown.claim(sid))
        note("account_claim", phone.claim(sid, ts=int(time.time()) - 120))
        note("account_claim", phone.post("/account/claim", {"gh_assertion": phone.assertion, "ts": int(time.time()), "sig": "AAAA",
                                                             "session_id": sid, "device_label": "Pixel"}))
        note("account_claim", phone.claim("00000000-0000-4000-8000-000000000000"))
        relay.offline.add(sid)
        note("account_claim", phone.claim(sid))
        relay.offline.clear()
        claim = note("account_claim", phone.claim(sid))[1]
        note("account_claim", rival.claim(sid))
        relay.throttled.add("claim")
        note("account_claim", phone.claim(sid))
        relay.throttled.clear()
        device = H.Phone(E2E)
        phone.revoked = True
        revoked = phone.connect(sid, claim.get("pairing_code", ""), device.pub_b64url)
        phone.revoked = False
        relay.account_mode = "unreadable"
        unreadable = phone.connect(sid, claim.get("pairing_code", ""), device.pub_b64url)
        relay.account_mode = "on"
        T.check(revoked == (401, {"error": "identity revoked"}) and unreadable == (503, {"error": "account sync unavailable"}),
                "a release is refused at connect once the pass is revoked, and while revocation cannot be read", repr((revoked, unreadable)))
        status, socket_answer = phone.connect(sid, claim.get("pairing_code", ""), device.pub_b64url)
        line = json.loads(relay.get(sid).outbox.get(timeout=5))
        want = wire["hmd_frames"]["device_bound"]["payload"]
        payload = line["payload"]
        T.check(status == 200 and line["type"] == "device_bound" and sorted(payload) == sorted(want)
                and payload["via"] in wire["hmd_frames"]["device_bound"]["via_values"] and payload["install_fp"] == phone.install_fp,
                "a claim's socket feeds hmd the contract's device_bound", repr(payload))
        note("session_leave", phone.leave(sid, "not-the-device-token"))
        note("session_leave", phone.leave("00000000-0000-4000-8000-000000000000", "x"))
        note("session_leave", phone.leave(sid, socket_answer.get("device_token", "")))
        left = json.loads(relay.get(sid).outbox.get(timeout=5))
        T.check(left["type"] == "session_ended" and left["payload"] == wire["hmd_frames"]["session_ended"]["payload"],
                "leave tells hmd session_ended device_left", repr(left))
        for mode, call in (("disabled", grant), ("no-secrets", phone.list), ("unreadable", phone.list), ("old", lambda: phone.claim(sid))):
            relay.account_mode = mode
            note("errors_common", call())
        relay.account_mode = "on"
        for section, answers in seen.items():
            rows = wire[section] if section == "errors_common" else wire[section]["responses"]
            missing = [(row["status"], row["body"]) for row in rows if not any(_matches(row, *a) for a in answers)]
            T.check(not missing, "every %s answer of the contract is given by the fake relay" % section, repr(missing))
    finally:
        relay.stop()


CASES = (case_account_listing_claim_and_leave, case_the_token_leaves_once_across_repos, case_a_listed_session_has_no_deadline,
         case_a_full_roster_keeps_todays_window, case_only_identity_checked_binds_in_an_account_window,
         case_code_only_without_account_refuses_the_same_binds, case_confirm_and_qr_paths_are_unchanged) + FALLBACKS + (
         case_switched_off_here_asks_for_no_grant, case_an_unreadable_denylist_registers_no_code,
         case_removed_phones_and_no_grant_path_register_no_typed_code,
         case_removed_phones_without_account_keep_the_qr_and_confirm_is_unchanged,
         case_a_phone_removed_while_a_window_is_open_ends_the_code_only,
         case_a_code_claim_with_no_install_is_refused_while_a_phone_is_removed, case_a_removal_no_list_could_record_offers_only_the_qr,
         case_an_unlisted_session_binds_a_code_claim_by_login,
         case_a_listed_session_retries_when_the_relay_cannot_read_revocation, case_a_refused_grant_is_deleted_and_fetched_once,
         case_no_grant_left_exits_for_a_new_token, case_resume_keeps_the_account_device, case_only_this_systems_certificates_are_trusted,
         case_fake_relay_answers_the_contract)


if __name__ == "__main__":
    sys.exit(H.run_main(T, os.path.realpath(__file__), CASES))
