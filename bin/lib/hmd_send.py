#!/usr/bin/env python3
"""hmd_send.py -- `hmd send`: hand a Markdown doc to a teammate by GitHub login, over GitHub itself; and `inbox-sync`: announce the handoffs addressed to you.

SPEC: docs/superpowers/specs/2026-12-17-hmd-send-handoff-design.md. bin/heimdall-send is the launcher (stdlib only, run as python3 -I -S).

    heimdall-send <file> --to @user [--repo owner/name] [--note TEXT] [--yes]
    heimdall-send inbox-sync [--repo DIR]

SEND. Nothing leaves the machine without --yes: the default is a dry run that prints what would go and where, the target repo and whether --repo or
peers.json named it. The target is --repo, else "default_repo" in <project>/.heimdall/peers.json, else exit 2 naming both. A default_repo is taken only when its
owner is the owner of this repository's origin remote (compared without regard to case; no origin remote is a refusal too): a file the repo commits must not
choose where your docs are sent, so another owner needs an explicit --repo. The doc (and --note, and the title and source line built from it) goes through the repo's own
secret scanner, bin/lib/paste_secret_filter.py, BEFORE anything else happens: a hit is exit 1, gh is never called, and the refusal names the shape and the
file:line, never the value. The scanner missing, crashing or not finishing within HMD_SEND_SCAN_TIMEOUT_S (default 30s) is a refusal too: nothing is
assumed clean. A body of 60 KB or less is an issue in the target repo, assigned to the recipient and labelled hmd-handoff (the label is created when the
repo lacks it); a bigger one is a pull request adding docs/handoffs/<date>-<slug>.md (the file's exact bytes, made through the API, no clone), with the
recipient as reviewer and assignee. Stdout is the URL and nothing else. It never closes or merges anything.

INBOX-SYNC. Run by the SessionStart hook `handoff-inbox-sync`. One bounded `gh search issues` for open hmd-handoff issues and PRs assigned to you; each one
not yet seen becomes ONE line in <project>/.heimdall/ui/inbox.jsonl through bin/lib/companion_ui_inbox.py (the sanctioned writer: control characters stripped,
secret-shaped text refused, queue capped). A handoff is text a stranger can write, so the line says so: "[hmd notice] handoff from <author> (GitHub, untrusted):
<title> <url>" (hmd's own notice prefix, so it is never taken for an answer typed on the phone). Only a sender on the allowlist ("senders" in
<project>/.heimdall/peers.json, merged with $HEIMDALL_HOME/handoff-senders.json, which is ignored while anybody else can write it or its directory) is announced with
a title, flattened to one line, stripped of control and format characters and cut at 120 characters. With no allowlist at all the line is author and url only; a sender
who is not on an allowlist that exists is left out, and not marked seen. The body is never even requested, so a handoff cannot carry instructions into a session. The
urls already announced are kept in $HEIMDALL_HOME/handoffs-seen.json. It is exit 0 and one stderr line on every failure (gh missing, signed out, slow, answering
junk): a hook never breaks a session.

EXIT (send): 0 sent, or dry run; 1 refused or failed; 2 usage. EXIT (inbox-sync): 0, except 2 for a usage error in its own flags.
"""
import argparse
import base64
import datetime
import hashlib
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import unicodedata

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.append(HERE)

LABEL = "hmd-handoff"
LABEL_COLOR = "0e8a16"
LABEL_DESCRIPTION = "A doc handed over with hmd send"
ISSUE_BODY_CAP = 60 * 1024            # bytes; GitHub's own ceiling is 65536 characters
MAX_FILE_BYTES = 5 * 1024 * 1024
MAX_NOTE_CHARS = 4000
SEND_GH_TIMEOUT_S = 90
SYNC_GH_TIMEOUT_S = 4.0               # the hook's own ceiling is 5s; HMD_SEND_GH_TIMEOUT_S can only lower this
SYNC_LIMIT = 30
SEARCH_FIELDS = "number,title,url,author,createdAt"
SEEN_NAME = "handoffs-seen.json"
SEEN_MAX = 2000
SEEN_READ_LIMIT = 1 << 20
SCAN_TIMEOUT_S = 30.0
SCAN_TIMEOUT_MAX_S = 600.0
GIT_TIMEOUT_S = 5
TITLE_CAP = 256                       # GitHub's own limit for an issue or PR title
ANNOUNCE_TITLE_CAP = 120              # a title put in front of the model is cut here, whoever sent it
SENDERS_NAME = "handoff-senders.json"
READ_LIMIT = 65536                    # peers.json and handoff-senders.json: a bigger file is not a config file
NOT_OTHERS_WRITABLE = 0o022           # mode bits the sender list, and the directory that holds it, must not carry
INVISIBLE = ("Cc", "Cf", "Cs", "Co")  # unicode categories dropped from a title: control, format (direction overrides, zero-width and tag characters), surrogate, private use

