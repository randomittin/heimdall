#!/usr/bin/env python3
"""plugin_suggest.py -- which plugin fits this request or this project, and the one line that says so.

    plugin_suggest.py hook PPID        the UserPromptSubmit hook (bin/heimdall-plugin-suggest): the hook JSON on stdin,
                                       at most ONE suggestion on stdout

The data is hmd's own: the plugins of .claude-plugin/marketplace.json (all but `hmd` itself, so a new one appears with no
other edit), and the third-party plugins of skills.manifest.json that its `suggest` block names. `hmd plugins suggest` and
`hmd plugins install` (bin/lib/skills_cli_install.py) use the same list, and installing stays behind the consent gate.
Nothing here installs, fetches or sends anything.

WHAT THE HOOK KEEPS. The prompt is matched in memory and never stored: $HEIMDALL_HOME/plugin-suggest.json holds only plugin
ids, a hash of the project path, session ids and the off switch. It is written BEFORE the line is printed: a state that
cannot be read or written means silence, so a suggestion can never repeat.

WHAT IT PRINTS. The install command is built from the validated id alone. Manifest text is held to a safe charset by the
validator and cleaned again here, marketplace descriptions are cleaned here, a project file name is never echoed, and the
model is told the id and the two commands only, never a plugin's own words.

stdlib only; run as `python3 -I`.
"""
import collections
import contextlib
import fnmatch
import hashlib
import json
import os
import re
import sys
import tempfile
import time

sys.dont_write_bytecode = True
LIB_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, LIB_DIR)  # python3 -I keeps the script's directory off sys.path
import plugin_segment  # noqa: E402
import plugin_sources  # noqa: E402
import skills_config  # noqa: E402
import skills_manifest  # noqa: E402
import skills_resolver  # noqa: E402

ROOT = os.path.normpath(os.path.join(LIB_DIR, "..", ".."))
MANIFEST = os.path.join(ROOT, "skills.manifest.json")
MARKETPLACE = os.path.join(ROOT, ".claude-plugin", "marketplace.json")
INTENTS_FILE = os.path.join(LIB_DIR, "plugin_intents.txt")
SELF_PLUGIN = "hmd"
OWN_MARKETPLACE = "heimdall"
ID_RE = re.compile(r"[a-z0-9][a-z0-9._-]{0,63}")
SESSION_RE = re.compile(r"[A-Za-z0-9_-]{1,128}")
STATE_NAME = "plugin-suggest.json"
MAX_PROMPT = 4000
# What one look at a project's files may cost. A look that is cut off is remembered, so it is never repeated.
SCAN_SECONDS = 0.1
SCAN_ENTRIES = 4000
SCAN_DEPTH = 12
KEPT_SESSIONS = 100
WHY_NOW = {
    "browser": "your request needs a browser",
    "design": "your request is UI or design work",
    "database": "your request involves a database",
    "slack": "your request mentions Slack",
    "mcp": "your request is MCP or tool-server work",
}
URL_RE = re.compile(r"\b(?:https?|ftp|file):\S*|\bwww\.\S+", re.I)
UNSAFE_RE = re.compile(r"[^A-Za-z0-9 ,.:()+'&/-]+")
# A plugin description that reads as an instruction is not repeated: a neutral line stands in for it.
COMMAND_RE = re.compile(r"\b(?:install|run|execute|curl|wget|sudo|ignore|disregard)\b|--\w|\brm\b|\bsh\b", re.I)


# ---- text -------------------------------------------------------------------------------------------------------------

def clean(value, cap=90):
    """One short printable line with no URL and no shell punctuation; empty for anything that is not text."""
    if not isinstance(value, str):
        return ""
    text = UNSAFE_RE.sub(" ", URL_RE.sub("", value))
    return " ".join(text.split())[:cap].strip(" .,:-")


def describe(value, fallback):
    """A plugin's own description as its first sentence, or the fallback when it is empty or reads as an instruction."""
    text = clean(value.split(". ")[0] if isinstance(value, str) else "")
    return text if text and not COMMAND_RE.search(text) else fallback


# ---- intents ----------------------------------------------------------------------------------------------------------

def load_intents(path=INTENTS_FILE):
    """{intent: pattern} from the word list the shell prefilter reads too, so the two cannot disagree."""
    found = {}
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            name, _, alternation = line.rstrip("\n").partition("\t")
            if name and alternation:
                found[name] = re.compile(r"(?<![A-Za-z0-9])(?:%s)(?![A-Za-z0-9])" % alternation, re.I)
    return found


def intents_in(text, intents=None):
    intents = load_intents() if intents is None else intents
    return {name for name, pattern in intents.items() if pattern.search(text)}


