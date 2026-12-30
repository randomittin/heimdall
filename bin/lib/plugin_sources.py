"""Where a marketplace the CLI knows by some name really comes from. The name says nothing about that: another repository, URL or
folder can be registered under it. That source is what is shown and recorded, and only what hmd lists installs without a person's
yes to it.

    python3 -I plugin_sources.py NAME LISTED [--file]   -> "listed SOURCE" | "foreign SOURCE" | nothing (NAME is not registered)
"""
import json
import os
import re
import subprocess
import sys

# The refs a listed repository is taken at besides its default branch: its main branch and release tags, never a pull request's.
REF_RE = re.compile(r"main|master|v?[0-9]+(\.[0-9]+){1,3}")
OWN = "heimdall"  # hmd's own marketplace: the folders of this install are a source of it too
UNTOLD = "a source that cannot be told"


class Unknown(Exception):
    """What is registered cannot be told."""


def _from_cli():
    """{name: source fields} from `claude plugins marketplace list --json`, None when this CLI cannot say."""
    try:
        done = subprocess.run(["claude", "plugins", "marketplace", "list", "--json"], stdin=subprocess.DEVNULL, capture_output=True,
                              text=True, timeout=30, check=False)
        listed = json.loads(done.stdout) if done.returncode == 0 else None
    except (OSError, ValueError, RecursionError, subprocess.SubprocessError):
        return None
    if not isinstance(listed, list):
        return None
    return {item["name"]: item for item in listed if isinstance(item, dict) and isinstance(item.get("name"), str)}


def _from_file():
    """The same from the CLI's own registry file."""
    path = os.path.join(os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude"), "plugins", "known_marketplaces.json")
    try:
        with open(path, encoding="utf-8") as handle:
            known = json.load(handle)
    except FileNotFoundError:
        return {}
    except (OSError, ValueError, RecursionError) as exc:
        raise Unknown("the CLI's registry file cannot be read: %s" % type(exc).__name__) from exc
    if not isinstance(known, dict):
        raise Unknown("the CLI's registry file is not an object")
    return {name: item["source"] for name, item in known.items() if isinstance(item, dict) and isinstance(item.get("source"), dict)}


def registered(name, cli=True):
    """The source fields registered under `name` ({"source": "github"|"git"|"url"|"directory"|"file", "repo"|"url"|"path", "ref"}),
    None when nothing is. The CLI is asked and its registry file read when it cannot say; `cli=False` only reads the file, which
    starts no process (the prompt hook comes this way)."""
    listed = _from_cli() if cli else None
    return (_from_file() if listed is None else listed).get(name)


def describe(found):
    """The source as one printable line, the way it is shown and recorded."""
    where = found.get("repo") or found.get("url") or found.get("path") or found.get("source") or "an unnamed source"
    text = "%s#%s" % (where, found["ref"]) if found.get("ref") else str(where)
    return "".join(char if char.isprintable() else "?" for char in text)[:200]


def own_folders():
    """Where this install is: the folder the code runs from, and the clone install.sh makes and registers (a hook runs from the
    copy in the CLI's plugin cache). HOME, never HEIMDALL_HOME: a setting must not make a folder hmd's."""
    here = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))  # bin/lib is two below it
    return here, os.path.expanduser("~/.heimdall")


def trusted(found, repo, roots=(), pin="", strict=False):
    """Is `found` the GitHub repository `repo` (shorthand or a github.com URL), or one of the folders `roots`? A ref it is held at
    must be the main branch, a release tag or `pin`; with `strict` it must be `pin` itself."""
    kind, ref = found.get("source"), str(found.get("ref") or "")
    if strict and pin:
        if ref != pin:
            return False
    elif ref and ref != pin and not REF_RE.fullmatch(ref):
        return False
    if kind == "github":
        return str(found.get("repo", "")).lower() == repo.lower()
    if kind in ("git", "url"):
        url = r"(https://github\.com/|ssh://git@github\.com/|git@github\.com:)%s(\.git)?/?" % re.escape(repo)
        return re.fullmatch(url, str(found.get("url", "")), re.IGNORECASE) is not None
    if kind in ("directory", "file") and found.get("path"):
        where = os.path.realpath(str(found["path"]))
        for root in roots:
            mine = os.path.realpath(root)
            if where == mine or (kind == "file" and where == os.path.join(mine, ".claude-plugin", "marketplace.json")):
                return True
    return False


def check(name, listed, cli=True, strict=False):
    """Marketplace `name` on this machine, held against the `listed` "owner/repo[#ref]" -> (real, ok): `real` is what is registered
    ("" when nothing is yet, and adding it takes the listed source), `ok` whether that is what hmd lists."""
    repo, _, pin = (listed or "").partition("#")
    try:
        found = registered(name, cli)
    except Unknown:
        return UNTOLD, False
    if found is None:
        return "", True
    return describe(found), bool(repo) and trusted(found, repo, own_folders() if name == OWN else (), pin, strict)


def main(argv):
    real, ok = check(argv[0], argv[1], cli="--file" not in argv[2:])
    if real:
        print("%s %s" % ("listed" if ok else "foreign", real))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