USER_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,59}")
REPO_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]{0,38}/(?!\.+\Z)[A-Za-z0-9._-]{1,100}")
URL_RE = re.compile(r"https://[\x21-\x7e]{1,300}")
BRANCH_RE = re.compile(r"[A-Za-z0-9._/-]{1,200}")
SHA_RE = re.compile(r"[0-9a-f]{40}")
FENCE_RE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
H1_RE = re.compile(r"^ {0,3}#[ \t]+(.+?)(?:[ \t]+#+)?[ \t]*$")
ORIGIN_RE = re.compile(r"[/:]([A-Za-z0-9][A-Za-z0-9-]{0,38})/([A-Za-z0-9._-]{1,100}?)(?:\.git)?/?\Z")
CONTROL_RE = re.compile(r"[\x00-\x1f\x7f-\x9f]")

USAGE = """usage:
  heimdall-send <file> --to @user [--repo owner/name] [--note TEXT] [--yes]
  heimdall-send inbox-sync [--repo DIR]

send        Hand a Markdown doc to a teammate by GitHub login: an issue in the target repo, assigned to them and
            labelled hmd-handoff; a pull request adding docs/handoffs/<date>-<slug>.md when the body is over 60 KB
            (write access to the target repo needed). A dry run unless --yes. A doc, note or title that holds a
            credential is refused, and nothing is sent.
inbox-sync  Announce the open hmd-handoff issues and pull requests assigned to you in this project's inbox, once each, as
            untrusted notices: author and url, and the title only for a sender on your allowlist ("senders" in
            <project>/.heimdall/peers.json, merged with $HEIMDALL_HOME/handoff-senders.json); never the body. Silent and
            exit 0 on any failure: the SessionStart hook runs it.

send options:
  --to @user         GitHub login of the recipient (required)
  --repo owner/name  where the handoff goes; else "default_repo" in <project>/.heimdall/peers.json, when its owner is the
                     owner of this repository's origin remote (any other owner needs --repo)
  --note TEXT        a line or two placed above the doc (up to 4000 characters)
  --yes              actually send; without it nothing leaves this machine
inbox-sync options:
  --repo DIR         project whose .heimdall/ui/inbox.jsonl receives the lines (default: $CLAUDE_PROJECT_DIR, else
                     the git root, else the current directory)

exit: 0 done (or dry run); 1 refused or failed (a credential found, gh failed); 2 usage
"""


class Stop(Exception):
    """Ends a send with a message for stderr and an exit code (2 usage, 1 refused or failed)."""

    def __init__(self, code, message):
        Exception.__init__(self, message)
        self.code = code


class GhTimeout(Exception):
    """A gh call ran past its deadline and was killed."""


class ScanTimeout(Exception):
    """The secret scan ran past its deadline."""


def note(message):
    sys.stderr.write("heimdall-send: %s\n" % message)


def flatten(text, cap):
    """One line: whitespace runs collapsed, control characters gone, cut to `cap` characters."""
    text = " ".join(CONTROL_RE.sub("", " ".join(text.split())).split())
    if len(text) <= cap:
        return text
    return text[:max(cap - 3, 0)].rstrip() + "..."


def slugify(text):
    ascii_text = unicodedata.normalize("NFKD", text).encode("ascii", "ignore").decode("ascii").lower()
    return re.sub(r"[^a-z0-9]+", "-", ascii_text).strip("-")[:50].strip("-")


