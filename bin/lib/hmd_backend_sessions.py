#!/usr/bin/env python3
"""hmd_backend_sessions.py -- Read this repo's sessions from the non-Claude backends hmd can verify.

Companion of hmd_agy_context.py, which owns the Claude reader, secret redaction and the
O_NOFOLLOW safe-open helpers this module reuses. Python 3.7+, stdlib only.

Backends read here, each checked against real files on disk:

  cursor  Cursor CLI
          ~/.cursor/chats/<md5(realpath cwd)>/<chat-uuid>/{meta.json,store.db}
          meta.json   {"hasConversation": bool, "updatedAtMs": int, "cwd": str, ...}
          store.db    SQLite: meta(key, value) and blobs(id, data). meta row '0' is hex-encoded
                      JSON holding "latestRootBlobId" and "name". That blob is protobuf: every
                      length-32 entry of repeated field 1 is the sha256 id of one message blob,
                      in conversation order. A message blob is JSON '{"role": ..., "content": ...}';
                      a real user turn wraps the typed text in <user_query>...</user_query>.
  agy     Antigravity
          ~/.gemini/antigravity-cli/conversation_summaries.db   (table conversation_summaries)
          ~/.gemini/antigravity-cli/history.jsonl                (one JSON prompt per line)
          The conversations/<id>.db files hold replies as protobuf and are not parsed, so agy
          sessions carry the user's prompts only.

Not read (no verified on-disk format and no hmd reader exists): codex and grok.

Every file goes through hmd_agy_context._safe_open (non-symlink regular files, O_NOFOLLOW).
SQLite files are copied, with their -wal, to a private temp dir and the copy is queried, so the
owning agent's live database is never locked or written and gains no -wal/-shm siblings. Every
string returned has been through hmd_agy_context.redact_secrets.
"""
import calendar
import contextlib
import hashlib
import json
import os
import re
import shutil
import sqlite3
import stat
import tempfile
from urllib.parse import unquote, urlparse

BACKENDS = ("cursor", "agy")

_MAX_DB_BYTES = 64 * 1024 * 1024
_MAX_JSON_BLOB = 512 * 1024
_MAX_META_BYTES = 64 * 1024
_MAX_HISTORY_BYTES = 4 * 1024 * 1024
_MAX_CHAT_DIRS = 300
_MAX_PROMPTS_PER_CONVERSATION = 200
_CURSOR_HEAD_SCAN = 60
_CURSOR_TAIL_SCAN = 600
_FIRST_PROMPT_CHARS = 140
_LAST_PROMPT_CHARS = 160
_USER_TURN_CHARS = 900
_ASSISTANT_TURN_CHARS = 1200
_TITLE_CHARS = 120

_ID_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}")
_USER_QUERY_RE = re.compile(r"<user_query>\s*(.*?)\s*</user_query>", re.S)
_TS_RE = re.compile(r"(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?\s*(Z|[+-]\d{2}:?\d{2})?")
_CURSOR_DEFAULT_TITLE = "New Agent"
_AGY_SUMMARY_COLUMNS = (
    "conversation_id",
    "title",
    "preview",
    "step_count",
    "last_modified_time",
    "workspace_uris",
    "nesting_depth",
    "parent_conversation_id",
)


def _ctx():
    """hmd_agy_context, imported on first use: it imports this module, so a top-level import would be circular."""
    import hmd_agy_context

    return hmd_agy_context


def _home(env):
    return env.get("HOME") or os.path.expanduser("~")


def _oneline(text, limit):
    return re.sub(r"\s+", " ", text or "").strip()[:limit]


def _as_bytes(value):
    if isinstance(value, bytes):
        return value
    if isinstance(value, (bytearray, memoryview)):
        return bytes(value)
    return str(value).encode("utf-8")


def _epoch_ms(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)) or value <= 0:
        return 0.0
    return value / 1000.0


def _parse_ts(value):
    """Epoch seconds for 'YYYY-MM-DD HH:MM:SS[.ffffff][+HH:MM]' (UTC without a zone); 0.0 when unset or malformed."""
    if not isinstance(value, str):
        return 0.0
    m = _TS_RE.fullmatch(value.strip())
    if not m or int(m.group(1)) < 1970:
        return 0.0
    try:
        epoch = float(calendar.timegm(tuple(int(m.group(i)) for i in range(1, 7))))
    except (ValueError, OverflowError):
        return 0.0
    if m.group(7):
        epoch += float("0." + m.group(7))
    zone = m.group(8)
    if zone and zone != "Z":
        digits = zone[1:].replace(":", "")
        offset = int(digits[:2]) * 3600 + int(digits[2:4]) * 60
        epoch -= offset if zone[0] == "+" else -offset
    return epoch


