#!/usr/bin/env python3
"""hmd_inbox_seal.py -- proof that a line of <repo>/.heimdall/ui/inbox.jsonl was queued by hmd on THIS machine, for THIS
repository, and has not been delivered before (stdlib only).

The inbox lives in a tree a repository controls, so a line in it proves nothing by itself. bin/lib/companion_ui_inbox.py's
append() -- the one writer behind the relay client, `hmd send`, the local UI and the attachments -- adds "seal": an
HMAC-SHA256, under the per-machine key $HEIMDALL_HOME/app/inbox-answer.key, over the repository's own path and the whole
record. bin/heimdall-inbox-deliver hands the model only lines whose seal verifies here and that claim() has not seen:
a line written by anything without the key, carried over from another repository, edited, or queued a second time is not
delivered. Honest limit: whoever can read the key (this user, outside the repository) can seal.
"""
import fcntl
import hashlib
import hmac
import json
import os
import sys

DOMAIN = b"hmd-inbox-line-v1\n"      # a line seal is never valid as any other HMAC under the key
KEY_DIR = "app"                      # under $HEIMDALL_HOME, beside the answer seal that uses the same key
KEY_NAME = "inbox-answer.key"
LEDGER_NAME = "inbox-seals"          # the seals already delivered, one per line, newest last
LEDGER_LOCK = "inbox-seals.lock"
LEDGER_KEEP = 5000
F_GETPATH = 50                       # macOS fcntl: the on-disk spelling of an open path


def state_home():
    explicit = os.environ.get("HEIMDALL_HOME")
    if explicit:
        return explicit
    home = os.environ.get("HOME")
    return os.path.join(home, ".heimdall") if home else None


def canonical_root(root):
    """One spelling for one repository, whatever links or letter case the caller used to name it."""
    real = os.path.realpath(root)
    if sys.platform == "darwin":
        try:
            fd = os.open(real, os.O_RDONLY)
            try:
                real = fcntl.fcntl(fd, F_GETPATH, b"\0" * 1024).split(b"\0", 1)[0].decode("utf-8", "surrogateescape") or real
            finally:
                os.close(fd)
        except OSError:
            return real
    return real


def read_key(ps):
    """The key, when hmd_private_state (`ps`) trusts it, else None: nothing then verifies."""
    home = state_home()
    if home is None:
        return None
    key = ps.read(home, KEY_DIR, KEY_NAME, 4096, forbidden=0o077, dir_forbidden=0o022)
    return key if key is not None and len(key) >= 32 else None


def line_seal(key, root, rec):
    body = json.dumps([canonical_root(root)] + [rec.get(k) for k in ("id", "ts", "text", "source", "answers")],
                      ensure_ascii=True, separators=(",", ":"))
    return hmac.new(key, DOMAIN + body.encode("ascii"), hashlib.sha256).hexdigest()


def sealed(key, root, rec):
    sig = rec.get("seal") if isinstance(rec, dict) else None
    if key is None or not isinstance(sig, str):
        return False
    return hmac.compare_digest(line_seal(key, root, rec).encode("ascii"), sig.encode("utf-8", "replace"))


def delivered(ps):
    home = state_home()
    raw = ps.read(home, KEY_DIR, LEDGER_NAME, 1 << 20) if home else None
    return (raw or b"").decode("ascii", "replace").split()


def claim(ps, seals):
    """The seals among `seals` that were never claimed before, recorded as delivered from now on. OSError when the record
    cannot be kept: the caller then delivers nothing, since it could not tell a second delivery from a first."""
    home = state_home()
    if home is None:
        raise OSError("no HEIMDALL_HOME and no HOME")
    with ps.lock(home, KEY_DIR, LEDGER_LOCK):
        have = delivered(ps)
        known, fresh = set(have), set()
        for seal in seals:
            if seal not in known:
                known.add(seal)
                have.append(seal)
                fresh.add(seal)
        if fresh:
            ps.write(home, KEY_DIR, LEDGER_NAME, ("\n".join(have[-LEDGER_KEEP:]) + "\n").encode("ascii"))
    return fresh
