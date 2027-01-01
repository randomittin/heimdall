#!/usr/bin/env python3
"""companion_ui_panels.py -- job panels for `hmd ui` (PLAN-companion-ui.md, Decision 6, Wave 4).

A job (any hmd agent, or hmd itself) publishes ONE JSON file per concern under
<repo>/.heimdall/ui/panels/<id>.json and the static page renders it from a CLOSED
type set with zero job-supplied code. This module is the single place the
contract lives -- the `hmd ui panel` CLI (the __main__ block) and the server
(sentinels/hmd-ui.py) both import it, so the type set, every size cap, the
secret scrub and the atomic-write rule cannot drift between writer and reader.

Panel file schema (exactly Decision 6):
    {"id": str, "title": str, "type": <PANEL_TYPES>, "data": {...},
     "refresh_s": int?, "updated_at": float}

`source` -- a job-supplied shell command the server would run on refresh -- is
REJECTED outright, never deferred: whoever can write a file under
.heimdall/ui/panels/ (any coding agent with repo access) would otherwise gain
unattended, timer-driven code execution as the operator's own user. A panel is
data, never code; the presence of the key fails the WHOLE panel.

Secret scrub: `secret_shaped()` below is bin/heimdall-activity's own regex family
(bin/heimdall-activity:167-179, `secret_shaped`/`reject_if_secret`) ported line
for line -- the same gitleaks-pattern-plus-assigned-credential-shape check that
already gates the git-tracked activity record. It is run over the title and every
string leaf inside `data`; a hit refuses the whole panel (reject, never truncate:
a truncated secret is still a leak). Numeric x/y values are never scanned.

Atomic write: a temp file beside the panel, then a rename, by hmd_nofollow_write (the
repository controls the way there, so never through a link), with an age-first orphan
reaper that never touches the live `.json`.

Stdlib only (json, re, os, time, math, stat) -- Decision 1's zero-toolchain posture.
"""
import argparse
import json
import math
import os
import re
import stat
import subprocess
import sys
import time

PANEL_TYPES = ("kv", "table", "number", "timeseries", "bars", "markdown", "log-tail")
MAX_FILE_BYTES = 65536        # per panel file, checked before read AND before write
MAX_TITLE_CHARS = 120         # mirrors bin/heimdall-activity's SCRUB_MAX=120
MAX_STRING_CHARS = 500        # per string leaf inside data
MAX_CHAT_LINE_CHARS = 8000    # per line of the `chat` log-tail: whole messages, "HH:MM role " head included (hmdapp guards.ts)
CHAT_PANEL_ID = "chat"        # the one panel MAX_CHAT_LINE_CHARS applies to: the app applies it by id AND type log-tail
MAX_LIST_ITEMS = 200          # per list (rows, points-per-series, lines) -- read_feed(limit=200)
MAX_SERIES = 6                # dataviz: fixed categorical hue order, never a 7th generated hue
MAX_COLUMNS = 32              # a table wider than this is not a dashboard tile
MAX_PANELS = 64               # total panels served; the directory is data, not a free store
PANEL_TTL_SECONDS = 86400     # 24h: an abandoned job's tile is reaped on the next poll
STALE_FLOOR_S = 30
STALE_MULTIPLIER = 3
TMP_ORPHAN_AGE_S = 120        # matches bin/heimdall-presence _ROSTER_TMP_ORPHAN_AGE_S
ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
NUMBER_FORMATS = ("count", "duration_s", "bytes", "percent")
PANELS_REL = os.path.join(".heimdall", "ui", "panels")
GIT_TIMEOUT_S = 3
# Panels hmd publishes itself (bin/lib/companion_ui_publish.py, run by `hmd ui`): one writer per file, so `panel set`
# refuses them -- a second writer either lost its write on the next tick or, until then, hid running agents from the phone.
NATIVE_PANEL_IDS = ("agents", "chat", "hmd-question")
NATIVE_PANELS_OFF_ENV = "HMD_UI_COMPANION_PANELS"   # =0 switches those publishers off (sentinels/hmd-ui.py): nothing owns the ids then

