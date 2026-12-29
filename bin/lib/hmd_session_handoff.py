#!/usr/bin/env python3
"""hmd_session_handoff.py -- cross-backend checkpoint & session ownership store.

Tracks which backend (claude-code, agy, cursor-cli, codex, grok) last wrote a
save / checkpoint / session for a repository under $HEIMDALL_HOME/handoff/<hash>.json
using hmd_private_state (0600 in 0700 dir, no symlink traversal, never inside a
git repository or worktree -- but the install's own clone, which the account's home
is on a standard install: hmd_relay_approval.in_a_repo).

Used by bin/heimdall (`--resume` and backend switches), bin/heimdall-continue,
bin/heimdall-checkpoint, and bin/heimdall-agy-hook so resuming via `hmd --resume`
or `hmd via <backend> --resume` loads checkpoints, /hmd:save CONTINUE.md handoffs,
and goals across backends without failing on a missing native `--continue` thread.

Python 3.7+, stdlib only.
"""
import argparse
import hashlib
import json
import os
import re
import shlex
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import hmd_relay_approval as approval  # noqa: E402
import hmd_session_resolve as sr  # noqa: E402

private = approval.PRIVATE

HOME_REL = "handoff"
RECORD_VERSION = 1

_BACKEND_ALIASES = {
    "claude": "claude-code",
    "claude-code": "claude-code",
    "cc": "claude-code",
    "agy": "agy",
    "antigravity": "agy",
    "cursor": "cursor-cli",
    "cursor-cli": "cursor-cli",
    "codex": "codex",
    "openai": "codex",
    "grok": "grok",
    "local": "claude-code",
}


def normalize_backend(raw):
    text = (raw or "").strip().lower()
    if not text:
        return ""
    return _BACKEND_ALIASES.get(text, "")


def detect_backend(env=None):
    src = os.environ if env is None else env
    for key in ("HMD_BACKEND", "HMD_SUPERVISED_BACKEND", "HMD_EXEC_BACKEND"):
        b = normalize_backend(src.get(key))
        if b:
            return b
    if src.get("ANTIGRAVITY_CONVERSATION_ID") or src.get("ANTIGRAVITY_AGENT") or src.get("HMD_HOST_KIND") == "agy":
        return "agy"
    if src.get("CLAUDE_CODE_SESSION_ID") or src.get("CLAUDE_SESSION_ID") or src.get("CLAUDE_CODE_ENTRYPOINT"):
        return "claude-code"
    if src.get("CODEX_THREAD_ID") or src.get("CODEX_CI"):
        return "codex"
    if src.get("CURSOR_TRACE_ID") or src.get("CURSOR_SESSION_ID"):
        return "cursor-cli"
    if src.get("GROK_SESSION_ID"):
        return "grok"
    return ""


def detect_session_id(env=None):
    src = os.environ if env is None else env
    for key in (
        "HMD_RESUME_SESSION_ID",
        "CLAUDE_CODE_SESSION_ID",
        "CLAUDE_SESSION_ID",
        "ANTIGRAVITY_CONVERSATION_ID",
        "CODEX_THREAD_ID",
        "CURSOR_SESSION_ID",
        "GROK_SESSION_ID",
        "SESSION_ID",
    ):
        val = (src.get(key) or "").strip()
        if val and re.fullmatch(r"[A-Za-z0-9_.:-]{1,128}", val):
            return val
    return ""


def _record_name(real_root):
    return "%s.json" % hashlib.sha256(os.fsencode(real_root)).hexdigest()[:16]


def _read_store(root):
    real_root = os.path.realpath(root)
    base = approval.home()
    if base is None:
        return None
    try:
        store = private.open_dir(base, HOME_REL, False)
    except OSError:
        return None
    try:
        if approval.in_a_repo(store, real_root, base):
            return None
        rec = approval._record(store, _record_name(real_root))
    finally:
        os.close(store)
    return rec if isinstance(rec, dict) and rec.get("repo") == real_root else None


def record(root, backend="", session_id="", kind="auto-checkpoint", branch="", env=None):
    """Persist last active/checkpoint backend for `root`. Returns True when stored."""
    if not root or not os.path.isdir(root):
        return False
    b = normalize_backend(backend) or detect_backend(env)
    if not b:
        return False
    real_root = os.path.realpath(root)
    base = approval.home()
    if base is None:
        return False
    sid = (session_id or "").strip() or detect_session_id(env)
    now = int(time.time())
    try:
        probe = approval._deepest_dir(os.path.join(base, HOME_REL))
        try:
            inside = approval.in_a_repo(probe, real_root, base)
        finally:
            os.close(probe)
        if inside:
            return False
        prev = _read_store(real_root) or {}
        backends = prev.get("backends") if isinstance(prev.get("backends"), dict) else {}
        entry = {"ts": now, "kind": kind}
        if sid:
            entry["session_id"] = sid
        backends[b] = entry
        payload = {
            "v": RECORD_VERSION,
            "repo": real_root,
            "backend": b,
            "kind": kind,
            "ts": now,
            "backends": backends,
        }
        if sid:
            payload["session_id"] = sid
        if branch:
            payload["branch"] = branch
        os.makedirs(base, mode=0o700, exist_ok=True)
        body = json.dumps(payload, sort_keys=True, separators=(",", ":"))
        private.write(base, HOME_REL, _record_name(real_root), body.encode("utf-8"))
        return True
    except (OSError, ValueError):
        return False