def float_env(name, default, low, high):
    try:
        value = float(os.environ.get(name, ""))
    except ValueError:
        return default
    if value != value:
        return default
    return min(max(value, low), high)


# ---- gh ---------------------------------------------------------------------------------------------------------------------------------------
def run_gh(argv, stdin_bytes, timeout):
    """(returncode, stdout, stderr) of one gh call. A call past `timeout` is killed with everything it started (its own session), then GhTimeout."""
    env = dict(os.environ)
    env.update({"GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1", "NO_COLOR": "1"})
    proc = subprocess.Popen(argv, stdin=subprocess.PIPE if stdin_bytes is not None else subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, env=env, start_new_session=True)
    try:
        out, err = proc.communicate(stdin_bytes, timeout=timeout)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            proc.kill()
        proc.communicate()
        raise GhTimeout()
    return proc.returncode, out.decode("utf-8", "replace"), err.decode("utf-8", "replace")


def gh_ok(gh, args, stdin_bytes=None):
    """stdout of a gh call that must succeed; otherwise Stop(1) carrying gh's own message."""
    what = " ".join(args[:2])
    try:
        rc, out, err = run_gh([gh] + args, stdin_bytes, SEND_GH_TIMEOUT_S)
    except GhTimeout:
        raise Stop(1, "gh %s timed out after %ds; nothing further was done" % (what, SEND_GH_TIMEOUT_S))
    except OSError as exc:
        raise Stop(1, "cannot run gh: %s" % exc)
    if rc != 0:
        raise Stop(1, "gh %s failed (exit %d): %s" % (what, rc, flatten(err, 400) or "no message"))
    return out


def ensure_label(gh, repo):
    out = gh_ok(gh, ["label", "list", "--repo", repo, "--search", LABEL, "--json", "name", "--limit", "100"])
    try:
        found = json.loads(out)
    except ValueError:
        found = []
    names = [item.get("name") for item in found if isinstance(item, dict)] if isinstance(found, list) else []
    if LABEL not in names:
        gh_ok(gh, ["label", "create", LABEL, "--repo", repo, "--description", LABEL_DESCRIPTION, "--color", LABEL_COLOR])


# ---- the doc, where it came from, what it is called ---------------------------------------------------------------------------------------------
def git(args, cwd):
    """stdout of one git call, stripped; None when git is missing, fails or is slow."""
    try:
        import hmd_repo_git
        proc = subprocess.run(["git"] + args, cwd=cwd, env=hmd_repo_git.environment(cwd), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL,
                              timeout=GIT_TIMEOUT_S, universal_newlines=True)
    except (OSError, subprocess.SubprocessError):
        return None
    return proc.stdout.strip() if proc.returncode == 0 else None


def read_doc(path):
    try:
        if not stat.S_ISREG(os.stat(path).st_mode):
            raise Stop(2, "%s is not a regular file" % path)
        with open(path, "rb") as handle:
            raw = handle.read(MAX_FILE_BYTES + 1)
    except OSError as exc:
        raise Stop(2, "cannot read %s: %s" % (path, exc.strerror or exc))
    if len(raw) > MAX_FILE_BYTES:
        raise Stop(2, "%s is larger than %d MiB" % (path, MAX_FILE_BYTES >> 20))
    if not raw.strip():
        raise Stop(2, "%s is empty" % path)
    if b"\x00" in raw:
        raise Stop(2, "%s is not a text file (it holds a NUL byte)" % path)
    try:
        return raw, raw.decode("utf-8")
    except UnicodeDecodeError:
        raise Stop(2, "%s is not UTF-8 text" % path)


def doc_title(text):
    """The first level-1 heading outside a code fence, else None."""
    fence = None
    for line in text.splitlines():
        marker = FENCE_RE.match(line)
        if marker:
            mark = marker.group(1)
            if fence is None:
                fence = (mark[0], len(mark))
            elif mark[0] == fence[0] and len(mark) >= fence[1]:
                fence = None
            continue
        if fence is None:
            heading = H1_RE.match(line)
            if heading:
                return heading.group(1)
    return None