# -- bounded log-tail (serve-side only) -----------------------------------------
# write_panel()'s caps above (MAX_LIST_ITEMS/MAX_STRING_CHARS/MAX_FILE_BYTES) are
# UNCHANGED: a `panel set` that is over-cap is still refused whole (P20) -- good
# hygiene at the point of authorship. But read_panels() (-> /api/state, SSE, and
# the relay frames -- all three sourced from the same read path) must never
# blank out an entire log-tail panel just because content that reached disk by
# some OTHER route (not the CLI: e.g. hand-placed, or a producer other than
# `hmd ui panel set`) is wider than limits sized for short structured
# job-progress lines, not prose-heavy chat turns: losing 100% of a transcript
# because it is over-cap is worse than serving the newest slice with a visible
# "N older lines omitted" marker. So the server applies its OWN, wider bound to
# log-tail `lines` specifically, BEFORE validating -- length/line-count only.
# Every other invariant (closed type set, `source` rejection, secret scrub, the
# raw MAX_FILE_BYTES gate, MAX_TITLE_CHARS, MAX_SERIES, ...) is unaffected and
# still refuses the whole panel, at both write time and read time.
HMD_UI_LOG_TAIL_LINES = "HMD_UI_LOG_TAIL_LINES"   # env; default 200 (== MAX_LIST_ITEMS)
HMD_UI_LOG_TAIL_BYTES = "HMD_UI_LOG_TAIL_BYTES"   # env; default 65536 (== MAX_FILE_BYTES)
HMD_UI_LOG_LINE_MAX = "HMD_UI_LOG_LINE_MAX"       # env; default 2000 chars/line (8000 for the chat panel: see log_line_cap)
_LOG_TAIL_LINES_DEFAULT = 200
_LOG_TAIL_BYTES_DEFAULT = 65536
_LOG_LINE_MAX_DEFAULT = 2000

# ── secret scrub: bin/heimdall-activity:167-179, ported regex for regex ───────
# Order and families are the activity record's own; a hit on ANY rejects the value.
_SECRET_RES = (
    # assigned-credential shape: key = long-opaque-RHS
    re.compile(r"(token|secret|password|passwd|pwd|api[_-]?key|apikey|access[_-]?key|auth|bearer|"
               r"credential|private[_-]?key)\s*[=:]\s*\S{16,}", re.IGNORECASE),
    re.compile(r"ghp_[A-Za-z0-9]{36}"),                     # GitHub PAT
    re.compile(r"gh[oprsu]_[A-Za-z0-9]{36}"),               # other GitHub tokens
    re.compile(r"AKIA[0-9A-Z]{16}"),                        # AWS access key id
    re.compile(r"sk_(live|test)_[A-Za-z0-9]{16,}"),         # Stripe secret
    re.compile(r"xox[baprs]-[A-Za-z0-9-]{10,}"),            # Slack token
    re.compile(r"-----BEGIN[ A-Z]*PRIVATE KEY-----"),       # PEM key
    re.compile(r"eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"),  # JWT
)


def secret_shaped(v):
    """True when `v` matches bin/heimdall-activity's secret_shaped() pattern family.
    The activity record's >SCRUB_MAX length rule is NOT ported: panel leaf length
    is governed by MAX_STRING_CHARS (500) and checked separately."""
    if not isinstance(v, str):
        return False
    return any(rx.search(v) for rx in _SECRET_RES)


class PanelError(ValueError):
    """A panel failed validation. The message names the field, never the value."""


# ── leaf checks ──────────────────────────────────────────────────────────────
def _is_num(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)


def _check_str(v, field, max_chars=MAX_STRING_CHARS):
    if not isinstance(v, str):
        raise PanelError("%s must be a string" % field)
    if len(v) > max_chars:
        raise PanelError("%s exceeds %d characters" % (field, max_chars))
    if secret_shaped(v):
        raise PanelError("%s looks like it carries a secret/credential (bin/heimdall-activity "
                         "secret_shaped family); panel refused, nothing written" % field)
    return v


def _check_scalar(v, field):
    """A cell/value leaf: string (scrubbed), finite number, bool or null."""
    if isinstance(v, str):
        return _check_str(v, field)
    if v is None or isinstance(v, bool) or _is_num(v):
        return v
    raise PanelError("%s must be a string, number, boolean or null" % field)