def _md5_hex(data):
    try:
        return hashlib.md5(data, usedforsecurity=False).hexdigest()
    except TypeError:  # Python < 3.9 has no usedforsecurity
        return hashlib.md5(data).hexdigest()
    except ValueError:  # md5 disabled (FIPS): the Cursor chat directory cannot be located
        return ""


def _read_raw(path, max_bytes):
    """Up to max_bytes of a non-symlink regular file opened with O_NOFOLLOW, or None."""
    fd = _ctx()._safe_open(path)
    if fd is None:
        return None
    try:
        with os.fdopen(fd, "rb") as fh:
            return fh.read(max_bytes)
    except OSError:
        return None


def _read_tail(path, max_bytes):
    """The last max_bytes of a safe file, starting on a whole line (b'' when unreadable)."""
    fd = _ctx()._safe_open(path)
    if fd is None:
        return b""
    try:
        with os.fdopen(fd, "rb") as fh:
            size = os.fstat(fh.fileno()).st_size
            if size <= max_bytes:
                return fh.read(max_bytes)
            fh.seek(size - max_bytes)
            _, _, rest = fh.read(max_bytes).partition(b"\n")
            return rest
    except OSError:
        return b""


def _read_json_object(path):
    raw = _read_raw(path, _MAX_META_BYTES)
    if not raw:
        return {}
    try:
        obj = json.loads(raw.decode("utf-8", "replace"))
    except ValueError:
        return {}
    return obj if isinstance(obj, dict) else {}


def _copy_regular(src, dst, max_bytes):
    """Copy a safe regular file to dst, refusing anything over max_bytes. False (and no dst) on any failure."""
    fd = _ctx()._safe_open(src)
    if fd is None:
        return False
    copied = 0
    ok = False
    try:
        with os.fdopen(fd, "rb") as fin, open(dst, "wb") as fout:
            for chunk in iter(lambda: fin.read(1 << 20), b""):
                copied += len(chunk)
                if copied > max_bytes:
                    break
                fout.write(chunk)
            else:  # the loop reached EOF without breaking on the size cap
                ok = True
    except OSError:
        ok = False
    if not ok:
        with contextlib.suppress(OSError):
            os.unlink(dst)
    return ok


def _query_snapshot(path, reader):
    """reader(connection) over a private snapshot of the SQLite file at `path`; None when it cannot be read.

    The snapshot is made from the O_NOFOLLOW file descriptor (so a path swapped for a symlink after
    the check is not followed) and includes the -wal, so rows the owning agent has not yet
    checkpointed are visible. The agent's own database is never opened.
    """
    tmp = None
    con = None
    try:
        tmp = tempfile.mkdtemp(prefix="hmd-sessions-")
        dst = os.path.join(tmp, "snapshot.db")
        if not _copy_regular(path, dst, _MAX_DB_BYTES):
            return None
        _copy_regular(path + "-wal", dst + "-wal", _MAX_DB_BYTES)
        con = sqlite3.connect(dst)
        con.execute("PRAGMA query_only = ON")
        return reader(con)
    except (OSError, sqlite3.Error, ValueError):
        return None
    finally:
        if con is not None:
            con.close()
        if tmp is not None:
            shutil.rmtree(tmp, ignore_errors=True)


def _summary(cand, first_prompt, last_prompt, title="", unreadable=False):
    redact = _ctx().redact_secrets
    first = redact(_oneline(first_prompt, _FIRST_PROMPT_CHARS))
    last = redact(_oneline(last_prompt, _LAST_PROMPT_CHARS))
    return {
        "backend": cand["backend"],
        "native_id": cand["native_id"],
        "path": cand["path"],
        "size": cand["size"],
        "mtime": cand["mtime"],
        "steps": cand.get("steps", 0),
        "entrypoint": "",
        "branch": "",
        "is_sdk": False,
        "topic": last or first,
        "first_prompt": first,
        "compact_summary": "",
        "title": redact(_oneline(title, _TITLE_CHARS)),
        "unreadable": unreadable,
    }


