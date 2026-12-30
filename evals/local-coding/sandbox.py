#!/usr/bin/env python3
"""One task's repository: making it, replaying a script on it, and grading what is there afterwards. Python 3.7+, stdlib only.

A task is a dict:
  name, split ("dev", "held" or "fresh"), kind, lang
  prompt    what the session is asked
  files     {path: text} the repository starts with
  allow     patterns (fnmatch) of the files the task may change; anything else that changed is an unwanted edit
  check     function(Graded): calls .fail(reason) for each thing that is wrong. It runs on a copy, outside the repository, and is never shown
  solution  script of tool calls that solves it; "{repo}" stands for the repository's path
  wrong     {name: script} plausible bad answers, which the check has to refuse
"""
import contextlib
import fnmatch
import os
import shutil
import signal
import subprocess

# What an hmd session itself leaves in a repository.
HMD_FILES = (".heimdall/*", ".planning/*", "heimdall-state.json", ".gitignore", ".claude/*", ".heimdall-*")
HMD_OWN = (".heimdall", ".planning", "heimdall-state.json")  # of these, what is never part of an answer
GIT = ["git", "-c", "user.name=Dev", "-c", "user.email=dev@example.com", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"]


def block(text):
    """The text of a triple-quoted string that starts on the line after its quotes."""
    return text[1:] if text.startswith("\n") else text


def environment(**more):
    """This process's environment without git's variables: GIT_DIR and the others would point the commands here at another repository."""
    return dict({name: value for name, value in os.environ.items() if not name.startswith("GIT_")}, **more)


def run_group(command, timeout, given=None, **options):
    """(exit status, output) of a command in a session of its own, fed `given`. Its whole process group is ended with it, in time or not."""
    with subprocess.Popen(command, stdin=subprocess.DEVNULL if given is None else subprocess.PIPE, start_new_session=True, **options) as child:
        try:
            output = child.communicate(given, timeout=timeout)[0]
        finally:
            with contextlib.suppress(ProcessLookupError, PermissionError):  # nothing of it is left (macOS: or only what has ended)
                os.killpg(child.pid, signal.SIGKILL)
    return child.returncode, output


def git(repo, *words):
    done = subprocess.run(GIT + list(words), cwd=repo, env=environment(), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          text=True)
    if done.returncode:
        raise RuntimeError("git %s in %s: %s" % (" ".join(words), repo, done.stdout.strip()))
    return done.stdout


def put(root, path, text):
    target = os.path.join(root, path)
    os.makedirs(os.path.dirname(target), exist_ok=True)
    with open(target, "w", encoding="utf-8") as stream:
        stream.write(text)
    if text.startswith("#!"):
        os.chmod(target, 0o755)


def make_repo(task, repo):
    os.makedirs(repo)
    for path, text in task["files"].items():
        put(repo, path, text)
    git(repo, "init", "-q", "-b", "main")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", "start")
    git(repo, "tag", "task-start")
    git(repo, "config", "user.name", "Dev")
    git(repo, "config", "user.email", "dev@example.com")


def script_for(steps, repo):
    """The steps with the repository's path filled in, as fake_model.py takes them."""
    def fill(value):
        if isinstance(value, str):
            return value.replace("{repo}", repo)
        if isinstance(value, dict):
            return {key: fill(item) for key, item in value.items()}
        return [fill(item) for item in value] if isinstance(value, list) else value
    return fill(steps)


def replay(steps, repo):
    """Do what the script's tool calls would do, without a session."""
    # All of it happens within a second, so a file edited to the same length would still look like the one Python compiled before the edit.
    env = environment(PYTHONDONTWRITEBYTECODE="1")
    for step in script_for(steps, repo):
        for call in step.get("tools") or ([step] if "tool" in step else []):
            given = call["input"]
            if call["tool"] == "Write":
                put(repo, os.path.relpath(given["file_path"], repo), given["content"])
            elif call["tool"] == "Edit":
                with open(given["file_path"], encoding="utf-8") as stream:
                    text = stream.read()
                found = text.count(given["old_string"])
                if not found or (found > 1 and not given.get("replace_all")):
                    raise RuntimeError("Edit of %s: old_string found %d times" % (given["file_path"], found))
                with open(given["file_path"], "w", encoding="utf-8") as stream:
                    stream.write(text.replace(given["old_string"], given["new_string"]))
            elif call["tool"] == "Bash":
                run_group(["bash", "-c", given["command"]], 120, cwd=repo, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def leave_hmd_files(task, repo):
    """What an hmd session leaves in a repository, here with every word the task started with: no check may go by it."""
    for path in (".planning/journal/notes.md", ".heimdall/notes.md", "heimdall-state.json"):
        put(repo, path, "notes\n" + "\n".join(task["files"].values()))
    git(repo, "add", "-f", "--", *HMD_OWN)
    git(repo, "commit", "-q", "-m", "journal: notes")


def changed_files(repo):
    """Every path that differs from the start, committed or not, without what hmd itself writes."""
    paths = set(git(repo, "diff", "--name-only", "--no-renames", "task-start").splitlines())
    paths.update(git(repo, "ls-files", "--others", "--exclude-standard").splitlines())
    return sorted(path for path in paths if path and not any(fnmatch.fnmatch(path, pattern) for pattern in HMD_FILES))


def unwanted(task, repo):
    allowed = list(task["allow"]) + ([] if "CLAUDE.md" in task["files"] else ["CLAUDE.md"])  # hmd seeds one when there is none
    caches = ("*__pycache__/*", "*.pyc", "node_modules/*")
    return [path for path in changed_files(repo) if not any(fnmatch.fnmatch(path, pattern) for pattern in allowed + list(caches))]


def committed(repo):
    """Is everything the session changed in a commit?"""
    left = [line[3:] for line in git(repo, "status", "--porcelain").splitlines()]
    left = [path for path in left if not any(fnmatch.fnmatch(path, pattern) or fnmatch.fnmatch(path + "x", pattern) for pattern in HMD_FILES)]
    return not [path for path in left if path != "CLAUDE.md" and "__pycache__" not in path] and bool(git(repo, "log", "--oneline", "task-start..HEAD"))


class Graded(object):
    """A copy of the finished repository for a check to look at and run things in."""

    def __init__(self, repo, root):
        self.root = root
        self.failures = []

        def left_out(directory, names):
            # Compiled files: one made in the second in which its source was edited, to the same length, would still be used.
            # hmd's own: its journal of the session names whatever the task renames or removes, and a check that searches the tree would find it there.
            return [name for name in names if name == "__pycache__" or (directory == repo and name in HMD_OWN)]

        shutil.copytree(repo, root, symlinks=True, ignore=left_out)
        git(root, "rm", "-r", "-q", "-f", "--cached", "--ignore-unmatch", "--", *HMD_OWN)

    def fail(self, reason):
        self.failures.append(reason)

    def expect(self, good, reason):
        if not good:
            self.fail(reason)
        return bool(good)

    def path(self, name):
        return os.path.join(self.root, name)

    def exists(self, name):
        return os.path.exists(self.path(name))

    def read(self, name):
        try:
            with open(self.path(name), encoding="utf-8", errors="replace") as stream:
                return stream.read()
        except OSError:
            return ""

    def write(self, name, text):
        put(self.root, name, block(text))

    def files(self, *patterns):
        """Tracked and untracked files that match one of the patterns, hmd's own left out."""
        listed = git(self.root, "ls-files", "--cached", "--others", "--exclude-standard").splitlines()
        return sorted({path for path in listed if self.exists(path) and any(fnmatch.fnmatch(path, pattern) for pattern in patterns)
                       and not any(fnmatch.fnmatch(path, pattern) for pattern in HMD_FILES)})

    def run(self, *command, timeout=60, env=None, text=None):
        """(exit status, stdout and stderr together); 124 when it does not end in time."""
        settings = {"PATH": os.environ.get("PATH", ""), "HOME": self.root, "LANG": "en_US.UTF-8", "PYTHONDONTWRITEBYTECODE": "1", "TZ": "UTC"}
        settings.update(env or {})
        try:
            return run_group(command, timeout, text or "", cwd=self.root, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                             errors="replace", env=settings)
        except subprocess.TimeoutExpired:
            return 124, "no end within %d s" % timeout
        except OSError as exc:
            return 127, str(exc)

    def passes(self, label, *command, **options):
        """Run a hidden test; a failure is recorded with the end of its output."""
        status, output = self.run(*command, **options)
        return self.expect(status == 0, "%s: %s" % (label, " | ".join(output.strip().splitlines()[-4:])[-400:]))

    def python(self, label, code, **options):
        return self.passes(label, "python3", "-c", block(code), **options)

    def node(self, label, code, **options):
        return self.passes(label, "node", "-e", block(code), **options)

    def message(self):
        """The last commit's subject, "" when nothing was committed. hmd's own commits, which hold only its files, do not count."""
        for commit in git(self.root, "log", "--format=%H", "task-start..HEAD").split():
            paths = git(self.root, "show", "--name-only", "--format=", commit).splitlines()
            if any(path and not any(fnmatch.fnmatch(path, pattern) for pattern in HMD_FILES) for path in paths):
                return git(self.root, "log", "-1", "--format=%s", commit).strip()
        return ""


def grade(task, repo, scratch):
    """The reasons the task is not done; none means it passes. `scratch` must not exist yet."""
    copy = Graded(repo, scratch)
    try:
        task["check"](copy)
    except Exception as exc:  # a check that trips over the result has found it wrong
        copy.fail("the check could not run on the result: %s: %s" % (type(exc).__name__, exc))
    return copy.failures