def _check_list(v, field, cap=MAX_LIST_ITEMS):
    if not isinstance(v, list):
        raise PanelError("%s must be a list" % field)
    if len(v) > cap:
        raise PanelError("%s has %d items, cap is %d" % (field, len(v), cap))
    return v


def _check_keys(obj, allowed, field):
    if not isinstance(obj, dict):
        raise PanelError("%s must be an object" % field)
    if "source" in obj:
        raise PanelError("%s carries a `source` key; a job-supplied command is an RCE surface and "
                         "is rejected outright (Decision 6) -- publish the numbers, not a command" % field)
    extra = sorted(k for k in obj if k not in allowed)
    if extra:
        raise PanelError("%s has unknown key(s): %s" % (field, ", ".join(extra)))


def _check_points(x, y, field):
    _check_list(x, field + ".x")
    _check_list(y, field + ".y")
    if len(x) != len(y):
        raise PanelError("%s: x and y must have the same length" % field)
    for i, v in enumerate(x):
        if isinstance(v, str):
            _check_str(v, "%s.x[%d]" % (field, i))
        elif not _is_num(v):
            raise PanelError("%s.x[%d] must be a string or finite number" % (field, i))
    for i, v in enumerate(y):
        if not _is_num(v):
            raise PanelError("%s.y[%d] must be a finite number" % (field, i))


def _check_series(series, field):
    _check_list(series, field, cap=MAX_SERIES)
    if not series:
        raise PanelError("%s must not be empty" % field)
    for i, s in enumerate(series):
        sf = "%s[%d]" % (field, i)
        _check_keys(s, ("name", "x", "y"), sf)
        _check_str(s.get("name", ""), sf + ".name")
        _check_points(s.get("x"), s.get("y"), sf)


# ── per-type data validators ─────────────────────────────────────────────────
def _validate_kv(data):
    _check_keys(data, ("rows",), "data")
    rows = _check_list(data.get("rows"), "data.rows")
    for i, row in enumerate(rows):
        if not isinstance(row, list) or len(row) != 2:
            raise PanelError("data.rows[%d] must be a [label, value] pair" % i)
        _check_str(row[0], "data.rows[%d][0]" % i)
        _check_scalar(row[1], "data.rows[%d][1]" % i)


def _validate_table(data):
    _check_keys(data, ("columns", "rows"), "data")
    cols = _check_list(data.get("columns"), "data.columns", cap=MAX_COLUMNS)
    if not cols:
        raise PanelError("data.columns must not be empty")
    for i, c in enumerate(cols):
        _check_str(c, "data.columns[%d]" % i)
    rows = _check_list(data.get("rows"), "data.rows")
    for i, row in enumerate(rows):
        if not isinstance(row, list) or len(row) != len(cols):
            raise PanelError("data.rows[%d] must have exactly %d cells" % (i, len(cols)))
        for j, cell in enumerate(row):
            _check_scalar(cell, "data.rows[%d][%d]" % (i, j))


def _validate_number(data):
    _check_keys(data, ("value", "delta", "format"), "data")
    if "value" not in data:
        raise PanelError("data.value is required")
    v = data["value"]
    if isinstance(v, str):
        _check_str(v, "data.value")
    elif not _is_num(v):
        raise PanelError("data.value must be a number or string")
    if "delta" in data and data["delta"] is not None and not _is_num(data["delta"]):
        raise PanelError("data.delta must be a finite number")
    if "format" in data and data["format"] is not None and data["format"] not in NUMBER_FORMATS:
        raise PanelError("data.format must be one of %s" % "|".join(NUMBER_FORMATS))


def _validate_timeseries(data):
    if not isinstance(data, dict):
        raise PanelError("data must be an object")
    if "series" in data:
        _check_keys(data, ("series",), "data")
        _check_series(data["series"], "data.series")
        return
    _check_keys(data, ("x", "y"), "data")
    _check_points(data.get("x"), data.get("y"), "data")


def _validate_bars(data):
    if not isinstance(data, dict):
        raise PanelError("data must be an object")
    if "series" in data:
        _check_keys(data, ("series",), "data")
        _check_series(data["series"], "data.series")
        return
    _check_keys(data, ("labels", "values"), "data")
    labels = _check_list(data.get("labels"), "data.labels")
    values = _check_list(data.get("values"), "data.values")
    if len(labels) != len(values):
        raise PanelError("data: labels and values must have the same length")
    for i, v in enumerate(labels):
        _check_str(v, "data.labels[%d]" % i)
    for i, v in enumerate(values):
        if not _is_num(v):
            raise PanelError("data.values[%d] must be a finite number" % i)