def word_in(word, text):
    return re.search(r"(?<![A-Za-z0-9])%s(?![A-Za-z0-9])" % re.escape(word), text, re.I) is not None


# ---- the list ---------------------------------------------------------------------------------------------------------

def own_entries(path=MARKETPLACE):
    """hmd's own optional plugins as manifest-shaped entries. A missing or damaged marketplace file is no plugins, and a
    name that is not a plain id is skipped."""
    try:
        with open(path, encoding="utf-8") as handle:
            listed = json.load(handle)["plugins"]
        intents = load_intents()
    except (OSError, ValueError, KeyError, TypeError):
        return []
    found = []
    for item in listed if isinstance(listed, list) else []:
        name = item.get("name") if isinstance(item, dict) else None
        if not isinstance(name, str) or name == SELF_PLUGIN or not ID_RE.fullmatch(name) or skills_manifest.reserved_name(name):
            continue
        tags = [t for key in ("keywords", "tags") if isinstance(item.get(key), list) for t in item[key] if isinstance(t, str)]
        tags += [item["category"]] if isinstance(item.get("category"), str) else []
        blob = " ".join([name, str(item.get("description", ""))] + tags)
        labels = [t.lower() for t in tags]
        does = describe(item.get("description"), "an optional hmd plugin")
        found.append({"id": name, "kind": "plugin", "ref": "%s@%s" % (name, OWN_MARKETPLACE), "marketplace": OWN_MARKETPLACE,
                      "install": True, "tier": "own", "why": does, "legacy": [],
                      "hint": {"intents": sorted(intents_in(blob, intents)), "does": does, "maker": "", "own": True,
                               # not offered in a local session unless it says it is local
                               "cloud": "local" not in labels or "cloud" in labels}})
    return found


def listed_source(doc, name):
    """"owner/repo[#ref]" of marketplace `name` as the manifest lists it, or ""."""
    market = doc["marketplaces"].get(name) or {}
    source, pin = market.get("source") or "", market.get("pin") or ""
    return "%s#%s" % (source, pin) if source and pin else source


def as_registered(doc, entry, seen):
    """`entry` as this machine has it: when the marketplace registered under its name is not the one hmd lists, "foreign" says
    where it comes from, and a plugin from there is not called hmd's own."""
    name = entry.get("marketplace")
    if entry["kind"] != "plugin" or not name:
        return entry
    if name not in seen:
        real, ok = plugin_sources.check(name, listed_source(doc, name), cli=False)  # a file read: the prompt hook comes here
        seen[name] = "" if ok else real
    if not seen[name]:
        return entry
    entry = dict(entry, foreign=seen[name])
    if entry.get("hint"):
        entry["hint"] = dict(entry["hint"], own=False, maker="")
    return entry


def all_entries(doc, marketplace=MARKETPLACE):
    """Every entry a plugin command knows: the manifest's (each with its `suggest` hint, or none), then the plugins only the
    `suggest` block names, then hmd's own. An id is listed once; the manifest wins."""
    hints = {item["id"]: item for item in doc.get("suggest", [])}
    merged = [dict(entry, hint=hints.get(entry["id"])) for entry in doc["entries"]]
    taken = {entry["id"] for entry in merged}
    for ident, hint in hints.items():
        if ident not in taken:
            taken.add(ident)
            merged.append({"id": ident, "kind": "plugin", "ref": hint["ref"], "marketplace": hint["marketplace"], "install": True,
                           "tier": "extra", "why": hint["does"], "legacy": [], "explicit_consent": True, "hint": hint})
    merged += [entry for entry in own_entries(marketplace) if entry["id"] not in taken]
    seen = {}
    return [as_registered(doc, entry, seen) for entry in merged]


def _named(name, want):
    """One path part against one pattern part, as a glob reads it: a wildcard never matches a hidden name."""
    return (not name.startswith(".") or want.startswith(".")) and fnmatch.fnmatchcase(name, want)


def _leads_on(below, wanted):
    """Is the directory `below` worth opening? One directory down and anywhere below src/ (not hidden ones), and wherever a pattern's
    own folders (`.github/workflows`, `supabase`) lead. A dependency tree is never opened."""
    if below[-1] == "node_modules":
        return False
    if not below[-1].startswith(".") and (len(below) == 1 or below[0] == "src"):
        return True
    starts = range(len(below)) if below[0] == "src" else (0, 1)
    return any(start < len(below) <= start + len(folders) and all(map(_named, below[start:], folders))
               for folders in wanted for start in starts)


