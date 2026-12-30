#!/usr/bin/env python3
"""The second look of a lean local session with `"check": "stop"` in local.json: when the model stops after a request that changed files, it is shown its
whole change and asked, once, for the edge cases it has not covered. Python 3.7+, stdlib only.

It is a Stop hook in the session's own settings (hmd_local_prompt puts it there), so no other session has it, and hmd's own hooks run as before. What
changed is the difference between two git trees. They are written to the session's temporary directory: the repository, its index and its objects stay
as they are. When anything goes wrong here the session ends as it would have.
"""
import json
import os
import shlex
import shutil
import subprocess
import sys

CASES = "nothing at all, just one, many, the same thing twice, the first and the last, another order, spaces and quotes"
ASK = """One second look before you finish; you are asked only once. This is everything you changed:

%s
Take the edge cases you listed before editing. If you made no list, make it now from the request and the code: """ + CASES + """, and what worked before. Leave out what cannot happen here. For each case find the line that handles it and the test that shows it. Add the tests that are missing, beside the others and in their style, and run them; if one fails, fix the code. Change nothing else. Commit what you changed, as before. Then give your whole answer again: the user sees only the last one. This is your own check, so do not call it a review."""
HMD_FILES = [".planning", ".heimdall", ".claude", "heimdall-state.json"]  # written by hmd, not by the model
SHOWN = 12000  # characters of the change that are put in front of the model
PATIENCE = 20  # seconds for one git command: a tree too large for that gets no second look


def _git(repo, words, apart=None):
    done = subprocess.run(["git", "-c", "core.quotePath=false", "-c", "core.safecrlf=false"] + words, cwd=repo, env=dict(os.environ, **(apart or {})),
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=PATIENCE)
    if done.returncode:
        raise OSError("git %s: %s" % (words[0], done.stderr.decode("utf-8", "replace").strip()[-200:]))
    return done.stdout.decode("utf-8", "replace")


def _apart(repo, directory):
    """The environment in which git reads the repository but writes its index and objects to `directory`."""
    return {"GIT_INDEX_FILE": os.path.join(directory, "index"), "GIT_OBJECT_DIRECTORY": os.path.join(directory, "objects"),
            "GIT_ALTERNATE_OBJECT_DIRECTORIES": os.path.join(repo, _git(repo, ["rev-parse", "--git-path", "objects"]).strip())}


def _snapshot(repo, directory):
    """The id of a git tree of the files as they are now; ignored ones and hmd's own are left out."""
    apart = _apart(repo, directory)
    _git(repo, ["add", "-A", "--", "."] + [":(exclude)" + name for name in HMD_FILES], apart)
    return _git(repo, ["write-tree"], apart).strip()


def _save(directory, state):
    path = os.path.join(directory, "check.json")
    with open(path + ".partial", "w") as stream:
        json.dump(state, stream)
    os.replace(path + ".partial", path)


def begin(directory, agent):
    """Remember the files as they are now. The hook for the session's settings, or None, said on stderr, when that cannot be done."""
    try:
        repo = _git(os.getcwd(), ["rev-parse", "--show-toplevel"]).rstrip("\n")
        index = os.path.join(repo, _git(repo, ["rev-parse", "--git-path", "index"]).strip())
        os.makedirs(os.path.join(directory, "objects"))
        if os.path.exists(index):
            shutil.copyfile(index, os.path.join(directory, "index"))
        _git(repo, ["rm", "-r", "-q", "-f", "--cached", "--ignore-unmatch", "--"] + HMD_FILES, _apart(repo, directory))
        _save(directory, {"repo": repo, "agent": agent, "seen": _snapshot(repo, directory), "asked": False})
    except (OSError, subprocess.SubprocessError) as exc:
        sys.stderr.write("hmd local: no second look in this session: %s\n" % exc)
        return None
    command = [sys.executable, "-I", "-S", os.path.realpath(__file__), directory]
    return {"type": "command", "command": " ".join(map(shlex.quote, command)), "timeout": 3 * PATIENCE}


def look(change, path):
    """What the model is told about `change`, all of which is in the file `path`."""
    if len(change) > SHOWN:
        change = change[:change.rfind("\n", 0, SHOWN) + 1]
        change += "(cut here: read the rest in %s from line %d)\n" % (path, change.count("\n") + 1)
    return ASK % change


def stop(directory, given):
    """The text with which the session goes on, or None to let it end. It goes on once after each request that changed files."""
    with open(os.path.join(directory, "check.json")) as stream:
        state = json.load(stream)
    if given.get("agent_type") != state["agent"]:  # a helper's claude, started with the same settings
        return None
    now = _snapshot(state["repo"], directory)
    if state["asked"] or now == state["seen"]:
        _save(directory, dict(state, seen=now, asked=False))
        return None
    change, path = _git(state["repo"], ["diff", "--no-ext-diff", "--no-color", state["seen"], now], _apart(state["repo"], directory)), os.path.join(directory, "change.diff")
    with open(path, "w", encoding="utf-8") as stream:
        stream.write(change)
    _save(directory, dict(state, asked=True))
    return look(change, path)


def main():
    try:
        text = stop(sys.argv[1], json.load(sys.stdin))
    except (OSError, ValueError, LookupError, TypeError, AttributeError, subprocess.SubprocessError) as exc:
        sys.stderr.write("hmd local: no second look: %s\n" % exc)
        return 0
    if text:
        json.dump({"decision": "block", "reason": text}, sys.stdout)
    return 0


if __name__ == "__main__":
    sys.exit(main())