def _validate_markdown(data):
    _check_keys(data, ("text",), "data")
    _check_str(data.get("text"), "data.text")


def _log_tail_env_int(name, default):
    """Read `name` fresh from the environment on every call (never cached at
    import time), so a test -- or an operator -- can retune a running server's
    next read without a restart. Malformed or non-positive values fall back to
    `default` rather than raising: this bound is a resilience feature, so a bad
    env var must never crash a read."""
    raw = os.environ.get(name)
    if raw is None:
        return default
    try:
        v = int(raw)
    except ValueError:
        return default
    return v if v > 0 else default


def _cut_line(line, max_chars):
    """Cut `line` to exactly `max_chars` characters, the last being an
    ellipsis, when it is longer; returned unchanged otherwise. Never raises:
    `max_chars` <= 0 (unreachable via the env reader above, but not via a
    direct call) degrades to an empty string rather than a negative slice."""
    if max_chars <= 0:
        return ""
    if len(line) <= max_chars:
        return line
    return line[:max_chars - 1] + "…"


def bound_log_tail(lines, max_lines=None, max_bytes=None, max_line_chars=None):
    """Bound a log-tail's `lines` for SERVING -- never for publish-time
    validation, which stays exactly as strict as before (write_panel() never
    calls this). Any bound left None is read fresh from its HMD_UI_LOG_TAIL_*
    env var. Applies, in order: (1) a per-line character cut, oldest content
    kept, a trailing ellipsis marks a cut line; (2) a trim from the OLD end
    (the front of the list) on whole-line boundaries -- never mid-line --
    until BOTH the line-count and UTF-8-byte-total budgets are satisfied.
    Returns (bounded_lines, dropped_count); dropped_count is 0 when nothing
    was cut, so a caller adds `truncated`/`dropped_lines` only when something
    really happened -- an untouched small log stays byte-identical."""
    if max_lines is None:
        max_lines = _log_tail_env_int(HMD_UI_LOG_TAIL_LINES, _LOG_TAIL_LINES_DEFAULT)
    if max_bytes is None:
        max_bytes = _log_tail_env_int(HMD_UI_LOG_TAIL_BYTES, _LOG_TAIL_BYTES_DEFAULT)
    if max_line_chars is None:
        max_line_chars = _log_tail_env_int(HMD_UI_LOG_LINE_MAX, _LOG_LINE_MAX_DEFAULT)
    cut = [_cut_line(ln, max_line_chars) if isinstance(ln, str) else ln for ln in lines]
    kept = []
    total_bytes = 0
    for ln in reversed(cut):
        ln_bytes = len(ln.encode("utf-8")) if isinstance(ln, str) else 0
        if len(kept) >= max_lines or total_bytes + ln_bytes > max_bytes:
            break
        kept.append(ln)
        total_bytes += ln_bytes
    kept.reverse()
    return kept, len(cut) - len(kept)


def log_line_cap(pid):
    """The most characters one line of the log-tail panel `pid` may carry at write time. The `chat`
    panel's lines are whole messages, so they get MAX_CHAT_LINE_CHARS -- the one exception to P17,
    which the phone app's guard applies to that id alone; every other log-tail's lines are P17's
    MAX_STRING_CHARS."""
    return MAX_CHAT_LINE_CHARS if pid == CHAT_PANEL_ID else MAX_STRING_CHARS


def _validate_log_tail(data, max_line_chars=MAX_STRING_CHARS, max_lines=MAX_LIST_ITEMS):
    _check_keys(data, ("lines", "truncated", "dropped_lines"), "data")
    lines = _check_list(data.get("lines"), "data.lines", cap=max_lines)
    for i, line in enumerate(lines):
        _check_str(line, "data.lines[%d]" % i, max_chars=max_line_chars)
    if "truncated" in data and not isinstance(data["truncated"], bool):
        raise PanelError("data.truncated must be a boolean")
    if "dropped_lines" in data:
        dl = data["dropped_lines"]
        if isinstance(dl, bool) or not isinstance(dl, int) or dl < 0:
            raise PanelError("data.dropped_lines must be a non-negative integer")