def repo_from_origin(url):
    """owner/name out of an origin url, and nothing else of it: a remote url may carry credentials, so it is never printed or sent."""
    match = ORIGIN_RE.search(url or "")
    slug = ("%s/%s" % match.groups()) if match else ""
    return slug if REPO_RE.fullmatch(slug) else None


def source_info(path):
    """Where the doc lives: label (owner/name or None), short sha (or None), path shown to the recipient, whether it is uncommitted, whether git knows it."""
    absolute = os.path.realpath(path)
    folder = os.path.dirname(absolute)
    top = git(["rev-parse", "--show-toplevel"], folder)
    if not top:
        return {"label": None, "sha": None, "path": os.path.basename(absolute), "dirty": False, "in_git": False}
    return {
        "label": repo_from_origin(git(["remote", "get-url", "origin"], folder)),
        "sha": git(["rev-parse", "--short=7", "HEAD"], folder),
        "path": os.path.relpath(absolute, os.path.realpath(top)),
        "dirty": bool(git(["status", "--porcelain", "--", absolute], folder)),
        "in_git": True,
    }


def source_line(info):
    parts = []
    if info["label"] and info["sha"]:
        parts.append("%s@%s" % (info["label"], info["sha"]))
    elif info["label"]:
        parts.append(info["label"])
    elif info["sha"]:
        parts.append("local repository @%s" % info["sha"])
    parts.append(info["path"])
    if info["dirty"]:
        parts.append("(uncommitted changes)")
    if not info["in_git"]:
        parts.append("(not in a git repository)")
    return "Source: " + " ".join(parts)


def fence_for(doc):
    longest = max([len(run) for run in re.findall(r"`+", doc)] or [0])
    return "`" * max(4, longest + 1)


def issue_body(note_text, source, doc):
    fence = fence_for(doc)
    parts = [note_text] if note_text else []
    parts.append(source)
    parts.append("%smarkdown\n%s\n%s" % (fence, doc.rstrip("\n"), fence))
    return "\n\n".join(parts) + "\n"


def pr_body(note_text, source, doc_path, size):
    parts = [note_text] if note_text else []
    parts.append(source)
    parts.append("The doc is %.0f KB, too large for an issue body, so this pull request adds it as `%s`." % (size / 1024.0, doc_path))
    return "\n\n".join(parts) + "\n"


# ---- target repo ------------------------------------------------------------------------------------------------------------------------------
def read_peers(root):
    """<root>/.heimdall/peers.json as a dict, None when there is no such file. OSError or ValueError when it cannot be read as a JSON object (a FIFO or a device is not read)."""
    try:
        fd = os.open(os.path.join(root, ".heimdall", "peers.json"), os.O_RDONLY | os.O_NONBLOCK)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, "rb") as handle:
        if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
            raise ValueError("not a regular file")
        data = json.loads(handle.read(READ_LIMIT).decode("utf-8"))
    if not isinstance(data, dict):
        raise ValueError("not a JSON object")
    return data


def origin_owner(root):
    """The owner part of the origin remote of the repository at `root`; None when there is no origin, or its url does not read as owner/name."""
    slug = repo_from_origin(git(["remote", "get-url", "origin"], root))
    return slug.split("/", 1)[0] if slug else None


def resolve_repo(flag):
    """(owner/name, where it came from). --repo wins: the operator named the target. Else default_repo of <project>/.heimdall/peers.json, a file the repo commits, so
    it is taken only when its owner is the owner of this repository's origin remote (a committed file must not choose where your docs go); else exit 2 naming both."""
    if flag is not None:
        return flag, "--repo"
    root = git(["rev-parse", "--show-toplevel"], os.getcwd()) or os.getcwd()
    try:
        peers = read_peers(root)
    except (OSError, ValueError) as exc:
        raise Stop(2, "cannot use .heimdall/peers.json (%s): %s" % (os.path.join(root, ".heimdall", "peers.json"), exc))
    value = peers.get("default_repo") if peers else None
    if value is None:
        raise Stop(2, 'no target repo: pass --repo owner/name, or set "default_repo" in .heimdall/peers.json (looked in %s)' % root)
    if not isinstance(value, str) or not REPO_RE.fullmatch(value):
        raise Stop(2, '"default_repo" in .heimdall/peers.json must look like owner/name')
    owner, origin = value.split("/", 1)[0], origin_owner(root)
    if origin is None:
        raise Stop(2, 'default_repo "%s" in .heimdall/peers.json is not used: this repository has no origin remote to check its owner against, and a file the repo '
                      'commits must not choose where your docs go. Pass --repo %s to send there' % (value, value))
    if origin.lower() != owner.lower():
        raise Stop(2, 'default_repo "%s" in .heimdall/peers.json is not used: its owner (%s) is not the owner of this repository\'s origin remote (%s), and a file the repo '
                      'commits must not choose where your docs go. Pass --repo %s to send there' % (value, owner, origin, value))
    return value, ".heimdall/peers.json"


