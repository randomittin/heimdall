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

CLI (invoked by bin/heimdall-quota-resume; also directly unit-testable)
    classify    read text from --text/--file/stdin, print JSON classification,
                exit 0=quota 1=unknown 64=usage error
    resolve     resolve an explicit H:MM am/pm + tz to an absolute epoch,
                exit 0=ok 1=failed(unknown tz / out-of-range time) 64=usage
    detect      classify + (if quota) resolve, in one call — what
                bin/heimdall-quota-resume record actually uses.
                exit 0=quota+resolved 1=unknown 2=quota but unresolved
                64=usage error

Nothing here touches git, the filesystem (beyond reading --file), or the
network. Pure text in, JSON out.
"""

import argparse
import json
import re
import sys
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


def detect_rate_limits(path, now_epoch=None):
    """Inspect a normalized rate-limits.json snapshot for an active 5h exhaustion.

    Requires five_hour.used_percentage >= 99.0 and resets_at > now_epoch.
    Returns a detect-shaped dict with class='quota' & resolved=True, else 'unknown'.
    """
    if now_epoch is None:
        now_i = int(datetime.now(timezone.utc).timestamp())
    else:
        try:
            now_i = int(float(now_epoch))
        except (TypeError, ValueError, OSError):
            now_i = int(datetime.now(timezone.utc).timestamp())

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
    try:
        with open(path, "r", encoding="utf-8") as fh:
            payload = json.load(fh)
    except Exception:
        return unknown
    if not isinstance(payload, dict):
        return unknown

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

    prl = sub.add_parser("rate-limits")
    prl.add_argument("--file", default=None)
    prl.add_argument("--now", dest="now_epoch", default=None)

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

    if args.cmd == "rate-limits":
        import os
        rl_path = args.file
        if not rl_path:
            home = os.environ.get("HEIMDALL_HOME") or os.path.join(os.path.expanduser("~"), ".heimdall")
            rl_path = os.path.join(home, "rate-limits.json")
        out = detect_rate_limits(rl_path, now_epoch=args.now_epoch)
        print(json.dumps(out, sort_keys=True))
        return 0 if (out["class"] == "quota" and out["resolved"]) else 1

    p.print_usage(sys.stderr)
    return 64


if __name__ == "__main__":
    sys.exit(_cli(sys.argv[1:]))