_VALIDATORS = {
    "kv": _validate_kv,
    "table": _validate_table,
    "number": _validate_number,
    "timeseries": _validate_timeseries,
    "bars": _validate_bars,
    "markdown": _validate_markdown,
}   # log-tail is dispatched in validate_panel: its line cap depends on the panel's id


def validate_panel(obj, log_tail_bounds=None):
    """Enforce the whole Decision 6 contract on a decoded panel object. Returns a
    normalised copy {id, title, type, data, refresh_s, updated_at}; raises
    PanelError (message names the field, never the value) on the first violation.
    Nothing partial is ever honoured: one bad leaf rejects the whole panel.

    `log_tail_bounds` is an internal knob for the read path ONLY: when the type
    is log-tail and it is given, it overrides `_validate_log_tail`'s
    max_line_chars/max_lines (see bound_log_tail) so already-trimmed content
    validates against the SAME bound the trim used, rather than the stricter
    publish-time default. `write_panel()` never passes it -- every write-time
    caller keeps the original caps verbatim: MAX_LIST_ITEMS lines and
    log_line_cap(id) characters a line (MAX_STRING_CHARS, but MAX_CHAT_LINE_CHARS
    for the `chat` panel)."""
    if not isinstance(obj, dict):
        raise PanelError("panel must be a JSON object")
    if "source" in obj:
        raise PanelError("panel carries a `source` key: a job-supplied shell command the server would run "
                         "is an RCE surface (file-write privilege escalating to unattended code execution) "
                         "and is rejected outright, not deferred (Decision 6)")
    pid = obj.get("id")
    if not isinstance(pid, str) or not ID_RE.match(pid):
        raise PanelError("id must match ^[A-Za-z0-9_-]{1,64}$")
    title = obj.get("title")
    if not isinstance(title, str) or not title.strip():
        raise PanelError("title must be a non-empty string")
    _check_str(title, "title", max_chars=MAX_TITLE_CHARS)
    ptype = obj.get("type")
    if ptype not in PANEL_TYPES:
        raise PanelError("type must be one of %s (closed set; a job cannot add a rendering mode)"
                         % "|".join(PANEL_TYPES))
    data = obj.get("data")
    if not isinstance(data, dict):
        raise PanelError("data must be an object")
    if ptype == "log-tail":
        _validate_log_tail(data, **(log_tail_bounds or {"max_line_chars": log_line_cap(pid)}))
    else:
        _VALIDATORS[ptype](data)
    refresh_s = obj.get("refresh_s")
    if refresh_s is not None:
        if isinstance(refresh_s, bool) or not isinstance(refresh_s, (int, float)) or refresh_s < 0 \
                or not math.isfinite(refresh_s):
            raise PanelError("refresh_s must be a non-negative number")
        refresh_s = int(refresh_s)
    updated_at = obj.get("updated_at")
    if not _is_num(updated_at) or updated_at < 0:
        raise PanelError("updated_at must be a unix epoch number")
    return {"id": pid, "title": title, "type": ptype, "data": data,
            "refresh_s": refresh_s, "updated_at": float(updated_at)}


def stale_after(refresh_s):
    """Seconds after updated_at at which a panel greys out: max(refresh_s*3, 30)."""
    r = refresh_s if isinstance(refresh_s, (int, float)) and not isinstance(refresh_s, bool) else 0
    return max(r * STALE_MULTIPLIER, STALE_FLOOR_S)


# ── files ────────────────────────────────────────────────────────────────────
def panels_dir(root):
    return os.path.join(root, PANELS_REL)


def panel_path(root, pid):
    if not isinstance(pid, str) or not ID_RE.match(pid):
        raise PanelError("id must match ^[A-Za-z0-9_-]{1,64}$")
    return os.path.join(panels_dir(root), pid + ".json")


_TMP_RE = re.compile(r"^([A-Za-z0-9_-]{1,64})\.json\.(?:([0-9]+)\.tmp|tmp-[0-9a-f]{8})$")


def _pid_alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except (OSError, OverflowError):
        return True
    return True