def claude_transcript_exists(root):
    """True when Claude Code already has at least one *.jsonl session for `root`."""
    try:
        for d in sr.project_dirs(root):
            if not os.path.isdir(d):
                continue
            with os.scandir(d) as it:
                for ent in it:
                    if not ent.name.startswith(".") and ent.name.endswith(".jsonl") and ent.is_file():
                        return True
    except OSError:
        return False
    return False


def _has_unconsumed_continue(root):
    """True when .planning/CONTINUE.md exists as a regular file with an empty consumed_ts=."""
    path = os.path.join(root, ".planning", "CONTINUE.md")
    if os.path.islink(path) or not os.path.isfile(path):
        return False
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            first = fh.readline(512).strip()
    except OSError:
        return False
    return bool(re.fullmatch(r"<!-- hmd-continue:v1 id=[0-9a-f]{8} written_ts=[0-9]{1,12} consumed_ts= -->", first))


def query(root, target_backend):
    """Describe resume ownership for `root` when resuming/starting with `target_backend`."""
    target = normalize_backend(target_backend) or "claude-code"
    real_root = os.path.realpath(root) if root else ""
    rec = _read_store(real_root) if real_root and os.path.isdir(real_root) else None
    last_backend = normalize_backend((rec or {}).get("backend") or "")
    last_kind = str((rec or {}).get("kind") or "")
    last_ts = int((rec or {}).get("ts") or 0)
    last_sid = str((rec or {}).get("session_id") or "")
    has_claude = claude_transcript_exists(real_root) if real_root else False

    if not last_backend and target != "claude-code" and real_root and os.path.isdir(real_root):
        has_claude_dir = os.path.isdir(os.path.join(real_root, ".claude")) or os.path.isfile(
            os.path.join(real_root, "CLAUDE.md")
        )
        if has_claude or has_claude_dir or _has_unconsumed_continue(real_root):
            last_backend = "claude-code"
            if not last_kind:
                last_kind = "session"

    cross_backend = bool(last_backend and last_backend != target)
    use_native_continue = not cross_backend
    if target == "claude-code" and last_backend == "claude-code" and not has_claude:
        # Checkpoint came from claude-code (or test) with no local transcript: avoid failing if a checkpoint is present
        has_ckpt = any(
            os.path.isfile(os.path.join(real_root, ".planning", name))
            for name in ("CHECKPOINT.md", "CONTINUE.md")
        )
        if has_ckpt and last_kind in ("save", "auto-checkpoint"):
            use_native_continue = False

    return {
        "target_backend": target,
        "from_backend": last_backend,
        "from_kind": last_kind,
        "from_session_id": last_sid,
        "ts": last_ts,
        "cross_backend": cross_backend,
        "use_native_continue": use_native_continue,
        "has_claude_transcript": has_claude,
    }


def main(argv=None):
    p = argparse.ArgumentParser(prog="hmd_session_handoff", description="Cross-backend session & checkpoint ledger")
    sub = p.add_subparsers(dest="cmd", required=True)

    rec = sub.add_parser("record")
    rec.add_argument("--repo", default=".")
    rec.add_argument("--backend", default="")
    rec.add_argument("--session-id", default="")
    rec.add_argument("--kind", default="auto-checkpoint")
    rec.add_argument("--branch", default="")

    q = sub.add_parser("query")
    q.add_argument("--repo", default=".")
    q.add_argument("--target", default="claude-code")
    q.add_argument("--sh", action="store_true", help="Emit shell variable assignments")

    args = p.parse_args(argv)
    if args.cmd == "record":
        ok = record(args.repo, backend=args.backend, session_id=args.session_id, kind=args.kind, branch=args.branch)
        return 0 if ok else 0

    info = query(args.repo, args.target)
    if args.sh:
        lines = [
            "HMD_HANDOFF_CROSS=%s" % ("1" if info["cross_backend"] else "0"),
            "HMD_HANDOFF_FROM=%s" % shlex.quote(info["from_backend"]),
            "HMD_HANDOFF_KIND=%s" % shlex.quote(info["from_kind"]),
            "HMD_HANDOFF_USE_NATIVE=%s" % ("1" if info["use_native_continue"] else "0"),
            "HMD_HANDOFF_HAS_CLAUDE=%s" % ("1" if info["has_claude_transcript"] else "0"),
        ]
        sys.stdout.write("\n".join(lines) + "\n")
    else:
        sys.stdout.write(json.dumps(info, sort_keys=True) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
