#!/usr/bin/env python3
"""hmd_agy_context.py -- Load checkpoints, Claude conventions, memory, and prior sessions for agy.

Shared context/history collector reused by both `bin/heimdall-agy-hook` (standalone
Antigravity `SessionStart` hooks) and `bin/heimdall` (`hmd via agy`, `--resume`),
so agy receives the project/checkpoint/memory/history continuity Claude Code gets.

This workspace's sessions are read from every backend whose on-disk format hmd can verify:
Claude Code (here), and Cursor CLI and Antigravity (hmd_backend_sessions.py). Each session id is
tagged `<backend>:<id>` (claude:, cursor:, agy:) so ids never collide across backends. Codex and
Grok sessions are not readable yet: no on-disk format has been verified for them.

Python 3.7+, stdlib only. Secret-scrubbed and symlink-safe.
"""
import argparse
import glob
import json
import os
import re
import stat
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

try:
    import hmd_session_resolve as sr  # noqa: E402
except Exception:
    sr = None

try:
    import hmd_backend_sessions as bs  # noqa: E402

    BACKEND_LOAD_ERROR = ""
except Exception as exc:  # a missing sqlite3 or module file must not take the Claude reader down with it
    bs = None
    BACKEND_LOAD_ERROR = f"{type(exc).__name__}: {exc}"

try:
    import hmd_repo_trust as _trust  # noqa: E402
except Exception:
    _trust = None  # nobody can have said yes

DEFAULT_MAX_BYTES = 16384
CLAUDE_BACKEND = "claude"
SUPPORTED_BACKENDS = (CLAUDE_BACKEND,) + (bs.BACKENDS if bs is not None else ())
UNSUPPORTED_BACKENDS_NOTE = (
    "Codex and Grok sessions are not readable yet (no verified on-disk format); "
    "use .planning/CONTINUE.md or CHECKPOINT.md to carry work over from them."
)