def _detail(first_prompt, last_prompt, turns, title="", unreadable=False):
    redact = _ctx().redact_secrets
    return {
        "title": redact(_oneline(title, _TITLE_CHARS)),
        "first_prompt": redact(_oneline(first_prompt, _FIRST_PROMPT_CHARS)),
        "last_prompt": redact(_oneline(last_prompt, _LAST_PROMPT_CHARS)),
        "turns": [
            (role, redact(_oneline(text, _USER_TURN_CHARS if role == "user" else _ASSISTANT_TURN_CHARS)))
            for role, text in turns
        ],
        "unreadable": unreadable,
    }


# ---------------------------------------------------------------------------
# Cursor CLI
# ---------------------------------------------------------------------------


def _varint(buf, pos):
    result = shift = 0
    while pos < len(buf) and shift < 70:
        byte = buf[pos]
        pos += 1
        result |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return result, pos
        shift += 7
    return None, pos


def _pb_fields(buf):
    """Yield (field_number, wire_type, value) from a protobuf message; stops quietly at malformed input."""
    pos, end = 0, len(buf)
    while pos < end:
        key, pos = _varint(buf, pos)
        if key is None:
            return
        field, wire = key >> 3, key & 7
        if wire == 0:
            value, pos = _varint(buf, pos)
            if value is None:
                return
        elif wire == 2:
            length, pos = _varint(buf, pos)
            if length is None or pos + length > end:
                return
            value = buf[pos : pos + length]
            pos += length
        elif wire in (1, 5):
            width = 8 if wire == 1 else 4
            if pos + width > end:
                return
            value = buf[pos : pos + width]
            pos += width
        else:
            return
        yield field, wire, value


def _cursor_message_ids(con):
    """(ordered message blob ids, chat name) from the store's latest root blob."""
    row = con.execute("SELECT value FROM meta WHERE key = '0'").fetchone()
    if row is None:
        raise ValueError("store has no meta row")
    meta = json.loads(bytes.fromhex(_as_bytes(row[0]).decode("ascii")).decode("utf-8"))
    root_id = meta.get("latestRootBlobId") if isinstance(meta, dict) else None
    if not isinstance(root_id, str):
        raise ValueError("store has no latestRootBlobId")
    root = con.execute("SELECT data FROM blobs WHERE id = ?", (root_id,)).fetchone()
    if root is None:
        raise ValueError("latest root blob is missing")
    ids = [
        value.hex()
        for field, wire, value in _pb_fields(_as_bytes(root[0]))
        if field == 1 and wire == 2 and len(value) == 32
    ]
    name = meta.get("name")
    return ids, name if isinstance(name, str) and name != _CURSOR_DEFAULT_TITLE else ""


