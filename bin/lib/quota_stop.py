#!/usr/bin/env python3
"""bin/lib/quota_stop.py — classify an agent-termination message as a QUOTA stop
(retryable once a wall-clock reset time arrives) vs. a genuine failure (needs a
human), and resolve that reset time to an absolute epoch using stdlib zoneinfo.

WHY THIS EXISTS
    Heimdall agents die mid-task when Claude's own usage/session/weekly limit is
    hit. The termination text looks like:

        Agent terminated early due to an API error: You've hit your session
        limit · resets 12:40pm (Asia/Calcutta)

    Getting the classification wrong in the retryable direction means an
    automated resume loop spins forever on a genuine failure (a bug, a broken
    tool call, an auth error) waiting for a reset that will never come. Getting
    it wrong the other way means a real quota stop gets treated as unrecoverable
    and the work is silently abandoned. Both are worse than doing nothing, so
    this module is deliberately conservative: it requires TWO independent
    signals to agree before calling anything a quota stop —
      1. the Claude-specific "hit your ... limit" phrase (ANCHOR_RE), and
      2. a well-formed "resets H[:MM]am/pm (TZ)" wall-clock clause (RESET_RE).
         Minutes are OPTIONAL — production text omits them entirely on the
         hour ("resets 2pm (Asia/Calcutta)"), not just when non-zero
         ("resets 2:30pm (Asia/Calcutta)"). Both are real, observed shapes;
         neither is fabricated to make a test pass.
    Either signal alone classifies as "unknown", and "unknown" is the safe
    default: the caller (bin/heimdall-quota-resume record) refuses to write a
    resume record for "unknown" text. That refusal is the do-nothing default
    this design prefers over a wrong guess in either direction — a generic
    "rate limit exceeded" from some unrelated HTTP API has neither signal and
    so can never be mistaken for a quota stop; a message that merely mentions
    a limit without a parseable reset time is left for a human, not retried
    forever.

TIME MATH
    The reset clause is a WALL-CLOCK LOCAL TIME with a named timezone, not a
    duration. Resolving it to an absolute instant means: interpret "5:40pm" in
    the NAMED timezone (not the machine's local zone), decide whether that
    already happened today (roll to tomorrow if so), and do that decision with
    a small tolerance for clock skew / message-composition lag so a target a
    few seconds in the "past" is still treated as "now", not "wait 24h more".
    zoneinfo (stdlib since Python 3.9) does this correctly across a DST
    transition for free: `datetime + timedelta(days=1)` on an aware
    zoneinfo-backed datetime keeps the wall-clock fields and re-derives the
    UTC offset from the *new* date when `.timestamp()` is read, so a reset
    that rolls over a DST boundary still lands on the right UTC instant. This
    sidesteps BSD-vs-GNU `date` entirely, which is why this piece is Python
    and not shell (see AGENTS.md on macOS bash 3.2 / BSD date portability).

TRANSCRIPT RECORDS — TEXT HAS NO PROVENANCE
    classify() judges text, and text cannot say where it came from. A session
    that merely reads, diffs or greps a file mentioning the limit message (a
    test fixture, a doc, a log) carries those very words inside its OWN
    transcript — in a user tool_result, a toolUseResult, a typed user turn, the
    model's prose or tool inputs, an attachment — so a scanner that classifies
    raw transcript lines cannot tell READING the message from HITTING the
    limit. (2026-12-03: .planning/QUOTA-STOP.json was written from a
    `"type":"user"` tool_result line and the auto-continue machinery fired for
    a limit that never happened.) Anything that scans a transcript therefore
    asks WHICH RECORD first and WHAT THE TEXT SAYS second:
    transcript_record_stop_text() / the `transcript-record` command below. One
    allowlist serves every consumer: hooks/heimdall-429-detect.sh (Tier 3),
    bin/heimdall-agy-hook (its Stop scan, via last_stop_record) and
    bin/heimdall-quota-resume (record --transcript, via `transcript-scan`).

CLI (invoked by bin/heimdall-quota-resume; also directly unit-testable)
    classify    read text from --text/--file/stdin, print JSON classification,
                exit 0=quota 1=unknown 64=usage error
    resolve     resolve an explicit H:MM am/pm + tz to an absolute epoch,
                exit 0=ok 1=failed(unknown tz / out-of-range time) 64=usage
    detect      classify + (if quota) resolve, in one call — what
                bin/heimdall-quota-resume record actually uses.
                exit 0=quota+resolved 1=unknown 2=quota but unresolved
                64=usage error
    transcript-record
                read ONE transcript JSONL line from --text/--file/stdin; print
                {"genuine","source","text","class"}: genuine = the RECORD is a
                carrier of an API-failure message (an isApiErrorMessage
                assistant record, a failed task-notification, an agy
                ERROR_MESSAGE step), not a record that merely quotes one;
                source = "api-error" | "task-notification" | "agy-error" |
                null; text = that record's own error text (feed it to
                detect), "" when not genuine; class = classify(text). Text
                alone is never a record.
                exit 0=genuine quota stop 1=anything else 64=usage error
    transcript-scan
                stream a transcript JSONL file (--file); print the NEWEST
                genuine record whose own text classifies as quota, in the
                transcript-record shape.
                exit 0=found 1=none found or file unreadable (fails closed)
    transcript-stop
                read a transcript JSONL TAIL (--file, else stdin); print the
                NEWEST rate-limit stop record that is fresh (stamped within
                --window SECS, default 300, of --now) and that no later real
                turn of the same thread recovered from: the transcript-record
                shape plus "ts". Only an API-error record or an agy
                ERROR_MESSAGE step (or untyped error object) can be one, never a
                task-notification (that is Tier 3's). What
                hooks/heimdall-429-detect.sh Tier 1 asks. --by-text judges an
                API-error record by its own text (class quota) instead of the
                structural triple: the older message-only shape Tier 3 reads.
                exit 0=found 1=none found or input unreadable (fails closed)
    rate-limits read a rate-limits.json snapshot (--file, default
                $HEIMDALL_HOME/rate-limits.json; --now) and print the detect
                shape. --backend NAME accepts it only when it provably belongs
                to that backend: an unstamped snapshot is Claude's (`claude`
                and `claude-code` name the same backend), any other backend
                needs its own `source`/`backend` stamp.
                exit 0=quota+resolved 1=anything else
    quotable    a QUOTA-STOP.json record (--file) as lines a shell can read and
                print: quotable_lines() below. A record that is missing or not
                safe to read gives the same lines with nothing in them.
                exit 0

Nothing the CLI commands above do touches git, the filesystem (beyond reading
--file), or the network: pure text in, JSON out. The library helpers the wakers
call are the exceptions (safe_read_json, safe_write_json and locked_update_json
touch the filesystem; state_file_tracked_reason runs one read-only `git ls-files`).
"""

import argparse
import contextlib
import fcntl
import json
import os
import re
import stat
import sys
import unicodedata
from datetime import datetime, timedelta, timezone

try:
    from zoneinfo import ZoneInfo
except ImportError:  # pragma: no cover - this repo targets Python >= 3.9
    ZoneInfo = None

# The Claude-Code-specific "you're out of quota" phrase. Bounded so it can
# never run away across an entire message, and deliberately NOT just "rate
# limit" — that phrase is generic enough to appear in unrelated HTTP/API error
# text this classifier must never fire on by itself (see module docstring).
ANCHOR_RE = re.compile(r"hit your [a-z0-9][a-z0-9\- ]{0,24}limit", re.IGNORECASE)