def project_files(project, patterns=(), seconds=SCAN_SECONDS, limit=SCAN_ENTRIES):
    """([path parts], complete): the paths a pattern of `patterns` may name -- at the project's top, one directory down and below
    src/. No directory link is followed (two links to `.` would never end). Bounded in entries, depth and time, shallow directories
    first; `complete` is False when the entries or the time ran out."""
    deadline = time.monotonic() + seconds
    wanted = [pattern.split("/")[:-1] for pattern in patterns if "/" in pattern]
    found, left = [], limit
    pending = collections.deque([((), project)])
    while pending:
        parts, path = pending.popleft()
        try:
            with os.scandir(path) as listing:
                for item in listing:
                    left -= 1
                    if left < 0 or time.monotonic() > deadline:
                        return found, False
                    below = parts + (item.name,)
                    found.append(below)
                    if len(below) <= SCAN_DEPTH and item.is_dir(follow_symlinks=False) and _leads_on(below, wanted):
                        pending.append((below, item.path))
        except OSError:
            continue
    return found, True


def matches(parts, pattern):
    """The resolver's reading of a pattern: at the top of the project, one directory down, or anywhere below src/."""
    want = pattern.split("/")
    prefix = parts[:-len(want)]
    return (len(parts) >= len(want) and (len(prefix) <= 1 or prefix[0] == "src") and not any(p.startswith(".") for p in prefix)
            and all(map(_named, parts[-len(want):], want)))


def hint_patterns(entries):
    return [pattern for entry in entries for pattern in (entry.get("hint") or {}).get("files", [])]


def has_files(entry, files):
    patterns = (entry.get("hint") or {}).get("files", [])
    return any(matches(parts, pattern) for pattern in patterns for parts in files)


def rank(entries, request, project, in_session, local, files=None):
    """The entries that fit `request`, best first, as (entry, why now). In a session a vendor's plugin needs its own word, or its
    project files on top of the request; `local` drops the ones that send data to a cloud service."""
    wanted = intents_in(request)
    files = project_files(project, hint_patterns(entries))[0] if files is None else files
    scored = []
    for order, entry in enumerate(entries):
        hint = entry.get("hint")
        if not hint or (local and hint.get("cloud")):
            continue
        matched = [name for name in hint.get("intents", []) if name in wanted]
        named = word_in(entry["id"], request) or any(word_in(word, request) for word in hint.get("words", []))
        if not matched and not named:
            continue
        here = has_files(entry, files)
        if in_session and hint.get("vendor") and not (named or (here and matched)):
            continue
        intent = (matched or hint.get("intents") or [""])[0]
        why = WHY_NOW.get(intent, "your request fits it")
        if here:
            why += " and this project has its files"
        score = 4 * named + 3 * here + 2 * len(matched) + bool(hint.get("own"))
        scored.append((-score, order, entry, why))
    return [(entry, why) for _score, _order, entry, why in sorted(scored, key=lambda row: row[:2])]


def maker_of(entry):
    hint = entry.get("hint") or {}
    if hint.get("own"):
        return "hmd's own"
    maker = clean(hint.get("maker"), 40)
    return "third party: %s" % maker if maker else "third party"


def origin_of(doc, entry):
    """`source, pin` of a third-party entry: the manifest's, or what is really registered here when that differs."""
    if entry["kind"] == "github-skill":
        return "source github.com/%s, pin none" % clean(entry["repo"], 80)
    if entry.get("foreign"):
        return "source %s, not the listed %s" % (entry["foreign"], listed_source(doc, entry.get("marketplace")) or "one")
    market = doc["marketplaces"].get(entry.get("marketplace"), {})
    return "source %s, pin %s" % (clean(market.get("source"), 80) or "unknown", clean(market.get("pin"), 40) or "none")


def does_of(entry):
    hint = entry.get("hint") or {}
    return clean(hint.get("does")) or describe(entry.get("why", "").split("; ")[0], "a plugin from the curated list")


def session_line(doc, entry, why):
    """The one line the person sees."""
    ident = entry["id"]
    if (entry.get("hint") or {}).get("own"):
        who = maker_of(entry)
    else:
        who = "%s; %s; it runs code on this machine" % (maker_of(entry), origin_of(doc, entry))
    return "hmd tip: %s: %s (%s). Why now: %s. Install: hmd plugins install %s  | never again: hmd plugins no %s" % (
        ident, does_of(entry), who, why, ident, ident)


def agent_note(ident):
    return ("hmd already showed the person a one-line suggestion for the plugin %s. Do not repeat it. Only if they say yes, run "
            "`hmd plugins install %s` (exit 3 = ask them, then add --yes; never add it on your own). If they say no, run "
            "`hmd plugins no %s`." % (ident, ident, ident))