def _content_text(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(
            item["text"]
            for item in content
            if isinstance(item, dict) and item.get("type") == "text" and isinstance(item.get("text"), str)
        )
    return ""


def _cursor_turn(con, blob_id):
    """(role, text) for a typed user prompt or an assistant text reply, else None (tool calls, context, binary)."""
    row = con.execute("SELECT substr(data, 1, 24), length(data) FROM blobs WHERE id = ?", (blob_id,)).fetchone()
    if row is None or not isinstance(row[1], int) or row[1] > _MAX_JSON_BLOB:
        return None
    head = _as_bytes(row[0])
    if head.startswith(b'{"role":"user"'):
        role = "user"
    elif head.startswith(b'{"role":"assistant"'):
        role = "assistant"
    else:
        return None
    data = con.execute("SELECT data FROM blobs WHERE id = ?", (blob_id,)).fetchone()[0]
    try:
        obj = json.loads(_as_bytes(data).decode("utf-8"))
    except ValueError:  # one malformed blob must not make the whole chat unreadable
        return None
    text = _content_text(obj.get("content")) if isinstance(obj, dict) else ""
    if role == "user":
        match = _USER_QUERY_RE.search(text)
        text = match.group(1) if match else ""
    text = re.sub(r"\s+", " ", text).strip()
    return (role, text) if text else None


def _cursor_transcript(store_path, tail_turns):
    """{'title', 'first', 'tail': [(role, text)]} read from a Cursor store.db snapshot, or None."""

    def reader(con):
        ids, title = _cursor_message_ids(con)
        first = ""
        for blob_id in ids[:_CURSOR_HEAD_SCAN]:
            turn = _cursor_turn(con, blob_id)
            if turn and turn[0] == "user":
                first = turn[1]
                break
        tail = []
        want = max(1, tail_turns)
        for blob_id in reversed(ids[-_CURSOR_TAIL_SCAN:]):
            turn = _cursor_turn(con, blob_id)
            if turn is None:
                continue
            tail.append(turn)
            if len(tail) >= want and any(role == "user" for role, _ in tail):
                break
        tail.reverse()
        return {"title": title, "first": first, "tail": tail}

    return _query_snapshot(store_path, reader)


def _cursor_candidate(chat_dir, chat_id, real_repo):
    store = os.path.join(chat_dir, "store.db")
    try:
        st = os.lstat(store)
    except OSError:
        return None
    if not stat.S_ISREG(st.st_mode):
        return None
    meta = _read_json_object(os.path.join(chat_dir, "meta.json"))
    if meta.get("hasConversation") is False:
        return None
    cwd = meta.get("cwd")
    if isinstance(cwd, str) and cwd and os.path.realpath(cwd) != real_repo:
        return None
    return {
        "backend": "cursor",
        "native_id": chat_id,
        "path": store,
        "size": st.st_size,
        "mtime": _epoch_ms(meta.get("updatedAtMs")) or st.st_mtime,
    }


def discover_cursor(repo_dir, env=None):
    """Cursor chats whose recorded cwd is repo_dir (stat and meta.json only; no store.db is opened)."""
    env = os.environ if env is None else env
    real_repo = os.path.realpath(repo_dir)
    base = os.path.join(_home(env), ".cursor", "chats")
    chats = []
    for path in dict.fromkeys((real_repo, os.path.abspath(repo_dir))):
        digest = _md5_hex(os.fsencode(path))
        hash_dir = os.path.join(base, digest)
        if not digest or os.path.islink(hash_dir) or not os.path.isdir(hash_dir):
            continue
        try:
            with os.scandir(hash_dir) as it:
                for ent in it:
                    if _ID_RE.fullmatch(ent.name) and ent.is_dir(follow_symlinks=False):
                        chats.append((ent.stat(follow_symlinks=False).st_mtime, ent.path, ent.name))
        except OSError:
            continue
    chats.sort(reverse=True)
    found = (_cursor_candidate(chat_dir, chat_id, real_repo) for _, chat_dir, chat_id in chats[:_MAX_CHAT_DIRS])
    return [cand for cand in found if cand]


def _summarize_cursor(cand):
    data = _cursor_transcript(cand["path"], 0)
    if data is None:
        return _summary(cand, "", "", unreadable=True)
    tail_users = [text for role, text in data["tail"] if role == "user"]
    return _summary(cand, data["first"], tail_users[-1] if tail_users else "", title=data["title"])


def _cursor_detail(cand, tail_turns):
    data = _cursor_transcript(cand["path"], tail_turns)
    if data is None:
        return _detail("", "", [], unreadable=True)
    tail_users = [text for role, text in data["tail"] if role == "user"]
    return _detail(data["first"], tail_users[-1] if tail_users else "", data["tail"][-tail_turns:], title=data["title"])


# ---------------------------------------------------------------------------
# Antigravity (agy)
# ---------------------------------------------------------------------------


def _agy_summary_rows(db_path):
    def reader(con):
        have = {row[1] for row in con.execute("PRAGMA table_info(conversation_summaries)")}
        cols = [c for c in _AGY_SUMMARY_COLUMNS if c in have]
        if "conversation_id" not in cols or "workspace_uris" not in cols:
            return []
        rows = con.execute("SELECT " + ", ".join(cols) + " FROM conversation_summaries").fetchall()
        return [dict(zip(cols, row)) for row in rows]

    return _query_snapshot(db_path, reader) or []


def _workspace_paths(raw):
    """Filesystem paths in a workspace_uris value, a JSON list such as ["file:///Users/me/repo"]."""
    try:
        uris = json.loads(raw)
    except (TypeError, ValueError):
        return []
    if not isinstance(uris, list):
        return []
    return [unquote(urlparse(u).path) for u in uris if isinstance(u, str) and u.startswith("file://")]


def _agy_prompts(history_path, real_repo):
    """{conversation_id: [(epoch_seconds, prompt)]} for this repo, oldest first. Slash commands are not prompts."""
    prompts = {}
    resolved = {}
    for line in _read_tail(history_path, _MAX_HISTORY_BYTES).decode("utf-8", "replace").splitlines():
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if not isinstance(entry, dict) or entry.get("type") == "slash_command":
            continue
        conv, text, workspace = entry.get("conversationId"), entry.get("display"), entry.get("workspace")
        if not (isinstance(conv, str) and _ID_RE.fullmatch(conv) and isinstance(text, str) and text.strip()):
            continue
        if not isinstance(workspace, str):
            continue
        if workspace not in resolved:
            resolved[workspace] = os.path.realpath(workspace) == real_repo
        if resolved[workspace]:
            prompts.setdefault(conv, []).append((_epoch_ms(entry.get("timestamp")), text))
    return {
        conv: sorted(items, key=lambda item: item[0])[-_MAX_PROMPTS_PER_CONVERSATION:]
        for conv, items in prompts.items()
    }


def _agy_candidate(agy_dir, conv_id, prompts, row):
    transcript = os.path.join(agy_dir, "conversations", conv_id + ".db")
    try:
        st = os.lstat(transcript)
        size = st.st_size if stat.S_ISREG(st.st_mode) else 0
    except OSError:
        size = 0
    steps = row.get("step_count") if row else 0
    mtime = max([_parse_ts(row.get("last_modified_time")) if row else 0.0] + [ts for ts, _ in prompts])
    return {
        "backend": "agy",
        "native_id": conv_id,
        "path": transcript if size else "",
        "size": size,
        "mtime": mtime,
        "steps": steps if isinstance(steps, int) and not isinstance(steps, bool) else 0,
        "title": (row.get("title") or row.get("preview") or "") if row else "",
        "prompts": prompts,
    }


def discover_agy(repo_dir, env=None):
    """Top-level Antigravity conversations opened in repo_dir. Sub-agent conversations are not sessions."""
    env = os.environ if env is None else env
    real_repo = os.path.realpath(repo_dir)
    agy_dir = os.path.join(_home(env), ".gemini", "antigravity-cli")
    prompts = _agy_prompts(os.path.join(agy_dir, "history.jsonl"), real_repo)
    cands = []
    known = set()
    for row in _agy_summary_rows(os.path.join(agy_dir, "conversation_summaries.db")):
        conv = row.get("conversation_id")
        if not (isinstance(conv, str) and _ID_RE.fullmatch(conv)):
            continue
        known.add(conv)
        depth = row.get("nesting_depth")
        if (isinstance(depth, int) and depth > 0) or row.get("parent_conversation_id"):
            continue
        if any(os.path.realpath(p) == real_repo for p in _workspace_paths(row.get("workspace_uris"))):
            cands.append(_agy_candidate(agy_dir, conv, prompts.get(conv, []), row))
    # A conversation the summaries database has no row for is still known from the prompt history.
    cands.extend(_agy_candidate(agy_dir, conv, items, None) for conv, items in prompts.items() if conv not in known)
    return cands


def _summarize_agy(cand):
    texts = [text for _, text in cand["prompts"]]
    first = texts[0] if texts else cand["title"]
    last = texts[-1] if texts else ""
    return _summary(cand, first, last, title=cand["title"] if texts and cand["title"] != first else "")


def _agy_detail(cand, tail_turns):
    texts = [text for _, text in cand["prompts"]]
    first = texts[0] if texts else cand["title"]
    return _detail(first, texts[-1] if texts else "", [("user", text) for text in texts[-tail_turns:]], title=cand["title"])


# ---------------------------------------------------------------------------
# Entry points used by hmd_agy_context
# ---------------------------------------------------------------------------


def discover(repo_dir, env=None):
    """Candidates (dicts with backend, native_id, path, size, mtime) for every readable non-Claude backend."""
    return discover_cursor(repo_dir, env) + discover_agy(repo_dir, env)


def summarize(cand):
    """List-view summary dict for a candidate from discover()."""
    return _summarize_cursor(cand) if cand["backend"] == "cursor" else _summarize_agy(cand)


def detail(cand, tail_turns=24):
    """Detail dict (title, first_prompt, last_prompt, turns, unreadable) for a candidate from discover()."""
    return _cursor_detail(cand, tail_turns) if cand["backend"] == "cursor" else _agy_detail(cand, tail_turns)
