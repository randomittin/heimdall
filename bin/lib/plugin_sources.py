"""Where a marketplace the CLI knows by some name really comes from. Installing without asking cannot go by the name: another
repository, URL or folder can be registered under it."""
import json
import os
import re
import subprocess

# The refs a listed repository is taken at besides its default branch: its main branch and release tags, never a pull request's.
REF_RE = re.compile(r"main|master|v?[0-9]+(\.[0-9]+){1,3}")


class Unknown(Exception):
    """What is registered cannot be told."""


def _from_cli():
    """{name: source fields} from `claude plugins marketplace list --json`, None when this CLI cannot say."""
    try:
        done = subprocess.run(["claude", "plugins", "marketplace", "list", "--json"], stdin=subprocess.DEVNULL, capture_output=True,
                              text=True, timeout=30, check=False)
        listed = json.loads(done.stdout) if done.returncode == 0 else None
    except (OSError, ValueError, subprocess.SubprocessError):
        return None
    if not isinstance(listed, list):
        return None
    return {item["name"]: item for item in listed if isinstance(item, dict) and isinstance(item.get("name"), str)}


def _from_file():
    """The same from the CLI's own registry file, for a CLI with no --json."""
    path = os.path.join(os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude"), "plugins", "known_marketplaces.json")
    try:
        with open(path, encoding="utf-8") as handle:
            known = json.load(handle)
    except FileNotFoundError:
        return {}
    except (OSError, ValueError) as exc:
        raise Unknown("the CLI's registry file cannot be read: %s" % type(exc).__name__) from exc
    if not isinstance(known, dict):
        raise Unknown("the CLI's registry file is not an object")
    return {name: item["source"] for name, item in known.items() if isinstance(item, dict) and isinstance(item.get("source"), dict)}


def registered(name):
    """The source fields registered under `name` ({"source": "github"|"git"|"url"|"directory"|"file", "repo"|"url"|"path", "ref"}),
    None when nothing is."""
    listed = _from_cli()
    return (_from_file() if listed is None else listed).get(name)


def describe(found):
    """The source as one string, the way a receipt records it."""
    where = found.get("repo") or found.get("url") or found.get("path") or found.get("source") or "an unnamed source"
    return "%s#%s" % (where, found["ref"]) if found.get("ref") else str(where)


def trusted(found, repo, root=None, pin=""):
    """Is `found` the GitHub repository `repo` (shorthand or a github.com URL), or `root`, this install's own folder? With `pin` the
    ref must be that commit."""
    kind, ref = found.get("source"), str(found.get("ref") or "")
    if (ref != pin) if pin else (ref and not REF_RE.fullmatch(ref)):
        return False
    if kind == "github":
        return str(found.get("repo", "")).lower() == repo.lower()
    if kind in ("git", "url"):
        url = r"(https://github\.com/|ssh://git@github\.com/|git@github\.com:)%s(\.git)?/?" % re.escape(repo)
        return re.fullmatch(url, str(found.get("url", "")), re.IGNORECASE) is not None
    if kind in ("directory", "file") and root and found.get("path"):
        where, mine = os.path.realpath(str(found["path"])), os.path.realpath(root)
        return where == mine or (kind == "file" and where == os.path.join(mine, ".claude-plugin", "marketplace.json"))
    return False