def _reap_orphan_tmps(d, now=None):
    """Remove the temp files a crashed writer left behind: `<id>.json.<pid>.tmp`, and
    write_panel's own `<id>.json.tmp-<8 hex>`, which names no process. Age is the
    primary discriminator (a real writer opens, dumps and renames in one breath);
    the pid liveness check only guards the window under TMP_ORPHAN_AGE_S. Strict
    shape only: this can never match a live `<id>.json`. Fails open -- housekeeping."""
    now = time.time() if now is None else now
    try:
        names = os.listdir(d)
    except OSError:
        return
    for n in names:
        m = _TMP_RE.match(n)
        if not m:
            continue
        p = os.path.join(d, n)
        try:
            st = os.lstat(p)
            if not stat.S_ISREG(st.st_mode):
                continue
            if now - st.st_mtime < TMP_ORPHAN_AGE_S and (m.group(2) is None or _pid_alive(int(m.group(2)))):
                continue
            os.remove(p)
        except (OSError, ValueError):
            continue


def _nofollow():
    """bin/lib/hmd_nofollow_write: the repository controls the way to the panels, so they are written and removed
    through it, never through a link."""
    here = os.path.dirname(os.path.realpath(__file__))
    if here not in sys.path:
        sys.path.insert(0, here)
    import hmd_nofollow_write
    return hmd_nofollow_write