_SECRET_PATTERNS = (
    (re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"), "[REDACTED-PRIVATE-KEY]"),
    (re.compile(r"sk-ant-(?:api|admin)[0-9]{2}-[A-Za-z0-9_\-]{20,}"), "[REDACTED-ANTHROPIC-KEY]"),
    (re.compile(r"sk-ant-[A-Za-z0-9_\-]{28,}"), "[REDACTED-ANTHROPIC-KEY]"),
    (re.compile(r"sk-proj-[A-Za-z0-9_\-]{20,}"), "[REDACTED-OPENAI-KEY]"),
    (re.compile(r"\bsk-[A-Za-z0-9]{32,}"), "[REDACTED-API-KEY]"),
    (re.compile(r"\bgh[pousr]_[A-Za-z0-9]{36,}"), "[REDACTED-GH-TOKEN]"),
    (re.compile(r"\bgithub_pat_[A-Za-z0-9_]{60,}"), "[REDACTED-GH-PAT]"),
    (re.compile(r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"), "[REDACTED-AWS-KEY]"),
    (re.compile(r"\bAIza[0-9A-Za-z_\-]{35}\b"), "[REDACTED-GOOGLE-KEY]"),
    (re.compile(r"\b(Bearer\s+)[A-Za-z0-9._\-]{20,}"), r"\1[REDACTED]"),
    (
        re.compile(
            r"(?im)\b([A-Z0-9_]*(?:API_KEY|AUTH_TOKEN|ACCESS_TOKEN|SECRET_KEY|CLIENT_SECRET|PASSWORD|PASSWD|PRIVATE_KEY)[A-Z0-9_]*)\s*([:=])\s*(['\"]?)([^\s'\"`]{12,})\3"
        ),
        r"\1\2[REDACTED]",
    ),
)


def redact_secrets(text):
    """Mask credential shapes before injecting context."""
    if not text:
        return ""
    out = text
    for pat, repl in _SECRET_PATTERNS:
        out = pat.sub(repl, out)
    return out


def _safe_join_nofollow(root, rel_path):
    """Return safe joined path within realpath(root) if every component is non-symlink, else None."""
    if not root or not rel_path:
        return None
    real_root = os.path.realpath(root)
    if not os.path.isdir(real_root):
        return None
    cur = real_root
    parts = [p for p in rel_path.replace("\\", "/").split("/") if p and p != "."]
    if not parts:
        return None
    for idx, part in enumerate(parts):
        if part == "..":
            return None
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            return None
        if idx < len(parts) - 1 and not os.path.isdir(cur):
            return None
    if not os.path.isfile(cur):
        return None
    if os.path.realpath(cur) != os.path.abspath(cur) and not os.path.realpath(cur).startswith(real_root + os.sep):
        return None
    return cur


def _safe_read_rel(root, rel_path, max_bytes=32768):
    path = _safe_join_nofollow(root, rel_path)
    if not path:
        return ""
    return _read_regular_file(path, max_bytes=max_bytes)


def _safe_open(path):
    """Open a regular non-symlink file with O_NOFOLLOW + fstat S_ISREG check, else None."""
    if not path or os.path.islink(path) or not os.path.isfile(path):
        return None
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(path, flags)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            os.close(fd)
            return None
    except OSError:
        try:
            os.close(fd)
        except OSError:
            return None
        return None
    return fd


def _read_regular_file(path, max_bytes=32768):
    """Read a regular non-symlink file capped at max_bytes."""
    fd = _safe_open(path)
    if fd is None:
        return ""
    try:
        data = os.read(fd, max_bytes)
    except OSError:
        return ""
    finally:
        try:
            os.close(fd)
        except OSError:
            _ = None
    return redact_secrets(data.decode("utf-8", "replace"))


def _clip(text, max_chars, suffix="\n...(truncated; read file directly for full content)"):
    text = (text or "").strip()
    if len(text) <= max_chars:
        return text
    cut = max(100, max_chars - len(suffix))
    return text[:cut].rstrip() + suffix


def _read_goal(repo_dir):
    for rel in (".planning/settings.json", "heimdall-state.json", "superx-state.json"):
        raw = _safe_read_rel(repo_dir, rel, max_bytes=65536)
        if not raw:
            continue
        try:
            data = json.loads(raw)
        except Exception:
            continue
        if isinstance(data, dict):
            goal = data.get("goal")
            if isinstance(goal, dict):
                cond = goal.get("condition")
                if isinstance(cond, str) and cond.strip():
                    return cond.strip()
    return ""


def _summarize_auto_checkpoint(block):
    """Keep high-signal auto-checkpoint fields and drop verbose Open agents / long gate dumps."""
    lines = block.splitlines()
    out = []
    skip_section = None
    in_gate_code = False
    open_agents_kept = 0
    uncommitted_kept = 0
    for raw in lines:
        s = raw.strip()
        if s in ("<!-- heimdall-auto-checkpoint:begin -->", "<!-- heimdall-auto-checkpoint:end -->"):
            continue
        if s.startswith("### "):
            skip_section = None
            in_gate_code = False
            if s.startswith("### Open agents"):
                skip_section = "open_agents"
                out.append(raw)
                continue
            if s.startswith("### Gate state"):
                skip_section = "gate_state"
                out.append(raw)
                continue
            if s.startswith("### Uncommitted changes"):
                skip_section = "uncommitted"
                out.append(raw)
                continue
            out.append(raw)
            continue
        if skip_section == "open_agents":
            if s.startswith("- "):
                if open_agents_kept < 3:
                    out.append(raw)
                open_agents_kept += 1
            elif s.startswith(">"):
                out.append(raw)
            continue
        if skip_section == "gate_state":
            if s.startswith("```"):
                in_gate_code = not in_gate_code
                continue
            if s.startswith("GATE FAILED:") or s.startswith("Quality gates"):
                out.append("- " + s)
            continue
        if skip_section == "uncommitted":
            if s.startswith("```"):
                continue
            if s:
                if uncommitted_kept < 12:
                    out.append(raw)
                uncommitted_kept += 1
            continue
        out.append(raw)
    if open_agents_kept > 3:
        out.append(f"- ... (+{open_agents_kept - 3} more open agents in CHECKPOINT.md)")
    if uncommitted_kept > 12:
        out.append(f"... (+{uncommitted_kept - 12} more uncommitted paths in CHECKPOINT.md)")
    return "\n".join(ln for ln in out if ln is not None).strip()


def format_checkpoint(repo_dir):
    """Return smart CHECKPOINT.md summary preserving both auto-checkpoint contract & human body."""
    raw = _safe_read_rel(repo_dir, ".planning/CHECKPOINT.md", max_bytes=65536)
    if not raw.strip():
        return ""
    begin_tag = "<!-- heimdall-auto-checkpoint:begin -->"
    end_tag = "<!-- heimdall-auto-checkpoint:end -->"
    if begin_tag in raw and end_tag in raw:
        _, _, rest = raw.partition(begin_tag)
        auto_part, _, human_part = rest.partition(end_tag)
        auto_summary = _clip(_summarize_auto_checkpoint(auto_part), 2600)
        human_body = _clip(human_part.strip(), 3800)
        chunks = []
        if auto_summary:
            chunks.append(auto_summary)
        if human_body:
            chunks.append("--- HUMAN CHECKPOINT DETAILS (.planning/CHECKPOINT.md) ---\n" + human_body)
        return "\n\n".join(chunks)
    return _clip(raw, 4800)


def format_state(repo_dir):
    """Return .planning/STATE.md + legacy CONTEXT.md when present."""
    parts = []
    state_raw = _safe_read_rel(repo_dir, ".planning/STATE.md", max_bytes=32768)
    if state_raw.strip():
        parts.append("--- PRIOR STATE (.planning/STATE.md) ---\n" + _clip(state_raw, 2600))
    ctx_raw = _safe_read_rel(repo_dir, ".planning/CONTEXT.md", max_bytes=16384)
    if ctx_raw.strip():
        parts.append("--- PROJECT CONTEXT (.planning/CONTEXT.md) ---\n" + _clip(ctx_raw, 1200))
    return "\n\n".join(parts)


def repo_trusted(repo_dir):
    """Whether the person trusts this repository (hmd_repo_trust.py). No answer is a no."""
    try:
        return _trust is not None and bool(_trust.answer(repo_dir)[0])
    except (OSError, ValueError):
        return False


def format_claude_docs(repo_dir, env=None, repo_files=True):
    """Load repo CLAUDE.md, .claude/rules/*.md (unless repo_files is False), and user ~/.claude/CLAUDE.md."""
    env = env or os.environ
    chunks = []
    for rel in ("CLAUDE.md", ".claude/CLAUDE.md", "CLAUDE.local.md") if repo_files else ():
        txt = _safe_read_rel(repo_dir, rel, max_bytes=16384)
        if txt.strip():
            chunks.append(f"[{rel}]\n" + _clip(txt, 2400))

    rules_dir = os.path.join(os.path.realpath(repo_dir), ".claude", "rules")
    if repo_files and os.path.isdir(rules_dir) and not os.path.islink(rules_dir):
        try:
            rule_files = sorted(
                fn for fn in os.listdir(rules_dir) if fn.endswith(".md") and not fn.startswith(".")
            )
        except OSError:
            rule_files = []
        rule_texts = []
        for fn in rule_files[:6]:
            rtxt = _safe_read_rel(repo_dir, f".claude/rules/{fn}", max_bytes=8192)
            if rtxt.strip():
                rule_texts.append(f"[.claude/rules/{fn}]\n" + _clip(rtxt, 800))
        if rule_texts:
            chunks.append(_clip("\n\n".join(rule_texts), 1600))

    if env.get("HMD_SKIP_USER_CLAUDE_MD") != "1":
        home = env.get("CLAUDE_CONFIG_DIR") or os.path.join(
            env.get("HOME") or os.path.expanduser("~"), ".claude"
        )
        user_claude = os.path.join(home, "CLAUDE.md")
        utxt = _read_regular_file(user_claude, max_bytes=8192)
        if utxt.strip():
            chunks.append("[~/.claude/CLAUDE.md]\n" + _clip(utxt, 900))

    if not chunks:
        return ""
    return "--- CLAUDE PROJECT RULES & CONVENTIONS ---\n" + "\n\n".join(chunks)


def _claude_project_dirs(repo_dir, env=None):
    env = env or os.environ
    saved = {}
    keys = ("HOME", "CLAUDE_CONFIG_DIR", "HMD_AGENT_PROJECTS_DIR")
    for k in keys:
        saved[k] = os.environ.get(k)
        if k in env:
            os.environ[k] = env[k]
    try:
        if sr is not None:
            return [d for d in sr.project_dirs(repo_dir) if os.path.isdir(d) and not os.path.islink(d)]
        home = env.get("CLAUDE_CONFIG_DIR") or os.path.join(
            env.get("HOME") or os.path.expanduser("~"), ".claude"
        )
        pbase = env.get("HMD_AGENT_PROJECTS_DIR") or os.path.join(home, "projects")
        out = []
        for root_cand in (repo_dir, os.path.realpath(repo_dir)):
            slug = re.sub(r"[^A-Za-z0-9]", "-", root_cand)
            d = os.path.join(pbase, slug)
            if d not in out and os.path.isdir(d) and not os.path.islink(d):
                out.append(d)
        return out
    finally:
        for k, v in saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v


def format_memory(repo_dir, env=None):
    """Load the person's own Claude memory of this project (~/.claude/projects/<slug>/memory/)."""
    chunks = []
    for pdir in _claude_project_dirs(repo_dir, env):
        mdir = os.path.join(pdir, "memory")
        if not os.path.isdir(mdir) or os.path.islink(mdir):
            continue
        mem_index = os.path.join(mdir, "MEMORY.md")
        idx_txt = _read_regular_file(mem_index, max_bytes=16384)
        if idx_txt.strip():
            chunks.append(f"[Claude project memory index: {mem_index}]\n" + _clip(idx_txt, 1400))
        try:
            others = sorted(
                (os.path.join(mdir, fn) for fn in os.listdir(mdir) if fn.endswith(".md") and fn != "MEMORY.md" and not fn.startswith(".")),
                key=lambda p: os.path.getmtime(p) if os.path.exists(p) else 0,
                reverse=True,
            )
        except OSError:
            others = []
        if others:
            listed = [os.path.basename(p) for p in others[:12]]
            chunks.append(f"[Claude project memory topic files in {mdir}]: " + ", ".join(listed))
            for top in others[:2]:
                ttxt = _read_regular_file(top, max_bytes=4096)
                if ttxt.strip():
                    chunks.append(f"[{os.path.basename(top)}]\n" + _clip(ttxt, 600))
        break

    if not chunks:
        return ""
    return "--- CLAUDE PERSISTENT MEMORY ---\n" + _clip("\n\n".join(chunks), 3800)


def format_agent_memory(repo_dir):
    """Load the repository's own .claude/agent-memory/*/MEMORY.md."""
    chunks = []
    am_base = os.path.join(os.path.realpath(repo_dir), ".claude", "agent-memory")
    if os.path.isdir(am_base) and not os.path.islink(am_base):
        try:
            agents = sorted(
                d for d in os.listdir(am_base)
                if not d.startswith(".") and os.path.isdir(os.path.join(am_base, d)) and not os.path.islink(os.path.join(am_base, d))
            )
        except OSError:
            agents = []
        for ag in agents[:6]:
            rel_mem = f".claude/agent-memory/{ag}/MEMORY.md"
            mtxt = _safe_read_rel(repo_dir, rel_mem, max_bytes=16384)
            ag_dir = os.path.join(am_base, ag)
            try:
                extras = sorted(
                    fn for fn in os.listdir(ag_dir)
                    if fn.endswith(".md") and fn != "MEMORY.md" and not fn.startswith(".")
                    and os.path.isfile(os.path.join(ag_dir, fn))
                )
            except OSError:
                extras = []
            if mtxt.strip():
                line = f"[{rel_mem}]\n" + _clip(mtxt, 1400)
                if extras:
                    line += f"\n(More topic files under .claude/agent-memory/{ag}/: " + ", ".join(extras[:10]) + ")"
                chunks.append(line)
            elif extras:
                chunks.append(f"[.claude/agent-memory/{ag}/ topic files]: " + ", ".join(extras[:10]))

    if not chunks:
        return ""
    return "--- AGENT MEMORY (.claude/agent-memory) ---\n" + _clip("\n\n".join(chunks), 3800)


def _extract_jsonl_text(msg_obj):
    if not isinstance(msg_obj, dict):
        return ""
    content = msg_obj.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for item in content:
            if isinstance(item, dict) and item.get("type") == "text" and isinstance(item.get("text"), str):
                parts.append(item["text"])
        return " ".join(parts)
    return ""


def _read_jsonl_head_tail(path, head_bytes=16384, tail_bytes=196608):
    """Safely read head and tail lines of a non-symlink regular JSONL file."""
    fd = _safe_open(path)
    if fd is None:
        return None
    try:
        with os.fdopen(fd, "rb") as fh:
            st = os.fstat(fh.fileno())
            size = st.st_size
            mtime = st.st_mtime
            if size <= 0:
                return None
            head_lines = fh.read(head_bytes).decode("utf-8", "replace").splitlines()
            if size > head_bytes:
                fh.seek(max(0, size - tail_bytes))
                raw_tail = fh.read().decode("utf-8", "replace").splitlines()
                tail_lines = raw_tail[1:] if size > tail_bytes and len(raw_tail) > 1 else raw_tail
            else:
                tail_lines = head_lines
    except OSError:
        return None
    return size, mtime, head_lines, tail_lines


def _parse_jsonl_head_tail(head_lines, tail_lines, collect_exchanges=False):
    """Extract metadata and optional recent non-meta user/assistant exchanges from JSONL lines."""
    entrypoint = ""
    branch = ""
    first_prompt = ""
    for ln in head_lines:
        if not ln.startswith("{"):
            continue
        try:
            obj = json.loads(ln)
        except Exception:
            continue
        if not isinstance(obj, dict):
            continue
        if not entrypoint and isinstance(obj.get("entrypoint"), str):
            entrypoint = obj["entrypoint"]
        if not branch and isinstance(obj.get("gitBranch"), str):
            branch = obj["gitBranch"]
        if not first_prompt and obj.get("type") == "user" and not obj.get("isMeta") and not obj.get("isCompactSummary"):
            txt = _extract_jsonl_text(obj.get("message")).strip()
            if txt and not txt.startswith("<"):
                first_prompt = re.sub(r"\s+", " ", txt)[:140]

    last_prompt = ""
    compact_summary = ""
    recent_users = []
    exchanges = []
    for ln in tail_lines:
        if not ln.startswith("{"):
            continue
        try:
            obj = json.loads(ln)
        except Exception:
            continue
        if not isinstance(obj, dict):
            continue
        if isinstance(obj.get("gitBranch"), str) and obj["gitBranch"]:
            branch = obj["gitBranch"]
        t = obj.get("type")
        if t == "last-prompt" and isinstance(obj.get("lastPrompt"), str) and obj["lastPrompt"].strip():
            last_prompt = re.sub(r"\s+", " ", obj["lastPrompt"].strip())[:160]
        if t == "summary" and isinstance(obj.get("summary"), str) and obj["summary"].strip():
            compact_summary = re.sub(r"\s+", " ", obj["summary"].strip())[:180]
        elif obj.get("isCompactSummary"):
            ctext = _extract_jsonl_text(obj.get("message")).strip()
            if ctext:
                compact_summary = re.sub(r"\s+", " ", ctext)[:180]
        if t == "user" and not obj.get("isMeta") and not obj.get("isCompactSummary"):
            utxt = _extract_jsonl_text(obj.get("message")).strip()
            if utxt and not utxt.startswith("<"):
                clean_space = re.sub(r"\s+", " ", utxt)
                clean_u = clean_space[:140]
                if not recent_users or recent_users[-1] != clean_u:
                    recent_users.append(clean_u)
                if collect_exchanges:
                    ex_u = clean_space[:900]
                    if not exchanges or exchanges[-1] != ("User", ex_u):
                        exchanges.append(("User", ex_u))
        elif collect_exchanges and t == "assistant" and not obj.get("isMeta") and not obj.get("isCompactSummary"):
            atxt = _extract_jsonl_text(obj.get("message")).strip()
            if atxt:
                ex_a = re.sub(r"\s+", " ", atxt)[:1200]
                if not exchanges or exchanges[-1] != ("Assistant", ex_a):
                    exchanges.append(("Assistant", ex_a))

    return {
        "entrypoint": entrypoint,
        "branch": branch,
        "first_prompt": first_prompt,
        "last_prompt": last_prompt,
        "compact_summary": compact_summary,
        "recent_users": recent_users,
        "exchanges": exchanges,
    }


def _summarize_claude_jsonl(path):
    """Fast O(head + tail) summary of one Claude session JSONL (safe for >300 MB files)."""
    read_res = _read_jsonl_head_tail(path, head_bytes=16384, tail_bytes=196608)
    if read_res is None:
        return None
    size, mtime, head_lines, tail_lines = read_res
    parsed = _parse_jsonl_head_tail(head_lines, tail_lines, collect_exchanges=False)
    topic = parsed["last_prompt"] or (parsed["recent_users"][-1] if parsed["recent_users"] else parsed["first_prompt"])
    return {
        "backend": CLAUDE_BACKEND,
        "native_id": os.path.basename(path)[:-6],
        "path": path,
        "size": size,
        "mtime": mtime,
        "steps": 0,
        "entrypoint": parsed["entrypoint"],
        "branch": parsed["branch"],
        "topic": redact_secrets(topic),
        "compact_summary": redact_secrets(parsed["compact_summary"]),
        "first_prompt": redact_secrets(parsed["first_prompt"]),
        "title": "",
        "is_sdk": parsed["entrypoint"].startswith("sdk"),
        "unreadable": False,
    }


def _heimdall_home(env=None):
    env = env or os.environ
    override = env.get("HEIMDALL_HOME") or ""
    if override and os.path.isabs(override):
        return override
    return os.path.join(env.get("HOME") or os.path.expanduser("~"), ".heimdall")


def _format_size_label(size_bytes):
    sz_mb = size_bytes / (1024 * 1024)
    return f"{sz_mb:.1f}MB" if sz_mb >= 1.0 else f"{max(1, size_bytes // 1024)}KB"


def _discover_claude_sessions(repo_dir, env=None):
    """Return (mtime, path) for non-symlink top-level Claude Code .jsonl sessions, newest first."""
    seen = set()
    candidates = []
    for pdir in _claude_project_dirs(repo_dir, env):
        try:
            with os.scandir(pdir) as it:
                for ent in it:
                    if (
                        ent.name.startswith(".")
                        or ent.name.startswith("agent-")
                        or not ent.name.endswith(".jsonl")
                        or not ent.is_file(follow_symlinks=False)
                    ):
                        continue
                    if ent.path in seen:
                        continue
                    seen.add(ent.path)
                    try:
                        candidates.append((ent.stat(follow_symlinks=False).st_mtime, ent.path))
                    except OSError:
                        continue
        except OSError:
            continue
    candidates.sort(key=lambda pair: pair[0], reverse=True)
    return candidates


def _backend_call(fn, *args, default=None):
    """Call a hmd_backend_sessions function, reporting (not raising) a reader bug.

    list/resume run from the agy SessionStart hook, so a fault while reading Cursor or
    Antigravity data must not take the Claude listing down with it. It goes to stderr.
    """
    try:
        return fn(*args)
    except Exception as exc:  # noqa: BLE001 - deliberate boundary around the optional readers
        sys.stderr.write(f"hmd_agy_context: {fn.__name__} failed: {type(exc).__name__}: {exc}\n")
        return default


def _discover_sessions(repo_dir, env=None, backends=None):
    """(mtime, backend, native_id, handle) for every readable backend, newest first.

    handle is the transcript path for Claude and the hmd_backend_sessions candidate dict otherwise.
    """
    wanted = set(backends or SUPPORTED_BACKENDS)
    found = []
    if CLAUDE_BACKEND in wanted:
        found.extend(
            (mtime, CLAUDE_BACKEND, os.path.basename(path)[:-6], path)
            for mtime, path in _discover_claude_sessions(repo_dir, env)
        )
    if bs is not None and wanted - {CLAUDE_BACKEND}:
        found.extend(
            (cand["mtime"], cand["backend"], cand["native_id"], cand)
            for cand in _backend_call(bs.discover, repo_dir, env, default=[])
            if cand["backend"] in wanted
        )
    found.sort(key=lambda item: item[0], reverse=True)
    return found


def _priority_order(found, cap):
    """Newest first, except each backend's newest few lead so one busy backend cannot hide the others."""
    floor = max(1, min(3, cap // max(1, len({item[1] for item in found}))))
    seen = {}
    lead, rest = [], []
    for item in found:
        seen[item[1]] = seen.get(item[1], 0) + 1
        (lead if seen[item[1]] <= floor else rest).append(item)
    return lead + rest


def session_tag(backend, native_id):
    return f"{backend}:{native_id}"


def _summarize_session(backend, handle):
    info = _summarize_claude_jsonl(handle) if backend == CLAUDE_BACKEND else _backend_call(bs.summarize, handle)
    if info:
        info["id"] = session_tag(info["backend"], info["native_id"])
    return info


def list_sessions(repo_dir, env=None, limit=15, backends=None):
    """Summarize this repo's sessions from every readable backend, newest first, ids tagged <backend>:<id>."""
    if not repo_dir or not os.path.isdir(repo_dir):
        return []
    cap = 15 if limit is None else max(0, int(limit))
    if cap == 0:
        return []
    parsed = []
    for _mtime, backend, _native_id, handle in _priority_order(_discover_sessions(repo_dir, env, backends), cap):
        info = _summarize_session(backend, handle)
        if info:
            parsed.append(info)
            if len(parsed) >= cap:
                break
    parsed.sort(key=lambda s: s["mtime"], reverse=True)
    return parsed


def _session_extent(s):
    """Size label for a session: agy counts steps, a prompt-only record has no transcript, the rest show bytes."""
    if s.get("steps"):
        return f"{s['steps']} steps"
    if not s["size"]:
        return "prompts only"
    return _format_size_label(s["size"])


def format_session_list(repo_dir, env=None, limit=15):
    """Return a concise readable list of this repo's sessions from every readable backend, or ''."""
    sessions = list_sessions(repo_dir, env=env, limit=limit)
    if not sessions:
        return ""
    lines = []
    for s in sessions:
        ts_str = time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime(s["mtime"]))
        kind = "headless" if s["is_sdk"] else "interactive"
        br = f" branch={s['branch']}" if s["branch"] else ""
        line = f"- {s['id']} ({ts_str}, {kind}, {_session_extent(s)}{br})"
        if s["unreadable"]:
            line += " | transcript unreadable"
        if s["first_prompt"] and s["first_prompt"] != s["topic"]:
            line += f" | first: {s['first_prompt']}"
        if s["topic"]:
            line += f" | last: {s['topic']}"
        if s["title"]:
            line += f" | title: {s['title']}"
        if s["compact_summary"]:
            line += f" | summary: {s['compact_summary']}"
        lines.append(line)
    return "\n".join(lines)


def backend_notes():
    """Lines saying which backends this build cannot read, for the end of a session list."""
    notes = []
    if bs is None:
        notes.append(f"Cursor CLI and Antigravity sessions are unavailable ({BACKEND_LOAD_ERROR}).")
    notes.append(UNSUPPORTED_BACKENDS_NOTE)
    return notes


def parse_session_ref(session_ref):
    """(backend, id_or_prefix) for '<backend>:<id>' or a bare id ('' backend); (None, None) when malformed."""
    if not isinstance(session_ref, str):
        return None, None
    ref = session_ref.strip()
    if not ref or len(ref) > 160 or not re.fullmatch(r"[A-Za-z0-9._:-]+", ref):
        return None, None
    backend, sep, native = ref.partition(":")
    if not sep:
        backend, native = "", ref
    if not native or ":" in native or native in (".", ".."):
        return None, None
    return backend.lower(), native


def _resolve_session(repo_dir, session_ref, env=None):
    """Resolve '<backend>:<id>' (or a bare id) to (backend, native_id, handle).

    An id may be abbreviated to a unique prefix of 4+ characters. A bare id is looked up in every
    backend and must match exactly one session. (None, None, None) when nothing, or more than one, matches.
    """
    backend, wanted = parse_session_ref(session_ref)
    if wanted is None or (backend and backend not in SUPPORTED_BACKENDS):
        return None, None, None
    matches = []
    for _mtime, found_backend, native_id, handle in _discover_sessions(repo_dir, env, [backend] if backend else None):
        if native_id == wanted:
            return found_backend, native_id, handle
        if len(wanted) >= 4 and native_id.startswith(wanted):
            matches.append((found_backend, native_id, handle))
    return matches[0] if len(matches) == 1 else (None, None, None)


def _cap_utf8(text, max_bytes):
    raw = text.encode("utf-8")
    if len(raw) <= max_bytes:
        return text
    suffix = "\n...(truncated)"
    sb = suffix.encode("utf-8")
    if max_bytes <= len(sb):
        return raw[:max(0, max_bytes)].decode("utf-8", "ignore")
    return raw[: max_bytes - len(sb)].decode("utf-8", "ignore").rstrip() + suffix


def _claude_session_detail(sid, path, max_bytes):
    """Resume block for a Claude Code session transcript."""
    read_res = _read_jsonl_head_tail(path, head_bytes=32768, tail_bytes=262144)
    if read_res is None:
        return ""
    size, mtime, head_lines, tail_lines = read_res
    parsed = _parse_jsonl_head_tail(head_lines, tail_lines, collect_exchanges=True)

    ts_str = time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime(mtime))
    sz_lbl = _format_size_label(size)
    kind = "headless" if parsed["entrypoint"].startswith("sdk") else "interactive"
    br = f", branch={parsed['branch']}" if parsed["branch"] else ""
    lines = [
        f"[CLAUDE SESSION RESUME: {sid}]",
        f"Session: {session_tag(CLAUDE_BACKEND, sid)} ({ts_str}, {kind}, {sz_lbl}{br})",
        f"Transcript: {path}",
    ]
    if parsed["first_prompt"]:
        lines.append(f"First prompt: {redact_secrets(parsed['first_prompt'])}")
    if parsed["last_prompt"]:
        lines.append(f"Last prompt: {redact_secrets(parsed['last_prompt'])}")
    if parsed["compact_summary"]:
        lines.append(f"Compact summary: {redact_secrets(parsed['compact_summary'])}")
    return _assemble_detail(lines, parsed["exchanges"], max_bytes)


def _backend_session_detail(cand, max_bytes):
    """Resume block for a Cursor CLI or Antigravity session."""
    detail = _backend_call(bs.detail, cand)
    if not detail:
        return ""
    backend, native_id = cand["backend"], cand["native_id"]
    ts_str = time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime(cand["mtime"]))
    lines = [
        f"[{backend.upper()} SESSION RESUME: {native_id}]",
        f"Session: {session_tag(backend, native_id)} ({ts_str}, interactive, {_session_extent(cand)})",
    ]
    if cand["path"]:
        lines.append(f"Transcript: {cand['path']}")
    if detail["unreadable"]:
        lines.append("Note: this transcript could not be read (corrupt, or over the size cap): nothing to restore from it.")
    if detail["title"]:
        lines.append(f"Title: {detail['title']}")
    if detail["first_prompt"]:
        lines.append(f"First prompt: {detail['first_prompt']}")
    if detail["last_prompt"]:
        lines.append(f"Last prompt: {detail['last_prompt']}")
    if backend == "agy":
        lines.append(
            "Note: agy keeps its own replies in a binary format Heimdall does not read, so only the user's prompts are "
            f"shown. Resume the full conversation with `hmd via agy --resume {native_id}`."
        )
    return _assemble_detail(lines, [(role.capitalize(), text) for role, text in detail["turns"]], max_bytes)


def format_session_detail(repo_dir, session_ref, env=None, max_bytes=12000):
    """Render a secret-scrubbed resume detail block for '<backend>:<id>' (or a bare id or unique prefix)."""
    if not repo_dir or not os.path.isdir(repo_dir):
        return ""
    backend, native_id, handle = _resolve_session(repo_dir, session_ref, env=env)
    if backend is None:
        return ""
    if backend == CLAUDE_BACKEND:
        return _claude_session_detail(native_id, handle, max_bytes)
    return _backend_session_detail(handle, max_bytes)


def _assemble_detail(lines, exchanges, max_bytes):
    """Header lines plus as many of the newest exchanges as fit in max_bytes, secret-scrubbed."""
    base = redact_secrets("\n".join(lines))
    cap = max(256, int(max_bytes))
    if exchanges:
        ex_header = "--- RECENT EXCHANGES ---"
        base_cost = len((base + "\n\n" + ex_header).encode("utf-8"))
        selected = []
        used = base_cost
        for role, txt in reversed(exchanges[-24:]):
            entry = redact_secrets(f"{role}: {txt}")
            cost = len(("\n" + entry).encode("utf-8"))
            if used + cost <= cap:
                selected.append(entry)
                used += cost
            elif not selected and cap > base_cost + 32:
                avail = cap - base_cost - 4
                selected.append(_cap_utf8(entry, avail))
                break
            else:
                break
        if selected:
            base = base + "\n\n" + ex_header + "\n" + "\n".join(reversed(selected))
    return _cap_utf8(base, cap)


def format_older_sessions(repo_dir, env=None, exclude_session_id=""):
    """List recent older Claude Code transcripts, prior agy sessions and other-backend sessions for this repo."""
    env = env or os.environ
    sections = []

    # 1. Claude Code sessions under ~/.claude/projects/<slug>/*.jsonl
    parsed = list_sessions(repo_dir, env=env, limit=18, backends=(CLAUDE_BACKEND,))
    # Show interactive CLI sessions first, then newest remaining sessions.
    interactive = [s for s in parsed if not s["is_sdk"]]
    headless = [s for s in parsed if s["is_sdk"]]
    ordered = interactive[:5] + headless[: max(0, 6 - len(interactive[:5]))]
    if ordered:
        lines = []
        for s in ordered:
            ts_str = time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime(s["mtime"]))
            sz_lbl = _format_size_label(s["size"])
            kind = "headless" if s["is_sdk"] else "interactive"
            br = f" branch={s['branch']}" if s["branch"] else ""
            line = f"- Claude {s['native_id'][:8]} ({ts_str}, {kind}, {sz_lbl}{br})"
            if s["topic"]:
                line += f" | last: {s['topic']}"
            if s["compact_summary"]:
                line += f" | summary: {s['compact_summary']}"
            line += f" [{s['path']}]"
            lines.append(line)
        sections.append("--- OLDER CLAUDE SESSIONS (read .jsonl tail only if deeper detail is needed) ---\n" + "\n".join(lines))

    # 2. Prior agy sessions for this repo under $HEIMDALL_HOME/agy-sessions/
    hhome = _heimdall_home(env)
    real_root = os.path.realpath(repo_dir)
    agy_dir = os.path.join(hhome, "agy-sessions")
    listed_agy_ids = set()
    if os.path.isdir(agy_dir) and not os.path.islink(agy_dir):
        prior_agy = []
        for fn in glob.glob(os.path.join(agy_dir, "*.json")):
            raw = _read_regular_file(fn, max_bytes=4096)
            if not raw:
                continue
            try:
                rec = json.loads(raw)
            except Exception:
                continue
            if not isinstance(rec, dict):
                continue
            sid = str(rec.get("conversation_id") or "")
            if not sid or sid == exclude_session_id:
                continue
            rpath = rec.get("repo") or ""
            if rpath and os.path.realpath(rpath) != real_root:
                continue
            prior_agy.append((str(rec.get("started_at") or ""), sid, rec.get("transcript_path") or ""))
        prior_agy.sort(reverse=True)
        if prior_agy:
            alines = []
            for started, sid, tp in prior_agy[:4]:
                listed_agy_ids.add(sid)
                tp_note = f" [{tp}]" if tp else ""
                alines.append(f"- agy {sid[:12]} (started {started or '?'}){tp_note}")
            sections.append("--- PRIOR AGY SESSIONS ---\n" + "\n".join(alines))

    # 3. Cursor CLI / Antigravity sessions for this repo that hmd did not launch (the current agy one excluded)
    other_backends = [b for b in SUPPORTED_BACKENDS if b != CLAUDE_BACKEND]
    others = []
    if other_backends:
        others = [
            s
            for s in list_sessions(repo_dir, env=env, limit=4, backends=other_backends)
            if s["native_id"] != exclude_session_id and s["native_id"] not in listed_agy_ids
        ]
    if others:
        olines = []
        for s in others:
            ts_str = time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime(s["mtime"]))
            line = f"- {session_tag(s['backend'], s['native_id'][:8])} ({ts_str}, {_session_extent(s)})"
            if s["topic"]:
                line += f" | last: {s['topic']}"
            olines.append(line)
        sections.append(
            "--- OTHER BACKEND SESSIONS (/hmd:resume <backend>:<id> loads one into this session) ---\n" + "\n".join(olines)
        )

    return "\n\n".join(sections)