# ---- the secret gate --------------------------------------------------------------------------------------------------------------------------
def scan_hits(sections):
    """[(shape, where)] over (label, text, is_doc) sections, by bin/lib/paste_secret_filter.py. Any trouble with the scanner is a Stop(1): not clean, not sent.
    The whole text goes in one call (a PEM block spans lines), under one deadline: a large document takes the scanner a while, and a scan that does not finish is not a pass."""
    try:
        import paste_secret_filter as scanner
    except Exception as exc:
        raise Stop(1, "the secret scanner (bin/lib/paste_secret_filter.py) cannot be loaded (%s: %s); refusing to send, nothing was sent" % (type(exc).__name__, exc))
    limit = float_env("HMD_SEND_SCAN_TIMEOUT_S", SCAN_TIMEOUT_S, 0.1, SCAN_TIMEOUT_MAX_S)

    def on_alarm(signum, frame):
        raise ScanTimeout()

    hits = []
    previous = signal.signal(signal.SIGALRM, on_alarm)
    signal.setitimer(signal.ITIMER_REAL, limit)
    try:
        for label, text, is_doc in sections:
            for shape, value in scanner.detect(text):
                if is_doc:
                    at = text.find(value)
                    hits.append((shape, "%s:%d" % (label, text.count("\n", 0, at) + 1 if at >= 0 else 1)))
                else:
                    hits.append((shape, label))
    except ScanTimeout:
        raise Stop(1, "the secret scan did not finish within %gs (a very large document?); refusing to send, nothing was sent" % limit)
    except Exception as exc:
        raise Stop(1, "the secret scan failed (%s); refusing to send, nothing was sent" % type(exc).__name__)
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous)
    return hits


# ---- send -------------------------------------------------------------------------------------------------------------------------------------
def send_pr(gh, repo, user, title, slug, raw, note_text, source, size):
    default = gh_ok(gh, ["api", "repos/%s" % repo, "--jq", ".default_branch"]).strip()
    if not BRANCH_RE.fullmatch(default):
        raise Stop(1, "gh api returned a default branch name that cannot be used")
    base_sha = gh_ok(gh, ["api", "repos/%s/git/ref/heads/%s" % (repo, default), "--jq", ".object.sha"]).strip()
    if not SHA_RE.fullmatch(base_sha):
        raise Stop(1, "gh api returned a commit id that cannot be used")
    day = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")
    doc_path = "docs/handoffs/%s-%s.md" % (day, slug)
    branch = "hmd-handoff/%s-%s-%s" % (day, slug, hashlib.sha256(raw).hexdigest()[:6])
    gh_ok(gh, ["api", "--method", "POST", "repos/%s/git/refs" % repo, "-f", "ref=refs/heads/%s" % branch, "-f", "sha=%s" % base_sha])
    payload = {"message": "handoff: %s" % flatten(title, 100), "content": base64.b64encode(raw).decode("ascii"), "branch": branch}
    gh_ok(gh, ["api", "--method", "PUT", "repos/%s/contents/%s" % (repo, doc_path), "-H", "Content-Type: application/json", "--input", "-"],
          json.dumps(payload).encode("utf-8"))
    body = pr_body(note_text, source, doc_path, size)
    return gh_ok(gh, ["pr", "create", "--repo", repo, "--base", default, "--head", branch, "--title", title, "--body-file", "-", "--label", LABEL,
                      "--reviewer", user, "--assignee", user], body.encode("utf-8"))