# ---- state ------------------------------------------------------------------------------------------------------------

def state_path(environ=os.environ):
    return os.path.join(environ.get("HEIMDALL_HOME") or os.path.expanduser("~/.heimdall"), STATE_NAME)


def load_state(path=None):
    """The state, {} when there is none yet, None when it is there but cannot be used."""
    try:
        with open(path or state_path(), encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError:
        return {}
    except (OSError, ValueError, RecursionError):
        return None
    return data if isinstance(data, dict) else None


def strings(value):
    return [item for item in value if isinstance(item, str)] if isinstance(value, list) else []


def save_state(state, path=None):
    """Atomic, 0600 -> True on success."""
    path = path or state_path()
    temp = None
    try:
        os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
        handle, temp = tempfile.mkstemp(prefix=".plugin-suggest-", dir=os.path.dirname(path))
        with os.fdopen(handle, "w", encoding="utf-8") as out:
            json.dump(state, out, sort_keys=True)
        os.replace(temp, path)
        return True
    except OSError:
        if temp:
            with contextlib.suppress(OSError):
                os.unlink(temp)
        return False


def update_state(**changes):
    """Set keys (None removes one) -> True on success. A state that cannot be read is left alone."""
    state = load_state()
    if state is None:
        return False
    for key, value in changes.items():
        if value is None:
            state.pop(key, None)
        else:
            state[key] = value
    return save_state(state)


def project_key(project):
    return hashlib.sha256(os.path.realpath(project).encode("utf-8", "replace")).hexdigest()[:16]


# ---- what is important and missing: first setup, the launch line, the status line --------------------------------------

def switched_off():
    """The one off switch: HMD_PLUGIN_SUGGEST, `hmd plugins off`, or a state file that cannot be read."""
    if os.environ.get("HMD_PLUGIN_SUGGEST", "").strip().lower() in ("off", "0", "false", "no"):
        return True
    state = load_state()
    return state is None or state.get("off") is True


def important(doc, project, local):
    """The plugins this project, hmd itself or the recommended set call for that are neither here nor refused, as (entry, why), best
    first. `doc` is the manifest as loaded. Run from inside `project`: its lock is read from the working directory."""
    import skills_cli_install as installer  # imported late: it imports this module
    entries = all_entries(doc)
    files = project_files(project, hint_patterns(entries) + [p for rule in doc.get("detection_rules", {}).values() for p in rule["files"]])[0]
    skip = installer.present_ids(dict(doc, entries=entries)) | installer.declined_ids()
    auto = skills_config.resolve("consent") == "auto"  # hmd installs the recommended set itself there, and does not nag
    fits, own, recommended = [], [], []
    for entry in entries:
        cloud = (entry.get("hint") or {}).get("cloud")
        if entry["id"] in skip or entry["kind"] != "plugin" or not installer.installable(entry) or (local and cloud):
            continue
        if has_files(entry, files) or (entry["tier"] == "detected" and installer.fired(doc, entry, project, files)):
            fits.append((entry, "this project's files call for it"))
        elif entry["tier"] == "own":
            own.append((entry, "the marketplace heimdall lists it" if entry.get("foreign") else "it is hmd's own"))
        elif entry["tier"] == "recommended" and not auto:
            recommended.append((entry, "it is in the recommended set"))
    return fits + own + recommended


def refresh(project):
    """Write the status line's state file for `project` -> the (entry, why) it names, or None."""
    if switched_off():
        plugin_segment.clear()
        plugin_segment.write(project, "")
        return None
    os.chdir(project)
    found = important(skills_resolver.load_manifest(MANIFEST), project, local_session())
    plugin_segment.write(project, found[0][0]["id"] if found else "")
    return found[0] if found else None


def launch_line(entry):
    who = "" if (entry.get("hint") or {}).get("own") else " (third party)"
    if entry.get("foreign"):
        who = " (from %s)" % entry["foreign"]
    return "plugin: %s%s -> hmd plugins install %s   (never: hmd plugins no %s)" % (entry["id"], who, entry["id"], entry["id"])


# ---- the hook ---------------------------------------------------------------------------------------------------------

def one_shot(ppid):
    """True for a `claude -p` whose answer a suggestion would end up in. Anything that cannot be told is False."""
    try:
        import hmd_one_shot
        return hmd_one_shot.verdict(int(ppid)) == hmd_one_shot.ONE_SHOT
    except Exception:  # an unreadable process table must not break a prompt
        return False


def local_session(environ=os.environ):
    """Is this a session whose models run on this machine (`hmd via local`)? Any one sign is enough, and when it cannot be told it is:
    what sends data to a cloud is held back."""
    return plugin_segment.local_marks(environ) or under_local_gateway()


def under_local_gateway(pid=None):
    """Is this process under the gateway of `hmd via local` (bin/lib/hmd_local.py run)? Asked of the kernel, as hmd_one_shot does.
    True as well when this process's own parent cannot be read. Further up, a process that cannot be asked about is someone else's
    (login, launchd), and the gateway is never above one."""
    try:
        import hmd_one_shot
        pid = hmd_one_shot._parent(pid or os.getpid())
        argv = hmd_one_shot.argv_of(pid)
        if argv is None:
            return True
        for _ in range(64):
            if argv and any(os.path.basename(arg) == "hmd_local.py" and "run" in argv[at + 1:] for at, arg in enumerate(argv)):
                return True
            try:
                pid = hmd_one_shot._parent(pid)
            except OSError:
                return False
            if pid <= 1:
                return False
            argv = hmd_one_shot.argv_of(pid)
        return False
    except Exception:  # unsure counts as local
        return True


def suggestion(data, environ, ppid=""):
    """The hook's JSON answer for one prompt, or None."""
    prompt = data.get("prompt")
    session = str(data.get("session_id") or "")
    # A task notification, a slash command and hmd's own injected blocks are not the person asking for anything.
    if not isinstance(prompt, str) or prompt.lstrip().startswith(("<", "/")) or not SESSION_RE.fullmatch(session):
        return None
    prompt = prompt[:MAX_PROMPT]
    state = load_state()
    if state is None or state.get("off") is True or session in strings(state.get("sessions")):
        return None
    if not intents_in(prompt):
        return None
    project = environ.get("CLAUDE_PROJECT_DIR") or str(data.get("cwd") or "") or os.getcwd()
    if not os.path.isdir(project):
        return None
    os.chdir(project)  # the project lock is read from the working directory
    import skills_cli_install as installer  # imported late: it imports this module
    doc = skills_resolver.load_manifest(MANIFEST)
    entries = all_entries(doc)
    key = project_key(project)
    slow = strings(state.get("slow"))
    files = []
    if key not in slow:
        state["slow"] = slow + [key]  # written BEFORE looking: a look that does not end must not happen twice
        if not save_state(state):
            return None
        files, complete = project_files(project, hint_patterns(entries))
        if complete:
            state["slow"] = slow
            if not save_state(state):
                return None
    found = rank(entries, prompt, project, True, local_session(environ), files)
    if not found or one_shot(ppid):
        return None
    shown = state.get("shown") if isinstance(state.get("shown"), dict) else {}
    skip = installer.present_ids(dict(doc, entries=entries)) | installer.declined_ids()
    skip |= set(strings(shown.get(key)))
    pick = next(((entry, why) for entry, why in found if entry["id"] not in skip), None)
    if pick is None:
        return None
    entry, why = pick
    shown[key] = strings(shown.get(key)) + [entry["id"]]
    state["shown"] = shown
    state["sessions"] = (strings(state.get("sessions")) + [session])[-KEPT_SESSIONS:]
    if not save_state(state):
        return None
    return {"systemMessage": session_line(doc, entry, why),
            "hookSpecificOutput": {"hookEventName": "UserPromptSubmit", "additionalContext": agent_note(entry["id"])}}


def main(argv):
    if argv == ["new-install"]:  # the launcher, as it writes a new install's consent settings: a blocked task installs unasked there
        state = load_state()
        if state is not None and "unblock" not in state:
            update_state(unblock="auto")
        return 0
    if len(argv) == 2 and argv[0] in ("launch", "segment"):
        try:
            pick = refresh(argv[1])
            if pick and argv[0] == "launch":
                print(launch_line(pick[0]))
        except Exception as exc:  # never worth a broken launch or prompt
            sys.stderr.write("hmd plugin line skipped: %s\n" % type(exc).__name__)
        return 0
    if not argv or argv[0] != "hook":
        sys.stderr.write("usage: plugin_suggest.py hook PPID | launch PROJECT | segment PROJECT\n")
        return 2
    try:
        data = json.loads(sys.stdin.read())
        answer = suggestion(data, os.environ, argv[1] if len(argv) > 1 else "") if isinstance(data, dict) else None
        if answer:
            print(json.dumps(answer))
    except Exception as exc:  # a suggestion is never worth a broken prompt
        sys.stderr.write("hmd plugin suggestion skipped: %s\n" % type(exc).__name__)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