def format_journal_and_notes(repo_dir):
    """Load latest journal entries, recent resume notes, and comprehend orientation cache."""
    chunks = []
    real_root = os.path.realpath(repo_dir)

    jdir = os.path.join(real_root, ".planning", "journal")
    if os.path.isdir(jdir) and not os.path.islink(jdir):
        try:
            jfiles = sorted(
                (fn for fn in os.listdir(jdir) if fn.endswith(".md") and not fn.startswith(".")),
                reverse=True,
            )
        except OSError:
            jfiles = []
        jblocks = []
        for fn in jfiles[:2]:
            txt = _safe_read_rel(repo_dir, f".planning/journal/{fn}", max_bytes=16384)
            if txt.strip():
                tail = "\n".join(txt.strip().splitlines()[-16:])
                jblocks.append(f"[.planning/journal/{fn} (tail)]\n" + _clip(tail, 800))
        if jblocks:
            chunks.append("--- RECENT JOURNAL ENTRIES ---\n" + "\n\n".join(jblocks))

    notes_raw = _safe_read_rel(repo_dir, ".heimdall/resume-notes.ndjson", max_bytes=32768)
    if notes_raw.strip():
        note_lines = [ln.strip() for ln in notes_raw.splitlines() if ln.strip()][-6:]
        formatted = []
        for ln in note_lines:
            try:
                obj = json.loads(ln)
            except Exception:
                continue
            if not isinstance(obj, dict):
                continue
            txt = str(obj.get("text") or "").strip()
            cat = str(obj.get("category") or "note")
            utc = str(obj.get("utc") or "")
            if txt and not txt.startswith("compaction ("):
                formatted.append(f"- [{cat} {utc}] {txt[:220]}")
        if formatted:
            chunks.append("--- RESUME NOTES (.heimdall/resume-notes.ndjson) ---\n" + "\n".join(formatted[-5:]))

    return "\n\n".join(chunks)