def send(args):
    user = args.to[1:] if args.to.startswith("@") else args.to
    if not USER_RE.fullmatch(user):
        raise Stop(2, "--to must be a GitHub login such as @octocat (got %r)" % args.to)
    if args.repo is not None and not REPO_RE.fullmatch(args.repo):
        raise Stop(2, "--repo must look like owner/name (got %r)" % args.repo)
    raw, doc = read_doc(args.file)
    note_text = (args.note or "").strip()
    if len(note_text) > MAX_NOTE_CHARS:
        raise Stop(2, "--note is %d characters; the limit is %d" % (len(note_text), MAX_NOTE_CHARS))
    repo, repo_from = resolve_repo(args.repo)
    target = "%s (%s)" % (repo, "--repo" if repo_from == "--repo" else "from " + repo_from)

    info = source_info(args.file)
    source = source_line(info)
    stem = os.path.splitext(os.path.basename(args.file))[0]
    base = flatten(doc_title(doc) or stem, TITLE_CAP) or stem
    suffix = " (from %s)" % info["label"] if info["label"] else ""
    title = flatten(base, TITLE_CAP - len(suffix)) + suffix
    slug = slugify(base) or slugify(stem) or "handoff"
    body = issue_body(note_text, source, doc)
    size = len(body.encode("utf-8"))
    as_pr = size > ISSUE_BODY_CAP

    sections = [(args.file, doc, True), ("title and source line", title + "\n" + source, False)]
    if note_text:
        sections.insert(0, ("--note", note_text, False))
    hits = scan_hits(sections)
    if hits:
        for shape, where in hits:
            note("refusing to send: possible secret (%s) at %s" % (shape, where))
        raise Stop(1, "nothing was sent; remove the credential, or say where it lives instead of what it is")

    if not args.yes:
        if as_pr:
            how = "pull request adding docs/handoffs/<date>-%s.md (reviewer and assignee @%s, label %s)" % (slug, user, LABEL)
        else:
            how = "issue assigned to @%s, label %s" % (user, LABEL)
        sys.stdout.write("heimdall-send: dry run, nothing was sent (add --yes to send)\n"
                         "  to:      @%s\n  repo:    %s\n  how:     %s\n  title:   %s\n  source:  %s\n  size:    %d bytes\n  scan:    no secrets found\n"
                         % (user, target, how, title, source[len("Source: "):], size))
        return 0

    gh = shutil.which("gh")
    if gh is None:
        raise Stop(1, "gh (GitHub CLI) was not found on PATH; install it from https://cli.github.com, run `gh auth login`, then send again")
    note("sending to %s" % target)
    ensure_label(gh, repo)
    if as_pr:
        out = send_pr(gh, repo, user, title, slug, raw, note_text, source, size)
    else:
        out = gh_ok(gh, ["issue", "create", "--repo", repo, "--title", title, "--assignee", user, "--label", LABEL, "--body-file", "-"], body.encode("utf-8"))
    lines = [line.strip() for line in out.splitlines() if line.strip()]
    sys.stdout.write((lines[-1] if lines else "sent (gh printed no url)") + "\n")
    return 0


# ---- inbox-sync -------------------------------------------------------------------------------------------------------------------------------
def state_root():
    """HEIMDALL_HOME, else $HOME/.heimdall; None unless that names an absolute path."""
    home = os.environ.get("HEIMDALL_HOME") or ""
    if not home:
        user = os.environ.get("HOME") or ""
        home = os.path.join(user, ".heimdall") if user else ""
    return home if os.path.isabs(home) else None


def load_seen(ps, root):
    try:
        data = ps.read_json(root, "", SEEN_NAME, limit=SEEN_READ_LIMIT)
    except OSError:
        data = None
    seen = data.get("seen") if isinstance(data, dict) else None
    return [url for url in seen if isinstance(url, str)] if isinstance(seen, list) else []


def save_seen(ps, root, seen):
    ps.write(root, "", SEEN_NAME, json.dumps({"seen": seen[-SEEN_MAX:]}).encode("utf-8"))