# Antigravity / Gemini quota exhaustion anchors. Paired with DURATION_RESET_RE
# below (or RESET_RE) so neither a bare anchor nor a bare duration classifies.
AGY_ANCHOR_RE = re.compile(
    r"(?:RESOURCE_EXHAUSTED|quota\s+reached|exhausted\s+your\s+capacity|quota\s+will\s+reset)",
    re.IGNORECASE,
)

# A wall-clock reset clause: "resets 5:40pm (Asia/Calcutta)" OR, just as
# real, "resets 2pm (Asia/Calcutta)" with no minutes at all when the reset
# lands on the hour — the ":MM" group is OPTIONAL (measured 2026-09-06
# against actual Claude Code termination text; a fixed-minutes-required regex
# silently mis-marked every on-the-hour reset as "unknown" in production).
# The timezone token's charset is permissive (IANA names use '/', '_', '+',
# '-') but length-bounded.
RESET_RE = re.compile(
    r"resets?\s+(\d{1,2})(?::(\d{2}))?\s*([ap]m)\s*\(\s*([A-Za-z0-9_+\-/]{2,64})\s*\)",
    re.IGNORECASE,
)

# Relative duration reset clause for Antigravity / Gemini errors, e.g.:
#   "Resets in 165h37m40s."
#   "Resets in 2h44m."
#   "Your quota will reset after 1h20m5s"
# Requires at least one [d][h][m][s] unit so empty "Resets in ." never matches.
DURATION_RESET_RE = re.compile(
    r"(?:resets?\s+in|quota\s+will\s+reset\s+(?:in|after))\s+"
    r"(?=\d+[dhms])"
    r"((?:(?P<d>\d+)d)?\s*(?:(?P<h>\d+)h)?\s*(?:(?P<m>\d+)m)?\s*(?:(?P<s>\d+)s)?)"
    r"(?![A-Za-z0-9])",
    re.IGNORECASE,
)

DEFAULT_SKEW_SECONDS = 120
DEFAULT_STATE_MAX_BYTES = 262144
_SYSTEM_ROOT_SYMLINKS = frozenset(("/tmp", "/var", "/etc"))
_UNSAFE_READ_ERRORS = frozenset((
    "invalid_path",
    "symlink_in_path",
    "not_a_directory",
    "not_regular_file",
    "foreign_uid",
    "writable_by_group_or_other",
    "unsafe_or_unreadable",
))
# A repo's quota state is `<repo>/.planning/<leaf>`. The repo root is the user's own layout (a symlinked home, a
# `~/code -> /mnt/code` link), not something to refuse, so it is resolved ONCE with realpath at the entry of the safe-IO
# layer; `.planning` and the leaf below it stay no-follow, so a symlink inside the repo's state is still refused.
_REPO_STATE_DIRNAME = ".planning"


def _anchor_repo_root(abs_path):
    """`abs_path` with the repo root above a `<repo>/.planning/<leaf>` state path resolved by realpath; any other path is
    returned unchanged. `.planning` and the leaf are kept literal, never resolved, so the no-follow walk that comes next
    still sees a symlinked `.planning` (or leaf) and refuses it."""
    parent, leaf = os.path.split(abs_path)
    if os.path.basename(parent) != _REPO_STATE_DIRNAME:
        return abs_path
    try:
        real_root = os.path.realpath(os.path.dirname(parent))
    except (OSError, ValueError):
        return abs_path
    return os.path.join(real_root, _REPO_STATE_DIRNAME, leaf)


def _validate_ancestors(parent_dir, allow_missing_parent=False):
    """Walk parent_dir components checking for symlinks, non-dirs, and foreign UID on leaf parent."""
    if not parent_dir or not os.path.isabs(parent_dir):
        return "invalid_path"
    parts = [p for p in parent_dir.split(os.sep) if p]
    prefixes = []
    cur = os.sep
    for part in parts:
        cur = os.path.join(cur, part)
        prefixes.append(cur)
    euid = os.geteuid()
    for idx, prefix in enumerate(prefixes):
        is_parent = (idx == len(prefixes) - 1)
        try:
            st = os.lstat(prefix)
        except FileNotFoundError:
            if allow_missing_parent and is_parent:
                return None
            return "missing"
        except OSError:
            return "unsafe_or_unreadable"
        if stat.S_ISLNK(st.st_mode):
            if not is_parent and euid != 0 and st.st_uid == 0 and prefix in _SYSTEM_ROOT_SYMLINKS:
                continue
            return "symlink_in_path"
        if not stat.S_ISDIR(st.st_mode):
            return "not_a_directory"
        if is_parent and st.st_uid != euid:
            return "foreign_uid"
    return None