def render_context(
    repo_dir,
    env=None,
    max_bytes=DEFAULT_MAX_BYTES,
    include_goal=True,
    include_checkpoint=True,
    include_external=True,
    exclude_session_id="",
):
    """Build capped, prioritized resume + Claude context block for agy/external backends.

    The repository's own files count only when the person trusts it (hmd_repo_trust.py). What earlier sessions left in them is
    then marked as project notes, like in the launcher's prompt; its CLAUDE.md and rules are what Claude Code gives a session in a
    trusted folder, and so are given as they are."""
    if not repo_dir or not os.path.isdir(repo_dir):
        return ""
    env = env or os.environ
    trusted = repo_trusted(repo_dir)

    notes, journal, own = [], "", []
    if include_goal and trusted:
        goal = _read_goal(repo_dir)
        if goal:
            notes.append(
                f"RESTORE GOAL: /goal {redact_secrets(goal)}\nContinue toward this goal from the checkpoint and prior history below."
            )
    if include_checkpoint and trusted:
        notes += [format_checkpoint(repo_dir), format_state(repo_dir)]
    if include_external:
        if trusted:
            notes.append(format_agent_memory(repo_dir))
            journal = format_journal_and_notes(repo_dir)
        own = [
            format_memory(repo_dir, env=env),
            format_claude_docs(repo_dir, env=env, repo_files=trusted),
            format_older_sessions(repo_dir, env=env, exclude_session_id=exclude_session_id),
        ]
    noted = "\n\n".join(sec.strip() for sec in notes if sec.strip())

    header = "[CLAUDE & PROJECT RESUME CONTEXT]"
    out_parts = [header]
    used = len(header.encode("utf-8"))
    for sec, is_note in [(noted, True)] + [(sec, False) for sec in own] + [(journal, True)]:
        body = sec.strip()
        if not body:
            continue
        text = _trust.fence(body).strip() if is_note else body
        room = max_bytes - used - 2  # the blank line between two sections
        size = len(text.encode("utf-8"))
        if size <= room:
            out_parts.append(text)
            used += size + 2
            continue
        room -= size - len(body.encode("utf-8"))  # the marks stay whole: only what is between them is cut
        if room >= 300:
            body = _clip(body, room)
            out_parts.append(_trust.fence(body).strip() if is_note else body)
        break
    if len(out_parts) <= 1:
        return ""
    return "\n\n".join(out_parts)