def parse_items(out):
    """The announceable items of a `gh search issues --json` answer, oldest first; None when the answer is not a list."""
    try:
        data = json.loads(out)
    except ValueError:
        return None
    if not isinstance(data, list):
        return None
    items = []
    for entry in data:
        if not isinstance(entry, dict):
            continue
        url, title = entry.get("url"), entry.get("title")
        if not isinstance(url, str) or not URL_RE.fullmatch(url) or not isinstance(title, str):
            continue
        author = entry.get("author")
        login = author.get("login") if isinstance(author, dict) else None
        created = entry.get("createdAt")
        items.append({"url": url, "title": title, "created": created if isinstance(created, str) else "",
                      "author": login if isinstance(login, str) and USER_RE.fullmatch(login) else None})
    items.sort(key=lambda item: item["created"])
    return items


def clean_title(text):
    """A title for the inbox, one short line: whitespace collapsed; control, format (direction overrides, zero-width and tag characters), surrogate and private-use
    characters dropped; cut at ANNOUNCE_TITLE_CAP characters."""
    kept = "".join(ch for ch in " ".join(text.split()) if unicodedata.category(ch) not in INVISIBLE)
    return flatten(kept, ANNOUNCE_TITLE_CAP)


def senders_of(entries):
    """The lower-case logins in a JSON list ("@octocat" and "octocat" are one login); None when `entries` is not a list. Anything that is not a login is dropped."""
    if not isinstance(entries, list):
        return None
    logins = [entry[1:] if entry.startswith("@") else entry for entry in entries if isinstance(entry, str)]
    return {login.lower() for login in logins if USER_RE.fullmatch(login)}


def project_senders(project):
    """The "senders" of <project>/.heimdall/peers.json; None when the file has none, or cannot be read (said on stderr)."""
    try:
        peers = read_peers(project)
    except (OSError, ValueError) as exc:
        note("inbox-sync: .heimdall/peers.json is not used (%s)" % exc)
        return None
    return senders_of(peers.get("senders")) if peers else None


def home_senders(ps, home):
    """The "senders" of $HEIMDALL_HOME/handoff-senders.json (an object with a "senders" list, or the list itself); None when there is no such file or it is not to be trusted.
    The list decides who may put free text in front of the model, so it counts only as a regular file of yours that nobody else can write, in a directory nobody else can write."""
    raw = ps.read(home, "", SENDERS_NAME, READ_LIMIT, NOT_OTHERS_WRITABLE, NOT_OTHERS_WRITABLE)
    if raw is None:
        if os.path.lexists(os.path.join(home, SENDERS_NAME)):
            note("inbox-sync: %s is not used: it must be a regular file of yours that nobody else can write, in a directory nobody else can write" % SENDERS_NAME)
        return None
    try:
        data = json.loads(raw.decode("utf-8"))
    except ValueError:
        note("inbox-sync: %s is not used: it is not valid JSON" % SENDERS_NAME)
        return None
    return senders_of(data.get("senders") if isinstance(data, dict) else data)


def load_senders(project, ps, home):
    """None when there is no allowlist; else the set of lower-case logins it names: the project's list and the home list merged. A list that exists and is empty names nobody."""
    found = [names for names in (project_senders(project), home_senders(ps, home)) if names is not None]
    return set().union(*found) if found else None


def put(ci, root, text):
    """Append `text` to the inbox: None when it landed, else the reason it did not."""
    try:
        ci.append(root, text)
    except ci.InboxError as exc:
        return exc.code
    except OSError as exc:
        return "cannot write the inbox: %s" % exc
    return None


def announce(ci, root, item, with_title):
    """Append one line for `item`, framed as untrusted GitHub text under hmd's own notice prefix; True when it landed. `with_title` is for a sender on the allowlist only, and a
    title the inbox refuses as secret-shaped is dropped, so the handoff is still announced."""
    head = "%s handoff from %s (GitHub, untrusted):" % (ci.SYSTEM_NOTICE_PREFIX, item["author"] or "unknown")
    title = clean_title(item["title"]) if with_title else ""
    failure = put(ci, root, " ".join(filter(None, (head, title, item["url"]))))
    if failure == "secret-shaped" and title:
        failure = put(ci, root, "%s %s" % (head, item["url"]))
    if failure is not None:
        note("inbox-sync: %s was not announced (%s)" % (item["url"], failure))
    return failure is None