def write_panel(root, pid, obj):
    """Validate, then atomically publish `<root>/.heimdall/ui/panels/<pid>.json`.
    Raises PanelError before touching disk on any contract violation; on success
    returns the final path. Write-to-tmp-then-os.replace means a reader never sees
    a half-written file, and a concurrent writer of the SAME id simply loses the
    race whole (one writer per file is the convention; the id names its owner)."""
    body = dict(obj)
    body.setdefault("id", pid)
    panel = validate_panel(body)
    if panel["id"] != pid:
        raise PanelError("id in the panel body does not match the id being written")
    out = {"id": panel["id"], "title": panel["title"], "type": panel["type"], "data": panel["data"],
           "updated_at": panel["updated_at"]}
    if panel["refresh_s"] is not None:
        out["refresh_s"] = panel["refresh_s"]
    raw = json.dumps(out, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(raw) > MAX_FILE_BYTES:
        raise PanelError("panel serialises to %d bytes; cap is %d" % (len(raw), MAX_FILE_BYTES))
    final = panel_path(root, pid)
    _nofollow().check(root, [PANELS_REL + "/"])
    _reap_orphan_tmps(panels_dir(root))
    _nofollow().write(root, PANELS_REL, os.path.basename(final), raw, 0o666)
    return final


def remove_panel(root, pid):
    """`hmd ui panel rm`: unlink the live file. True if a file was removed."""
    p = panel_path(root, pid)
    _nofollow().check(root, [PANELS_REL + "/"])
    try:
        os.remove(p)
        return True
    except FileNotFoundError:
        return False


def _read_panel_file(path, now):
    """One file -> ("ok", panel) | ("expired", None) | ("invalid", reason).
    Symlinks and non-regular files are refused so a crafted link under the panels
    dir can never make the server read a file outside it (team.json, a key...).
    A log-tail panel's `data.lines` is bounded (bound_log_tail) BEFORE
    validation, to whatever HMD_UI_LOG_TAIL_LINES/_BYTES/HMD_UI_LOG_LINE_MAX
    currently say -- read fresh every call so a test (or an operator) can
    retune it without a restart. The line bound's DEFAULT is never narrower
    than the panel's own write-time cap (log_line_cap), so a `chat` line of
    MAX_CHAT_LINE_CHARS is served whole. This is the ONLY place serve-time content is
    ever reshaped; every other invariant (secret scrub, source-rejection,
    MAX_FILE_BYTES, the closed type set, ...) is enforced completely
    unchanged, below, by validate_panel."""
    try:
        st = os.lstat(path)
    except OSError as e:
        return "invalid", "unreadable (%s)" % e.__class__.__name__
    if not stat.S_ISREG(st.st_mode):
        return "invalid", "not a regular file (symlinks are refused)"
    if st.st_size > MAX_FILE_BYTES:
        return "invalid", "file is %d bytes; cap is %d" % (st.st_size, MAX_FILE_BYTES)
    try:
        with open(path, "rb") as f:
            raw = f.read(MAX_FILE_BYTES + 1)
    except OSError as e:
        return "invalid", "unreadable (%s)" % e.__class__.__name__
    if len(raw) > MAX_FILE_BYTES:
        return "invalid", "file exceeds %d bytes" % MAX_FILE_BYTES
    try:
        obj = json.loads(raw.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        return "invalid", "not valid UTF-8 JSON"
    log_tail_bounds = None
    if isinstance(obj, dict) and obj.get("type") == "log-tail" and isinstance(obj.get("data"), dict) \
            and isinstance(obj["data"].get("lines"), list):
        max_lines = _log_tail_env_int(HMD_UI_LOG_TAIL_LINES, _LOG_TAIL_LINES_DEFAULT)
        max_bytes = _log_tail_env_int(HMD_UI_LOG_TAIL_BYTES, _LOG_TAIL_BYTES_DEFAULT)
        max_chars = _log_tail_env_int(HMD_UI_LOG_LINE_MAX, max(_LOG_LINE_MAX_DEFAULT, log_line_cap(obj.get("id"))))
        bounded, dropped = bound_log_tail(obj["data"]["lines"], max_lines, max_bytes, max_chars)
        obj["data"] = dict(obj["data"])
        obj["data"]["lines"] = bounded
        if dropped > 0:
            obj["data"]["truncated"] = True
            obj["data"]["dropped_lines"] = dropped
        log_tail_bounds = {"max_line_chars": max_chars, "max_lines": max_lines}
    try:
        panel = validate_panel(obj, log_tail_bounds=log_tail_bounds)
    except PanelError as e:
        return "invalid", str(e)
    expected = os.path.splitext(os.path.basename(path))[0]
    if panel["id"] != expected:
        return "invalid", "id inside the file does not match its filename"
    if now - panel["updated_at"] > PANEL_TTL_SECONDS:
        return "expired", None
    return "ok", panel


def read_panels(root, now=None, log=None):
    """Every valid, live panel under <root>/.heimdall/ui/panels/, sorted by id, as
    the /api/state `panels` array entries: {id, title, type, data, refresh_s,
    updated_at, stale}. Invalid / secret-shaped / mis-shaped files are DROPPED and
    named on stderr (id and reason only, never contents). TTL-expired files are
    deleted -- an abandoned job's tile never lingers. A missing dir is simply []."""
    now = time.time() if now is None else now
    log = sys.stderr.write if log is None else log
    d = panels_dir(root)
    helper = _nofollow()
    try:
        helper.check(root, [PANELS_REL + "/"])   # what is over is removed below, and only from the repository's own folder
        names = sorted(os.listdir(d))
    except helper.Refused as e:
        log("hmd-ui panels: no panel is read: %s\n" % e)
        return []
    except OSError:
        return []
    _reap_orphan_tmps(d, now)
    out = []
    for n in names:
        if not n.endswith(".json"):
            continue
        base = n[:-5]
        if not ID_RE.match(base):
            log("hmd-ui panels: skipping %r: filename is not a valid panel id\n" % n)
            continue
        path = os.path.join(d, n)
        status, payload = _read_panel_file(path, now)
        if status == "expired":
            try:
                os.remove(path)
            except OSError:
                log("hmd-ui panels: could not reap expired panel %s\n" % base)
            continue
        if status == "invalid":
            log("hmd-ui panels: dropping %s: %s\n" % (base, payload))
            continue
        panel = payload
        panel["stale"] = (now - panel["updated_at"]) > stale_after(panel["refresh_s"])
        out.append(panel)
        if len(out) >= MAX_PANELS:
            log("hmd-ui panels: cap of %d panels reached; the rest are not served\n" % MAX_PANELS)
            break
    return out


# ── CLI: `hmd ui panel set|rm|ls` (exec'd by bin/heimdall-ui) ─────────────────
def resolve_root(explicit=None):
    """--repo > HEIMDALL_WATCH_ROOT > git toplevel (bounded) > cwd. Same order as
    bin/lib/watch_data.resolve_root, inlined so the CLI has no import beyond stdlib."""
    if explicit:
        return os.path.realpath(os.path.expanduser(explicit))
    env_root = os.environ.get("HEIMDALL_WATCH_ROOT")
    if env_root:
        return os.path.realpath(os.path.expanduser(env_root))
    try:
        p = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True,
                           timeout=GIT_TIMEOUT_S, stdin=subprocess.DEVNULL)
        if p.returncode == 0 and p.stdout.strip():
            return os.path.realpath(p.stdout.strip())
    except (OSError, subprocess.SubprocessError, ValueError):
        return os.getcwd()
    return os.getcwd()


def _read_data_json(spec):
    """`--data-json FILE|-`: bounded read, decoded as the panel's `data` object."""
    if spec == "-":
        raw = sys.stdin.buffer.read(MAX_FILE_BYTES + 1)
    else:
        with open(spec, "rb") as f:
            raw = f.read(MAX_FILE_BYTES + 1)
    if len(raw) > MAX_FILE_BYTES:
        raise PanelError("--data-json input exceeds %d bytes" % MAX_FILE_BYTES)
    try:
        return json.loads(raw.decode("utf-8"))
    except (ValueError, UnicodeDecodeError) as e:
        raise PanelError("--data-json is not valid UTF-8 JSON: %s" % e.__class__.__name__)


def _cmd_set(args):
    if args.id in NATIVE_PANEL_IDS and os.environ.get(NATIVE_PANELS_OFF_ENV) != "0":
        raise PanelError("the `%s` panel is published by hmd itself (`hmd ui`, from the session transcript): a second writer is "
                         "overwritten on the next tick, and until then replaces what the phone shows. Publish under another id, "
                         "or set %s=0 where `hmd ui` runs to take the panel over" % (args.id, NATIVE_PANELS_OFF_ENV))
    root = resolve_root(args.repo)
    data = _read_data_json(args.data_json)
    body = {"id": args.id, "title": args.title, "type": args.type, "data": data, "updated_at": time.time()}
    if args.refresh_s is not None:
        body["refresh_s"] = args.refresh_s
    path = write_panel(root, args.id, body)
    print(path)
    return 0


def _cmd_rm(args):
    root = resolve_root(args.repo)
    if remove_panel(root, args.id):
        print("removed %s" % args.id)
        return 0
    sys.stderr.write("hmd ui panel rm: no panel named %s under %s\n" % (args.id, panels_dir(root)))
    return 1


def _cmd_ls(args):
    root = resolve_root(args.repo)
    rows = read_panels(root)
    if args.json:
        print(json.dumps(rows, ensure_ascii=False, indent=2))
        return 0
    if not rows:
        print("no panels under %s" % panels_dir(root))
        return 0
    now = time.time()
    for p in rows:
        print("%-24s %-11s %-6s %6ds  %s" % (p["id"], p["type"], "stale" if p["stale"] else "live",
                                             int(now - p["updated_at"]), p["title"]))
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(prog="hmd ui panel",
                                 description="publish/remove/list job panels for `hmd ui` (Decision 6: "
                                             "inline data only, closed type set, no job-supplied commands)")
    ap.add_argument("--repo", help="repo root (default: HEIMDALL_WATCH_ROOT, git toplevel, or cwd)")
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("set", help="validate, scrub and atomically publish <id>.json")
    s.add_argument("id")
    s.add_argument("--type", required=True, help="|".join(PANEL_TYPES))
    s.add_argument("--title", required=True)
    s.add_argument("--data-json", required=True, metavar="FILE|-", help="the `data` object; - reads stdin")
    s.add_argument("--refresh-s", type=int, default=None, help="advisory cadence; stale after max(3x, 30s)")
    s.set_defaults(fn=_cmd_set)
    r = sub.add_parser("rm", help="remove a panel")
    r.add_argument("id")
    r.set_defaults(fn=_cmd_rm)
    ls = sub.add_parser("ls", help="list live panels (as the server would serve them)")
    ls.add_argument("--json", action="store_true")
    ls.set_defaults(fn=_cmd_ls)
    args = ap.parse_args(argv)
    try:
        return args.fn(args)
    except PanelError as e:
        sys.stderr.write("hmd ui panel: refused -- %s\n" % e)
        return 2
    except OSError as e:
        sys.stderr.write("hmd ui panel: %s\n" % e)
        return 1


if __name__ == "__main__":
    sys.exit(main())