def main(argv=None):
    p = argparse.ArgumentParser(prog="hmd_agy_context", description="Render Claude & checkpoint resume context for agy")
    p.add_argument("--repo", default=".")
    p.add_argument("--max-bytes", type=int, default=DEFAULT_MAX_BYTES)
    p.add_argument("--no-goal", action="store_true")
    p.add_argument("--no-checkpoint", action="store_true")
    p.add_argument("--no-external", action="store_true")
    p.add_argument("--exclude-session", default="")
    p.add_argument(
        "--list-sessions",
        action="store_true",
        help="List the workspace's sessions from every readable backend (ids tagged claude:, cursor:, agy:)",
    )
    p.add_argument(
        "--session",
        default="",
        help="Render detailed context for one session: <backend>:<id>, or a bare id or unique prefix",
    )
    p.add_argument("--limit", type=int, default=15, help="Max sessions for --list-sessions")
    p.add_argument("--json", action="store_true", dest="as_json", help="Emit JSON for --list-sessions")
    args = p.parse_args(argv)
    if args.list_sessions:
        if args.as_json:
            sys.stdout.write(json.dumps(list_sessions(args.repo, limit=args.limit), indent=2) + "\n")
        else:
            txt = format_session_list(args.repo, limit=args.limit)
            if txt:
                sys.stdout.write(txt + "\n" + "".join(f"({note})\n" for note in backend_notes()))
        return 0
    if args.session:
        txt = format_session_detail(args.repo, args.session, max_bytes=max(512, args.max_bytes))
        if txt:
            sys.stdout.write(txt + "\n")
            return 0
        backend, _ = parse_session_ref(args.session)
        if backend in ("codex", "grok"):
            sys.stderr.write(UNSUPPORTED_BACKENDS_NOTE + "\n")
        else:
            sys.stderr.write(
                f"No session matching {args.session!r} in this workspace. "
                "List ids with --list-sessions (claude:<id>, cursor:<id>, agy:<id>).\n"
            )
        return 1
    txt = render_context(
        args.repo,
        max_bytes=max(512, args.max_bytes),
        include_goal=not args.no_goal,
        include_checkpoint=not args.no_checkpoint,
        include_external=not args.no_external,
        exclude_session_id=args.exclude_session,
    )
    if txt:
        sys.stdout.write(txt + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