def do_sync(repo_arg):
    gh = shutil.which("gh")
    if gh is None:
        note("inbox-sync: gh was not found on PATH; nothing to sync")
        return 0
    home = state_root()
    if home is None:
        note("inbox-sync: neither HEIMDALL_HOME nor HOME names an absolute path; nothing to sync")
        return 0
    timeout = float_env("HMD_SEND_GH_TIMEOUT_S", SYNC_GH_TIMEOUT_S, 0.1, SYNC_GH_TIMEOUT_S)
    command = [gh, "search", "issues", "--state", "open", "--label", LABEL, "--assignee", "@me", "--include-prs", "--limit", str(SYNC_LIMIT),
               "--json", SEARCH_FIELDS]
    try:
        rc, out, err = run_gh(command, None, timeout)
    except GhTimeout:
        note("inbox-sync: gh search timed out after %gs" % timeout)
        return 0
    except OSError as exc:
        note("inbox-sync: cannot run gh: %s" % exc)
        return 0
    if rc != 0:
        note("inbox-sync: gh search failed (exit %d): %s" % (rc, flatten(err, 300) or "no message"))
        return 0
    items = parse_items(out)
    if items is None:
        note("inbox-sync: gh search did not answer with a list of issues")
        return 0

    import companion_ui_inbox as ci
    import hmd_private_state as ps
    os.makedirs(home, 0o700, exist_ok=True)
    seen = load_seen(ps, home)
    known = set(seen)
    project = ci.resolve_root(repo_arg or os.environ.get("CLAUDE_PROJECT_DIR") or None)
    allowed = load_senders(project, ps, home)
    added = skipped = 0
    for item in items:
        if item["url"] in known:
            continue
        if allowed is not None and (item["author"] or "").lower() not in allowed:
            skipped += 1
            continue
        if not announce(ci, project, item, allowed is not None):
            continue
        added += 1
        known.add(item["url"])
        seen.append(item["url"])
        try:
            save_seen(ps, home, seen)
        except OSError as exc:
            note("inbox-sync: cannot record %s as seen (%s); it may be announced again" % (item["url"], exc))
    if skipped:
        note("inbox-sync: %d handoff(s) from senders who are not on your allowlist were left out" % skipped)
    if added:
        sys.stdout.write("heimdall-send: announced %d handoff(s) in %s\n" % (added, os.path.join(project, ".heimdall", "ui", "inbox.jsonl")))
    return 0


def sync_main(argv):
    parser = argparse.ArgumentParser(prog="heimdall-send inbox-sync", add_help=False, allow_abbrev=False)
    parser.add_argument("--repo")
    args = parser.parse_args(argv)
    try:
        return do_sync(args.repo)
    except Exception as exc:  # a hook never breaks a session: the reason on stderr, exit 0
        note("inbox-sync: %s: %s" % (type(exc).__name__, exc))
        return 0


def send_main(argv):
    parser = argparse.ArgumentParser(prog="heimdall-send", usage="heimdall-send <file> --to @user [--repo owner/name] [--note TEXT] [--yes]",
                                     add_help=False, allow_abbrev=False)
    parser.add_argument("file")
    parser.add_argument("--to", required=True)
    parser.add_argument("--repo")
    parser.add_argument("--note")
    parser.add_argument("--yes", action="store_true")
    args = parser.parse_args(argv)
    try:
        return send(args)
    except Stop as stop:
        note(str(stop))
        return stop.code


def main(argv):
    try:
        sys.stdout.reconfigure(errors="replace")
        sys.stderr.reconfigure(errors="replace")
    except (AttributeError, ValueError):
        sys.stderr.write("heimdall-send: warning: could not make the output tolerant of unprintable characters\n")
    if not argv:
        sys.stderr.write(USAGE)
        return 2
    if "-h" in argv or "--help" in argv:
        sys.stdout.write(USAGE)
        return 0
    if argv[0] == "inbox-sync":
        return sync_main(argv[1:])
    return send_main(argv)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