def _open_safe_parent(abs_path, create_dir=False):
    """Return (dir_fd, leaf_name) after verifying no symlinked parent/ancestors and matching euid."""
    parent_dir = os.path.dirname(abs_path)
    leaf = os.path.basename(abs_path)
    if not leaf or leaf in (".", "..") or "\x00" in leaf:
        raise OSError("invalid_path")
    err = _validate_ancestors(parent_dir, allow_missing_parent=create_dir)
    if err == "missing":
        raise FileNotFoundError(parent_dir)
    if err:
        raise OSError(err)

    dir_flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)
    if create_dir:
        grandparent = os.path.dirname(parent_dir)
        parent_name = os.path.basename(parent_dir)
        if not parent_name or parent_name in (".", ".."):
            raise OSError("invalid_path")
        gp_fd = os.open(os.path.realpath(grandparent), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            gp_st = os.fstat(gp_fd)
            if not stat.S_ISDIR(gp_st.st_mode):
                raise OSError("not_a_directory")
            try:
                dir_fd = os.open(parent_name, dir_flags, dir_fd=gp_fd)
            except FileNotFoundError:
                try:
                    os.mkdir(parent_name, 0o755, dir_fd=gp_fd)
                except FileExistsError:
                    _ = None
                dir_fd = os.open(parent_name, dir_flags, dir_fd=gp_fd)
        finally:
            os.close(gp_fd)
    else:
        dir_fd = os.open(parent_dir, dir_flags)

    try:
        pst = os.fstat(dir_fd)
        if not stat.S_ISDIR(pst.st_mode):
            raise OSError("not_a_directory")
        if pst.st_uid != os.geteuid():
            raise OSError("foreign_uid")
    except BaseException:
        os.close(dir_fd)
        raise
    return dir_fd, leaf


def _vet_existing_leaf(dir_fd, leaf, path):
    """Refuse existing leaf if it is a symlink, non-regular file, or owned by another UID."""
    try:
        lst = os.lstat(leaf, dir_fd=dir_fd)
    except FileNotFoundError:
        return
    if stat.S_ISLNK(lst.st_mode):
        raise OSError("symlink_in_path: %s" % path)
    if not stat.S_ISREG(lst.st_mode):
        raise OSError("not_regular_file: %s" % path)
    if lst.st_uid != os.geteuid():
        raise OSError("foreign_uid: %s" % path)


def _read_json_nofollow(path, max_bytes, strict):
    """safe_read_json without the stderr line: (obj, None) on success, else (None, reason)."""
    if not path or not isinstance(path, str):
        return (None, "empty_path")
    abs_path = _anchor_repo_root(os.path.abspath(path))
    try:
        dir_fd, leaf = _open_safe_parent(abs_path, create_dir=False)
    except FileNotFoundError:
        return (None, "missing")
    except OSError as exc:
        return (None, str(exc) or "unsafe_or_unreadable")

    fd = None
    try:
        try:
            lst = os.lstat(leaf, dir_fd=dir_fd)
        except FileNotFoundError:
            return (None, "missing")
        except OSError:
            return (None, "unsafe_or_unreadable")
        if stat.S_ISLNK(lst.st_mode):
            return (None, "symlink_in_path")
        open_flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
        try:
            fd = os.open(leaf, open_flags, dir_fd=dir_fd)
        except FileNotFoundError:
            return (None, "missing")
        except OSError:
            return (None, "unsafe_or_unreadable")

        fst = os.fstat(fd)
        if not stat.S_ISREG(fst.st_mode):
            return (None, "not_regular_file")
        if fst.st_uid != os.geteuid():
            return (None, "foreign_uid")
        if strict and (fst.st_mode & 0o022):
            return (None, "writable_by_group_or_other")
        if fst.st_size > max_bytes:
            return (None, "exceeds_max_bytes")

        chunks = []
        total = 0
        while total <= max_bytes:
            chunk = os.read(fd, min(65536, max_bytes - total + 1))
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        if total > max_bytes:
            return (None, "exceeds_max_bytes")
        raw = b"".join(chunks)
    except OSError:
        return (None, "unsafe_or_unreadable")
    finally:
        if fd is not None:
            with contextlib.suppress(OSError):
                os.close(fd)
        os.close(dir_fd)

    try:
        return (json.loads(raw.decode("utf-8")), None)
    except (UnicodeDecodeError, ValueError):
        return (None, "invalid_json")


def safe_read_json(path, max_bytes=DEFAULT_STATE_MAX_BYTES, strict=False):
    """Safely read and parse JSON from path without following symlinks or trusting foreign UIDs.

    Returns (obj, None) on success, or (None, reason) on refusal/error. A refusal (a reason in _UNSAFE_READ_ERRORS) is
    also logged on stderr, one line naming the path and the reason: callers that swallow the reason (the statusline, a
    hook whose stderr is discarded) would otherwise lose the state with no trace.
    """
    obj, reason = _read_json_nofollow(path, max_bytes, strict)
    if reason in _UNSAFE_READ_ERRORS:
        sys.stderr.write("quota_stop.py: refused %s: %s\n" % (path, reason))
    return (obj, reason)


def safe_write_json(path, obj, create_dir=False):
    """Atomically write JSON to path (0600 temp file + fsync + replace), refusing symlinks/foreign UIDs."""
    if not path or not isinstance(path, str):
        raise OSError("empty_path")
    abs_path = _anchor_repo_root(os.path.abspath(path))
    dir_fd, leaf = _open_safe_parent(abs_path, create_dir=create_dir)
    tmp = ".%s.%d.%s.tmp" % (leaf, os.getpid(), os.urandom(4).hex())
    tmp_created = False
    try:
        _vet_existing_leaf(dir_fd, leaf, path)
        payload = (json.dumps(obj, indent=2) + "\n").encode("utf-8")
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(tmp, flags, 0o600, dir_fd=dir_fd)
        tmp_created = True
        try:
            os.fchmod(fd, 0o600)
            view = memoryview(payload)
            while view:
                written = os.write(fd, view)
                view = view[written:]
            os.fsync(fd)
        finally:
            os.close(fd)
        _vet_existing_leaf(dir_fd, leaf, path)
        os.replace(tmp, leaf, src_dir_fd=dir_fd, dst_dir_fd=dir_fd)
        tmp_created = False
    finally:
        if tmp_created:
            with contextlib.suppress(OSError):
                os.unlink(tmp, dir_fd=dir_fd)
        os.close(dir_fd)


def locked_update_json(state_path, lock_path, updater_fn, create_dir=False, max_bytes=DEFAULT_STATE_MAX_BYTES):
    """Acquire exclusive flock on vetted lock_path, read state_path, run updater_fn(cur), and write if non-None."""
    if not state_path or not lock_path:
        raise OSError("empty_path")
    abs_state = _anchor_repo_root(os.path.abspath(state_path))
    abs_lock = _anchor_repo_root(os.path.abspath(lock_path))

    lock_dir_fd, lock_leaf = _open_safe_parent(abs_lock, create_dir=create_dir)
    lock_flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    lock_fd = None
    try:
        for attempt in range(8):
            try:
                lock_fd = os.open(lock_leaf, lock_flags, 0o600, dir_fd=lock_dir_fd)
                break
            except FileNotFoundError:
                if attempt == 7:
                    raise
    finally:
        os.close(lock_dir_fd)

    try:
        lst = os.fstat(lock_fd)
        if not stat.S_ISREG(lst.st_mode):
            raise OSError("not_regular_file: %s" % lock_path)
        if lst.st_uid != os.geteuid():
            raise OSError("foreign_uid: %s" % lock_path)
        os.fchmod(lock_fd, 0o600)
        fcntl.flock(lock_fd, fcntl.LOCK_EX)

        state_dir_fd, _ = _open_safe_parent(abs_state, create_dir=create_dir)
        os.close(state_dir_fd)

        cur, read_err = _read_json_nofollow(abs_state, max_bytes, False)
        if read_err in _UNSAFE_READ_ERRORS:
            raise OSError(read_err)

        new_obj, result = updater_fn(cur)
        if new_obj is not None:
            safe_write_json(abs_state, new_obj, create_dir=create_dir)
        return result
    finally:
        with contextlib.suppress(OSError):
            os.close(lock_fd)


def state_file_tracked_reason(repo_dir, timeout_s=5):
    """Why `<repo_dir>/.planning/QUOTA-STOP.json` is not a record this machine's session wrote (so no waker may fire from it); None when it may be trusted.

    A record git TRACKS (committed by a person or a blanket `git add`, or cloned with someone else's work) is the repository's text, not a
    stop: an autonomous wake from it would be an instruction the checkout wrote. Untrusted means: git lists the path (the icase pathspec
    also catches it under another letter case, which a case-folding file system opens as the same file), or git could not say (not
    installed, timed out, dubious ownership, a symlinked .planning, any exit it was not asked for): fail closed, never assume clean.
    Trusted: git answers that the path is unknown to it, or repo_dir is in no git work tree at all (nothing is committed there to distrust).
    Read-only: the index is never touched, so a tracked record stays tracked and is simply never woken from.
    """
    import subprocess
    here = os.path.dirname(os.path.abspath(__file__))
    if here not in sys.path:
        sys.path.insert(0, here)
    import hmd_repo_git

    env = hmd_repo_git.reading({k: v for k, v in os.environ.items() if not k.startswith("GIT_")})
    env["LC_ALL"] = "C"
    argv = ["git", "-c", "core.fsmonitor=false", "-C", repo_dir, "ls-files", "--error-unmatch", "--", ":(icase).planning/QUOTA-STOP.json"]
    try:
        proc = subprocess.run(argv, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout_s)
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        return "git could not say whether .planning/QUOTA-STOP.json is tracked (%s)" % type(exc).__name__
    err = proc.stderr.lower()
    if proc.returncode == 0:
        return "git tracks .planning/QUOTA-STOP.json"
    if proc.returncode == 1 and "did not match any file(s) known to git" in err:
        return None
    if proc.returncode == 128 and "not a git repository" in err:
        return None
    return "git could not say whether .planning/QUOTA-STOP.json is tracked (exit %d)" % proc.returncode


def classify(text):
    """Classify raw termination text. Returns a dict; never raises on bad input.

    Internal keys prefixed with "_" (_hour12, _minute, _ampm, _duration_secs)
    carry the parsed reset-clause fields for resolution and are stripped before
    this is ever printed as the tool's public JSON output.
    """
    text = text or ""
    anchor_m = ANCHOR_RE.search(text)
    agy_anchor_m = AGY_ANCHOR_RE.search(text)
    reset_m = RESET_RE.search(text)
    dur_m = DURATION_RESET_RE.search(text)

    any_anchor = bool(anchor_m or agy_anchor_m)
    is_quota = bool(any_anchor and (reset_m or dur_m))

    out = {
        "class": "quota" if is_quota else "unknown",
        "anchor_matched": any_anchor,
        "reset_clause_matched": bool(reset_m or dur_m),
        "reset_local": None,
        "reset_tz": None,
        "resets_in_secs": None,
    }
    if reset_m:
        hour, minute, ampm, tz_name = reset_m.groups()
        # minute is None when the source text omitted ":MM" (an on-the-hour
        # reset, e.g. "resets 2pm"). Resolve to 0 for arithmetic, but DISPLAY
        # exactly what appeared in the source — "2pm", never a fabricated
        # "2:00pm" — since reset_local's job is to echo the real text, not
        # manufacture false minute-precision.
        minute_i = int(minute) if minute is not None else 0
        if minute is not None:
            out["reset_local"] = "%d:%02d%s" % (int(hour), minute_i, ampm.lower())
        else:
            out["reset_local"] = "%d%s" % (int(hour), ampm.lower())
        out["reset_tz"] = tz_name
        out["_hour12"] = int(hour)
        out["_minute"] = minute_i
        out["_ampm"] = ampm.lower()
    elif dur_m:
        raw_dur = re.sub(r"\s+", "", dur_m.group(1).lower())
        d_val = int(dur_m.group("d") or 0)
        h_val = int(dur_m.group("h") or 0)
        m_val = int(dur_m.group("m") or 0)
        s_val = int(dur_m.group("s") or 0)
        duration_secs = (d_val * 86400) + (h_val * 3600) + (m_val * 60) + s_val
        out["reset_local"] = "in %s" % raw_dur
        out["reset_tz"] = "UTC"
        out["resets_in_secs"] = duration_secs
        out["_duration_secs"] = duration_secs
    return out


def to_hour24(hour12, ampm):
    h = int(hour12) % 12
    if str(ampm).lower() == "pm":
        h += 12
    return h


def resolve_reset_epoch(hour12, minute, ampm, tz_name, now_epoch=None,
                         skew_tolerance=DEFAULT_SKEW_SECONDS):
    """Resolve a wall-clock H:MM am/pm in tz_name to an absolute epoch.

    Rolls to tomorrow when the target already passed today, with
    `skew_tolerance` seconds of grace so a target a few seconds in the "past"
    (clock skew, message-composition lag) still counts as today. Fails closed
    — returns {"ok": False, "error": ...} — on an unrecognised timezone or an
    out-of-range time; never raises and never silently guesses.
    """
    if ZoneInfo is None:
        return {"ok": False, "error": "zoneinfo unavailable (Python < 3.9)"}

    try:
        hour12_i = int(hour12)
    except (TypeError, ValueError):
        return {"ok": False, "error": "hour is not an integer: %r" % (hour12,)}
    if not (1 <= hour12_i <= 12):
        # Trust-boundary check: a 12-hour clock hour must be 1-12. Without this,
        # to_hour24's `% 12` would silently reinterpret an out-of-range hour
        # (e.g. 13) as a DIFFERENT, wrong, in-range hour instead of refusing it.
        return {"ok": False, "error": "hour out of range (expected 1-12): %s" % hour12}

    try:
        minute_i = int(minute)
    except (TypeError, ValueError):
        return {"ok": False, "error": "minute is not an integer: %r" % (minute,)}
    if not (0 <= minute_i <= 59):
        return {"ok": False, "error": "minute out of range (expected 0-59): %s" % minute}

    try:
        tz = ZoneInfo(tz_name)
    except Exception as exc:  # unknown/invalid IANA name
        return {"ok": False, "error": "unknown timezone %r: %s" % (tz_name, exc)}

    hour24 = to_hour24(hour12_i, ampm)

    if now_epoch is None:
        now = datetime.now(timezone.utc)
    else:
        try:
            now = datetime.fromtimestamp(float(now_epoch), tz=timezone.utc)
        except (TypeError, ValueError, OSError) as exc:
            return {"ok": False, "error": "invalid now_epoch %r: %s" % (now_epoch, exc)}
    now_local = now.astimezone(tz)

    candidate = now_local.replace(hour=hour24, minute=minute_i, second=0, microsecond=0)
    rolled = False
    if (now_local - candidate).total_seconds() > skew_tolerance:
        # Already passed today (beyond the skew grace window) — same wall-clock
        # time, next calendar day. zoneinfo re-derives the UTC offset from the
        # NEW date when .timestamp() is read below, so this stays correct
        # across a DST transition without any special-casing here.
        candidate = candidate + timedelta(days=1)
        rolled = True

    return {
        "ok": True,
        "reset_epoch": int(candidate.timestamp()),
        "reset_iso": candidate.isoformat(),
        "rolled_to_tomorrow": rolled,
        "now_epoch": int(now.timestamp()),
    }


def detect(text, now_epoch=None, skew_tolerance=DEFAULT_SKEW_SECONDS):
    """classify() + (if quota) resolve reset epoch, merged into one answer."""
    c = classify(text)
    hour12 = c.pop("_hour12", None)
    minute = c.pop("_minute", None)
    ampm = c.pop("_ampm", None)
    duration_secs = c.pop("_duration_secs", None)

    out = dict(c)
    out["resolved"] = False
    out["reset_epoch"] = None
    out["reset_iso"] = None
    out["rolled_to_tomorrow"] = None
    out["error"] = None
    if now_epoch is None:
        now_i = int(datetime.now(timezone.utc).timestamp())
    else:
        try:
            now_i = int(float(now_epoch))
        except (TypeError, ValueError, OSError) as exc:
            out["now_epoch"] = None
            out["error"] = "invalid now_epoch %r: %s" % (now_epoch, exc)
            return out
    out["now_epoch"] = now_i

    if c["class"] == "quota":
        if hour12 is not None:
            r = resolve_reset_epoch(hour12, minute, ampm, c["reset_tz"],
                                     now_epoch=now_epoch, skew_tolerance=skew_tolerance)
            if r.get("ok"):
                out["resolved"] = True
                out["reset_epoch"] = r["reset_epoch"]
                out["reset_iso"] = r["reset_iso"]
                out["rolled_to_tomorrow"] = r["rolled_to_tomorrow"]
                out["now_epoch"] = r["now_epoch"]
            else:
                out["error"] = r.get("error")
        elif duration_secs is not None:
            reset_ep = now_i + int(duration_secs)
            reset_iso = datetime.fromtimestamp(reset_ep, tz=timezone.utc).isoformat()
            out["resolved"] = True
            out["reset_epoch"] = reset_ep
            out["reset_iso"] = reset_iso
            out["rolled_to_tomorrow"] = False
            out["resets_in_secs"] = int(duration_secs)
            out["duration_secs"] = int(duration_secs)
    return out


def _now_epoch(now_epoch):
    """`now_epoch` (a number or numeric string) as whole seconds, the wall clock when it is absent or unreadable."""
    if now_epoch is not None:
        try:
            return int(float(now_epoch))
        except (TypeError, ValueError, OverflowError):
            pass
    return int(datetime.now(timezone.utc).timestamp())


# The hook names the Claude Code backend `claude` (its own fallback) or `claude-code` (HMD_BACKEND, the product's name for it).
_CLAUDE_BACKEND_NAMES = frozenset(("claude", "claude-code"))


def _rate_limits_owned_by(payload, backend):
    """Whether a rate-limits snapshot provably belongs to `backend`: every top-level `source` / `backend` member names it
    (compared after strip and lower-casing). The file is the ACCOUNT-wide snapshot Claude Code's statusline writes, so a
    snapshot with no stamp at all is the Claude account's: the Claude backend (either of its names) accepts it, every
    other backend needs its own stamp."""
    want = str(backend).strip().lower()
    owners = [str(payload[key]).strip().lower() for key in ("source", "backend") if key in payload]
    if want in _CLAUDE_BACKEND_NAMES:
        return all(owner in _CLAUDE_BACKEND_NAMES for owner in owners)
    return bool(owners) and all(owner == want for owner in owners)


def detect_rate_limits(path, now_epoch=None, backend=None):
    """Inspect a normalized rate-limits.json snapshot for an active 5h exhaustion.

    Requires five_hour.used_percentage >= 99.0 and resets_at > now_epoch.
    Returns a detect-shaped dict with class='quota' & resolved=True, else 'unknown'.

    With `backend` the snapshot is used only when it provably belongs to that backend (_rate_limits_owned_by): the file
    is shared across backends, so an exhausted Claude account must not date an agy stop, nor the reverse. Without it the
    snapshot is read as it always was (bin/heimdall-quota-resume record --from-rate-limits).
    """
    now_i = _now_epoch(now_epoch)

    unknown = {
        "class": "unknown",
        "anchor_matched": False,
        "reset_clause_matched": False,
        "reset_local": None,
        "reset_tz": None,
        "resets_in_secs": None,
        "resolved": False,
        "reset_epoch": None,
        "reset_iso": None,
        "rolled_to_tomorrow": None,
        "now_epoch": now_i,
        "source": "rate-limits",
        "error": None,
    }
    if not path:
        return unknown
    payload, _err = safe_read_json(path, max_bytes=65536)
    if not isinstance(payload, dict):
        return unknown
    if backend is not None and not _rate_limits_owned_by(payload, backend):
        return dict(unknown, error="foreign_backend")

    five = payload.get("five_hour")
    if not isinstance(five, dict) and isinstance(payload.get("rate_limits"), dict):
        five = payload["rate_limits"].get("five_hour")
    if not isinstance(five, dict):
        return unknown

    used = five.get("used_percentage")
    ra = five.get("resets_at")
    if not isinstance(used, (int, float)) or isinstance(used, bool):
        return unknown
    if not isinstance(ra, (int, float)) or isinstance(ra, bool):
        return unknown
    if float(used) < 99.0 or float(ra) <= now_i:
        return unknown

    reset_ep = int(ra)
    dur = max(0, reset_ep - now_i)
    reset_dt = datetime.fromtimestamp(reset_ep, tz=timezone.utc)
    return {
        "class": "quota",
        "anchor_matched": True,
        "reset_clause_matched": True,
        "reset_local": reset_dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "reset_tz": "UTC",
        "resets_in_secs": dur,
        "duration_secs": dur,
        "used_percentage": float(used),
        "resolved": True,
        "reset_epoch": reset_ep,
        "reset_iso": reset_dt.isoformat(),
        "rolled_to_tomorrow": False,
        "now_epoch": now_i,
        "source": "rate-limits",
        "error": None,
    }


# A subagent that dies of an API error reaches the orchestrator only as a
# <task-notification> envelope carried by a `queue-operation` record. Real
# envelopes (measured 2026-12-04 over ~37k of them) always open with the tag
# and order their fields task-id, tool-use-id, output-file, status, summary,
# note, result, usage. <status> and <summary> are Claude Code's own; <result>
# holds whatever the agent said or read, so the header fields are parsed from
# the text AHEAD of the first <result> only -- a limit message quoted inside a
# result can never pass for the summary. The closing tag is not required: the
# repo's own fixtures omit it.
_TN_OPEN_RE = re.compile(r"\A\s*<task-notification>")
_TN_STATUS_RE = re.compile(r"<status>\s*([A-Za-z_-]{1,32})\s*</status>")
_TN_SUMMARY_RE = re.compile(r"<summary>(.*?)</summary>", re.DOTALL)


def _message_text(message):
    """Visible text of a transcript `message` value: a bare string (older
    shape, still used by fixtures) or an object whose `content` is a string or
    a list of blocks. Only `text` blocks count -- tool_use, tool_result and
    thinking blocks never contribute."""
    if isinstance(message, str):
        return message
    if not isinstance(message, dict):
        return ""
    content = message.get("content")
    if isinstance(content, str):
        return content
    if not isinstance(content, list):
        return ""
    return "\n".join(
        block["text"] for block in content
        if isinstance(block, dict) and block.get("type") == "text"
        and isinstance(block.get("text"), str)
    )


def transcript_record_stop_text(record):
    """Return (source, text) when `record` -- ONE parsed transcript JSONL line --
    is a record an agent runtime writes when an API failure stops work, else
    (None, "") however limit-shaped its text.

    An allowlist, not a denylist: only these shapes carry a genuine stop, and
    only their TOP-LEVEL keys are consulted, so text embedded in any other
    field cannot forge one.
      api-error          an assistant record Claude Code itself flags
                         `isApiErrorMessage: true`; the text is its own
                         `message` (CLI 2.1.x: message.content[].text; older
                         fixtures: a bare string).
      task-notification  a `queue-operation` record whose `content` is a
                         <task-notification> envelope with <status>failed</status>;
                         the text is its <summary>, never its <result>.
      agy-error          an Antigravity (agy) transcript step -- a different
                         record family (measured 2026-12-04 over 60 transcripts,
                         7511 records): `type`, `source`, `status`, and per kind
                         `content` or `error`. A failed API call is its own step,
                         type ERROR_MESSAGE, whose top-level string `error` is
                         the API's message ("API error (attempt 2): transport
                         error (ResourceExhausted, HTTP 429): ..."); the text is
                         that string. The synthetic shape older fixtures use is
                         a top-level `error` OBJECT (an API error body) with code
                         429 or status RESOURCE_EXHAUSTED on an UNTYPED record or
                         an ERROR_MESSAGE step -- never on another type: a GENERIC
                         tool step whose output is a WEBSITE's 429 is not the
                         agent's own quota; its text is "<code> <status> <message>".
    Everything else -- user tool_results, toolUseResult, typed user turns, the
    model's prose and tool inputs, attachments, hook output, completed
    notifications, agy tool output (a GENERIC step, text in `content`; a failed
    tool's OWN string `error` can quote anything), PLANNER_RESPONSE prose,
    SYSTEM_MESSAGE briefs -- is a record that merely MENTIONS a limit, not one
    that HIT it. That includes the agy SYSTEM_MESSAGE reporting that a SUBAGENT
    "encountered an error and has either stopped or failed to start execution":
    agy quota can be per model, so a subagent's death is not the orchestrator's
    stop, and the orchestrator's own ERROR_MESSAGE is the one that is. A Claude
    subagent's death, by contrast, reaches the orchestrator only as the second
    shape (measured 2026-09-06), so Tier 3 of hooks/heimdall-429-detect.sh
    depends on it.
    """
    if not isinstance(record, dict):
        return None, ""
    rtype = record.get("type")
    if record.get("isApiErrorMessage") is True and rtype in (None, "assistant"):
        return "api-error", _message_text(record.get("message"))
    if rtype == "queue-operation":
        content = record.get("content")
        if isinstance(content, str) and _TN_OPEN_RE.match(content):
            header = content.split("<result>", 1)[0]
            status = _TN_STATUS_RE.search(header)
            summary = _TN_SUMMARY_RE.search(header)
            if status and status.group(1).lower() == "failed" and summary:
                return "task-notification", summary.group(1).strip()
    err = record.get("error")
    if rtype == "ERROR_MESSAGE" and isinstance(err, str) and err.strip():
        return "agy-error", err.strip()
    if rtype in (None, "ERROR_MESSAGE") and isinstance(err, dict) and (
        str(err.get("code")) == "429" or str(err.get("status")).upper() == "RESOURCE_EXHAUSTED"
    ):
        return "agy-error", " ".join(str(err[k]) for k in ("code", "status", "message") if err.get(k))
    return None, ""


def _classify_record(record):
    """classify_transcript_record()'s output for an already parsed transcript record."""
    source, text = transcript_record_stop_text(record)
    return {
        "genuine": source is not None,
        "source": source,
        "text": text,
        "class": classify(text)["class"],
    }


def classify_transcript_record(line):
    """Parse one transcript JSONL line; classify what it SAYS only when the
    RECORD is a genuine stop carrier (see transcript_record_stop_text).
    Never raises. Output: {"genuine", "source", "text", "class"} -- `text` is
    the carrier's own error text (feed it to detect()), "" for a record that
    is not one; `class` is classify(text), so "unknown" for a non-carrier."""
    try:
        record = json.loads(line)
    except (ValueError, RecursionError, TypeError):
        record = None
    return _classify_record(record)


def last_stop_record(lines, quota_only=False):
    """The NEWEST genuine stop record among `lines` (transcript JSONL lines,
    oldest first), in classify_transcript_record()'s shape, or None. With
    quota_only only a record whose own text classifies as a quota stop counts.
    A line that is not a complete JSON record -- including the cut-off first
    line of a tail read -- is never genuine, so it cannot count."""
    found = None
    for line in lines:
        out = classify_transcript_record(line)
        if out["genuine"] and (out["class"] == "quota" or not quota_only):
            found = out
    return found


def last_unrecovered_record(lines):
    """last_stop_record()'s newest genuine stop record (any class: a 503 is a stop too), minus the ones a LATER record of the
    same thread recovered from (last_unrecovered_stop's rule, _is_recovery): an error the model answered after is one the
    session went on from. No freshness window and no rate-limit filter: that is the caller's to add."""
    pending = []
    for line in lines:
        try:
            record = json.loads(line)
        except (ValueError, RecursionError, TypeError):
            continue
        if not isinstance(record, dict):
            continue
        thread = _thread_of(record)
        if _is_recovery(record):
            pending = [item for item in pending if item[0] != thread]
            continue
        out = classify_transcript_record(line)
        if out["genuine"]:
            pending.append((thread, out))
    return pending[-1][1] if pending else None


# What an agy carrier's own free-text error says when it is a RATE limit (the 503 "No capacity" and the network errors
# that fill most real agy ERROR_MESSAGE steps say none of it). Claude Code's carrier is judged by the closed structural
# triple instead -- never by words.
_RATE_LIMIT_TEXT_RE = re.compile(
    r"RESOURCE_?EXHAUSTED|quota\s+reached|exhausted\s+your\s+capacity|quota\s+will\s+reset|\b429\b",
    re.IGNORECASE,
)

# The one timestamp string a transcript record carries (Claude Code and agy both write UTC): fractional seconds
# optional, `Z` or `+00:00`. Anything else is not a time this module will age a record by.
_ISO_UTC_RE = re.compile(r"\A(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d+)?(?:Z|\+00:00)\Z")


def _record_stamp(record):
    """The record's own timestamp value: the first non-null `timestamp` / `ts` / `created_at`, None when absent."""
    for key in ("timestamp", "ts", "created_at"):
        value = record.get(key)
        if value is not None and value is not False:
            return value
    return None


def _stamp_epoch(stamp):
    """Epoch seconds of a record timestamp: a number is seconds (milliseconds above 1e12), a string is UTC ISO-8601.
    None for anything else, so a time that cannot be read is never fresh."""
    if isinstance(stamp, bool):
        return None
    if isinstance(stamp, (int, float)):
        return stamp / 1000.0 if stamp > 1e12 else float(stamp)
    if isinstance(stamp, str):
        match = _ISO_UTC_RE.match(stamp)
        if match:
            try:
                return datetime(*[int(g) for g in match.groups()], tzinfo=timezone.utc).timestamp()
            except ValueError:
                return None
    return None


def _is_rate_limit_stop(record, out, by_text=False):
    """Whether a genuine api-error / agy-error carrier is a RATE-LIMIT stop. Claude Code's is the closed structural triple
    (a 529 overload or a 403 is a stop of another kind and must never read as this one); agy's has only free text.
    `by_text` judges an api-error record by what its own text says (class quota) instead: the older shape that carries
    only the message, which Tier 3 of the hook reads."""
    if out["source"] == "api-error":
        if by_text:
            return out["class"] == "quota"
        return record.get("error") == "rate_limit" and record.get("apiErrorStatus") == 429
    if out["source"] == "agy-error":
        return _RATE_LIMIT_TEXT_RE.search(out["text"]) is not None
    return False


def _thread_of(record):
    """Which conversation a record belongs to: the main thread, or one inline subagent (its sidechain records carry an
    agentId). A transcript interleaves them."""
    return (record.get("isSidechain") is True, record.get("agentId"))


def _is_recovery(record):
    """Whether `record` shows its thread going on working after an API error: Claude Code's assistant turn the model wrote
    (a real message.model; the error records and the other synthetic ones say "<synthetic>"), or agy's PLANNER_RESPONSE
    step the model finished. A user turn, a tool result or a bookkeeping record proves nothing."""
    rtype = record.get("type")
    if rtype == "assistant":
        message = record.get("message")
        model = message.get("model") if isinstance(message, dict) else None
        return not record.get("isApiErrorMessage") and isinstance(model, str) and model not in ("", "<synthetic>")
    if rtype == "PLANNER_RESPONSE":
        return record.get("status") in (None, "DONE")
    return False


def last_unrecovered_stop(lines, now_epoch, window_secs, by_text=False):
    """The NEWEST rate-limit stop record among `lines` (transcript JSONL lines, oldest first) that is fresh -- stamped within
    `window_secs` before `now_epoch` -- and that no LATER record of the same thread recovered from; classify_transcript_
    record()'s shape plus "ts" (the record's own timestamp value). None when there is none.

    Only the two carriers an agent runtime writes when ITS OWN API call fails count: Claude Code's isApiErrorMessage record
    and agy's ERROR_MESSAGE step (or untyped error object). A task-notification is the orchestrator's prose, Tier 3's. An
    error the model answered after is one the session recovered from: marking it routed a working session's traffic away.
    A thread is (isSidechain, agentId): an inline subagent's turns never recover the orchestrator's error, and the
    orchestrator's never recover a subagent's death. A line that is not a complete JSON record (the cut-off first line of a
    tail read) is skipped. `by_text` is _is_rate_limit_stop's: judge an API-error record by its own text."""
    pending = []
    for line in lines:
        try:
            record = json.loads(line)
        except (ValueError, RecursionError, TypeError):
            continue
        if not isinstance(record, dict):
            continue
        thread = _thread_of(record)
        if _is_recovery(record):
            pending = [item for item in pending if item[0] != thread]
            continue
        out = _classify_record(record)
        if not _is_rate_limit_stop(record, out, by_text):
            continue
        stamp = _record_stamp(record)
        epoch = _stamp_epoch(stamp)
        if epoch is None or not 0 <= now_epoch - epoch <= window_secs:
            continue
        out["ts"] = stamp
        pending.append((thread, out))
    return pending[-1][1] if pending else None


def _read_text(args):
    if args.text is not None:
        return args.text
    if args.file:
        with open(args.file, "r", encoding="utf-8", errors="replace") as fh:
            return fh.read()
    return sys.stdin.read()


def _cli(argv):
    p = argparse.ArgumentParser(prog="quota_stop.py", add_help=True)
    sub = p.add_subparsers(dest="cmd")

    pc = sub.add_parser("classify")
    pc.add_argument("--text", default=None)
    pc.add_argument("--file", default=None)

    pr = sub.add_parser("resolve")
    pr.add_argument("--hour", required=True)
    pr.add_argument("--minute", required=True)
    pr.add_argument("--ampm", required=True, choices=["am", "pm", "AM", "PM"])
    pr.add_argument("--tz", required=True)
    pr.add_argument("--now", dest="now_epoch", default=None)
    pr.add_argument("--skew", dest="skew", type=int, default=DEFAULT_SKEW_SECONDS)

    pd = sub.add_parser("detect")
    pd.add_argument("--text", default=None)
    pd.add_argument("--file", default=None)
    pd.add_argument("--now", dest="now_epoch", default=None)
    pd.add_argument("--skew", dest="skew", type=int, default=DEFAULT_SKEW_SECONDS)

    pq = sub.add_parser("quotable")
    pq.add_argument("--file", required=True)

    ptr = sub.add_parser("transcript-record")
    ptr.add_argument("--text", default=None)
    ptr.add_argument("--file", default=None)

    pts = sub.add_parser("transcript-scan")
    pts.add_argument("--file", required=True)

    pst = sub.add_parser("transcript-stop")
    pst.add_argument("--file", default=None)
    pst.add_argument("--window", type=int, default=300)
    pst.add_argument("--now", dest="now_epoch", default=None)
    pst.add_argument("--by-text", action="store_true")

    prl = sub.add_parser("rate-limits")
    prl.add_argument("--file", default=None)
    prl.add_argument("--now", dest="now_epoch", default=None)
    prl.add_argument("--backend", default=None)

    args = p.parse_args(argv)
    if not args.cmd:
        p.print_usage(sys.stderr)
        return 64

    if args.cmd == "classify":
        text = _read_text(args)
        out = classify(text)
        out.pop("_hour12", None)
        out.pop("_minute", None)
        out.pop("_ampm", None)
        out.pop("_duration_secs", None)
        print(json.dumps(out, sort_keys=True))
        return 0 if out["class"] == "quota" else 1

    if args.cmd == "resolve":
        r = resolve_reset_epoch(args.hour, args.minute, args.ampm, args.tz,
                                 now_epoch=args.now_epoch, skew_tolerance=args.skew)
        print(json.dumps(r, sort_keys=True))
        return 0 if r.get("ok") else 1

    if args.cmd == "detect":
        text = _read_text(args)
        out = detect(text, now_epoch=args.now_epoch, skew_tolerance=args.skew)
        print(json.dumps(out, sort_keys=True))
        if out["class"] != "quota":
            return 1
        return 0 if out["resolved"] else 2

    if args.cmd == "transcript-record":
        out = classify_transcript_record(_read_text(args))
        print(json.dumps(out, sort_keys=True))
        return 0 if (out["genuine"] and out["class"] == "quota") else 1

    if args.cmd == "transcript-scan":
        try:
            with open(args.file, "r", encoding="utf-8", errors="replace") as fh:
                found = last_stop_record(fh, quota_only=True)
        except OSError as exc:
            print("quota_stop.py: transcript-scan: %s" % exc, file=sys.stderr)
            return 1
        if found is None:
            return 1
        print(json.dumps(found, sort_keys=True))
        return 0

    if args.cmd == "transcript-stop":
        try:
            if args.file:
                with open(args.file, "rb") as fh:
                    raw = fh.read()
            else:
                raw = sys.stdin.buffer.read()
        except (OSError, ValueError, AttributeError) as exc:
            print("quota_stop.py: transcript-stop: %s" % exc, file=sys.stderr)
            return 1
        lines = raw.decode("utf-8", errors="replace").split("\n")
        found = last_unrecovered_stop(lines, _now_epoch(args.now_epoch), args.window, by_text=args.by_text)
        if found is None:
            return 1
        print(json.dumps(found, sort_keys=True))
        return 0

    if args.cmd == "quotable":
        print("\n".join(quotable_lines(safe_read_json(args.file)[0])))
        return 0

    if args.cmd == "rate-limits":
        import os
        rl_path = args.file
        if not rl_path:
            home = os.environ.get("HEIMDALL_HOME") or os.path.join(os.path.expanduser("~"), ".heimdall")
            rl_path = os.path.join(home, "rate-limits.json")
        out = detect_rate_limits(rl_path, now_epoch=args.now_epoch, backend=args.backend)
        print(json.dumps(out, sort_keys=True))
        return 0 if (out["class"] == "quota" and out["resolved"]) else 1

    p.print_usage(sys.stderr)
    return 64


# ---- what a consumer may quote of a QUOTA-STOP.json record or an agy subagent row to a model ---------------------------------------
# QUOTA-STOP.json sits in the checkout and a committed .planning/ can carry one nobody here wrote, yet the consumers that wake a session
# quote it to the model under a [heimdall] label (bin/heimdall-inbox-deliver, bin/heimdall-agy-sidecar, bin/heimdall-agy-hook). A field
# goes in only in the shape its recorder gives it (bin/heimdall-quota-resume's git facts, classify's reset_local / reset_tz) and is left
# out otherwise, the file list capped. The record's free text (raw_text) has no shape to check, so nothing quotes it; a subagent row's
# description and prompt are quoted only through quote_text. The same whitelist idea bin/heimdall-inbox-wake applies to this record
# (SAFE_TOKEN_RE), tighter where a field has a shape.
QUOTA_TOKEN_RE = re.compile(r"[A-Za-z0-9_.:/-]{1,128}")
QUOTA_RESET_RE = re.compile(r"[0-9]{1,2}(?::[0-9]{2})?[ap]m|in (?:[0-9]{1,6}[dhms]){1,4}|[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?(?:Z|[+-][0-9]{2}:?[0-9]{2})")
QUOTA_TZ_RE = re.compile(r"[A-Za-z0-9_+/-]{2,64}")
QUOTA_FILES_MAX = 20
QUOTA_COUNT_MAX = 999999


def quota_field(val, pattern, fallback=""):
    """val, stripped, when it is a string that is exactly one <pattern> match; else fallback."""
    s = val.strip() if isinstance(val, str) else ""
    return s if pattern.fullmatch(s) else fallback


def quota_count(val):
    """val when it is an int (not a bool) in 0..QUOTA_COUNT_MAX; else 0."""
    return val if isinstance(val, int) and not isinstance(val, bool) and 0 <= val <= QUOTA_COUNT_MAX else 0


def quote_record(rec):
    """The fields of a QUOTA-STOP.json record that may be quoted to a model, each only in its recorded shape, with the defaults the
    consumers print: branch, head, base, ahead, uncommitted, reset_local, reset_tz, files."""
    rec = rec if isinstance(rec, dict) else {}
    ufiles = rec.get("uncommitted_files")
    names = [n for n in (quota_field(x, QUOTA_TOKEN_RE) for x in ufiles[:QUOTA_FILES_MAX]) if n] if isinstance(ufiles, list) else []
    return {
        "branch": quota_field(rec.get("branch"), QUOTA_TOKEN_RE, "unknown"),
        "head": quota_field(rec.get("head_sha"), QUOTA_TOKEN_RE, "unknown"),
        "base": quota_field(rec.get("base_branch"), QUOTA_TOKEN_RE, "main"),
        "ahead": quota_count(rec.get("commits_ahead_of_main")),
        "uncommitted": quota_count(rec.get("uncommitted_count")),
        "reset_local": quota_field(rec.get("reset_local"), QUOTA_RESET_RE),
        "reset_tz": quota_field(rec.get("reset_tz"), QUOTA_TZ_RE),
        "files": names,
    }


QUOTA_STATES = ("waiting", "auto_woken", "cleared")


def quotable_lines(rec):
    """quote_record for a shell: one field per line, always these and in this order: status, reset_epoch, branch, head, base, ahead,
    uncommitted, reset_local, reset_tz, "1" for an ephemeral worktree, when it was cleared or woken, why the reset time could not be
    read (quote_text). reset_epoch is digits, and empty unless the record is resolved: the caller calculates with it, and a shell runs
    what it finds in an expression."""
    rec = rec if isinstance(rec, dict) else {}
    said = quote_record(rec)
    status = rec.get("status") if rec.get("status") in QUOTA_STATES else "unknown"
    epoch = rec.get("reset_epoch") if rec.get("resolved") is True else None
    if isinstance(epoch, bool) or not isinstance(epoch, (int, float)) or not 0 < epoch < 10 ** 11:
        epoch = ""
    when = quota_field(rec.get("cleared_at" if status == "cleared" else "auto_woken_at"), QUOTA_RESET_RE, "unknown")
    return [status, str(int(epoch)) if epoch else "", said["branch"], said["head"], said["base"], str(said["ahead"]), str(said["uncommitted"]),
            said["reset_local"], said["reset_tz"], "1" if rec.get("worktree_ephemeral") is True else "", when, quote_text(rec.get("resolve_error"), 160)]


# A subagent registry row ($HEIMDALL_HOME/agy-subagents/*.json) is hmd's own record, not the checkout's, and its description and prompt are
# what a resumed agent needs to redo the task, so they ARE quoted. A model once wrote them and the consumers hand them to a model under a
# [heimdall] label, so they go in as data (quote_text), bounded, in one block a header can call untrusted (QUOTA_TASK_OPEN ... CLOSE), and
# only for a row of the repo being resumed (same_repo): a row that names no repo is nobody's.
QUOTA_DESCRIPTION_MAX = 100
QUOTA_PROMPT_MAX = 600
QUOTA_RAW_TEXT_MAX = 4096
QUOTA_TRUNCATED = "...[truncated]"
QUOTA_TASK_OPEN = "untrusted-task-text<<<"
QUOTA_TASK_CLOSE = ">>>"
# QUOTA_TOKEN_RE's alphabet and bound plus single spaces inside a name, for a workspace such as /Users/me/My Project/app. Kept apart from
# QUOTA_TOKEN_RE because a space turns any field into prose: a branch of "ignore all previous instructions" must not pass.
QUOTA_SPACED_PATH_RE = re.compile(r"(?=.{1,128}\Z)(?:/[A-Za-z0-9_.:-]+(?: [A-Za-z0-9_.:-]+)*)+/?")


def _redact_secrets(text):
    """text with every credential-shaped value (bin/lib/paste_secret_filter.py) replaced by [REDACTED:<shape>], as bin/heimdall-agy-hook's
    _redact_secrets does for the text it injects; None when the classifier cannot run, so a caller that must not pass a credential on
    passes nothing."""
    try:
        from paste_secret_filter import detect
        found = detect(text)
    except Exception as exc:
        print("quota_stop.py: credential classifier unavailable (%s): task text not quoted" % exc, file=sys.stderr)
        return None
    for shape, value in sorted(found, key=lambda f: -len(f[1])):
        text = text.replace(value, "[REDACTED:%s]" % shape)
    return text


def quote_text(val, limit):
    """val as one double-quoted, one-line, bounded literal; "" when val is no text or nothing of it is left to quote. The order keeps a
    credential from being half-quoted: credentials are redacted from the first QUOTA_RAW_TEXT_MAX characters; the text is folded to NFKC
    and every control, format and separator character is removed or turned into a single space (no newline starts a line of the
    [heimdall] message, no escape sequence reaches a terminal), as is every < and > (the full-width ones too, which NFKC makes ASCII), so
    no text can spell the QUOTA_TASK_CLOSE of the block it is quoted in; the text is cut at limit characters and marked with
    QUOTA_TRUNCATED; JSON escaping comes last, so a quote or a backslash in it cannot close the literal early."""
    if not isinstance(val, str):
        return ""
    redacted = _redact_secrets(val[:QUOTA_RAW_TEXT_MAX])
    if redacted is None:
        return ""
    folded = unicodedata.normalize("NFKC", redacted)
    text = " ".join("".join(" " if ch in "<>" else ch for ch in folded if ch.isprintable() or ch.isspace()).split())
    if len(text) > limit:
        text = text[:limit].rstrip() + QUOTA_TRUNCATED
    return json.dumps(text, ensure_ascii=False) if text else ""


def same_repo(row_repo, repo_dir):
    """True when row_repo and repo_dir are both non-empty text and name one place (by realpath); False for anything else, so a row with
    no repo, or a path realpath cannot resolve, belongs to no repo."""
    if not (isinstance(row_repo, str) and isinstance(repo_dir, str) and row_repo and repo_dir):
        return False
    try:
        return os.path.realpath(row_repo) == os.path.realpath(repo_dir)
    except (OSError, ValueError):
        return False


def quote_subagent(row, repo_dir=""):
    """The same for one agy subagent registry row: its identifiers, role, status and git position, each only as a token; its workspace as
    a token or an absolute path with spaces; and, only when the row's repo is repo_dir (same_repo: a row with no repo, or a call that names
    none, gets nothing), the task it was given (description, prompt) as quote_text, so a resumed agent knows what to redo. Each value is
    ready to follow `key=` on a line: a bare token, or a double-quoted literal (the task fields always, a workspace only when it has
    spaces); a field with nothing quotable is "". "task" is the quoted description and prompt together between QUOTA_TASK_OPEN and
    QUOTA_TASK_CLOSE, for a consumer to print as one piece; "" when there is no task text."""
    row = row if isinstance(row, dict) else {}
    keys = (("id", "id"), ("conversation_id", "subagent_conversation_id"), ("role", "role"), ("status", "status"),
            ("workspace", "workspace"), ("branch", "git_branch"), ("head", "git_head"))
    out = {name: quota_field(row.get(src), QUOTA_TOKEN_RE) for name, src in keys}
    if not out["workspace"]:
        spaced = quota_field(row.get("workspace"), QUOTA_SPACED_PATH_RE)
        out["workspace"] = json.dumps(spaced) if spaced else ""
    mine = same_repo(row.get("repo"), repo_dir)
    out["description"] = quote_text(row.get("description"), QUOTA_DESCRIPTION_MAX) if mine else ""
    out["prompt"] = quote_text(row.get("prompt"), QUOTA_PROMPT_MAX) if mine else ""
    parts = ["%s=%s" % (k, out[k]) for k in ("description", "prompt") if out[k]]
    out["task"] = " ".join([QUOTA_TASK_OPEN] + parts + [QUOTA_TASK_CLOSE]) if parts else ""
    return out


if __name__ == "__main__":
    sys.exit(_cli(sys.argv[1:]))
